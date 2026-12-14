#!/usr/bin/env python3
"""App Store Connect Xcode Cloud router & quota-fallback helper.

Zero third-party Python dependencies: signs ES256 JWTs via the standard `openssl`
CLI + Python stdlib so it runs identically on `ubuntu-latest`, `hermes-macos`,
and local Linux/macOS containers without `pip install`.
"""

from __future__ import annotations

import argparse
import base64
import datetime as dt
import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from typing import Any, Callable

ASC_BASE_URL = "https://api.appstoreconnect.apple.com"
DEFAULT_APP_ID = ""
QUOTA_KEYWORDS = (
    "compute hour",
    "compute time",
    "usage limit",
    "monthly limit",
    "quota",
    "out of hours",
    "subscription",
    "plan limit",
    "insufficient",
    "allowance",
)


def b64url_encode(raw: bytes) -> str:
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode("ascii")


def der_ecdsa_to_raw_p1363(der: bytes, coord_size: int = 32) -> bytes:
    """Convert OpenSSL ASN.1 DER ECDSA signature (r, s) to 64-byte IEEE P1363 for JWS ES256."""
    if len(der) < 8 or der[0] != 0x30:
        raise ValueError("Invalid ASN.1 DER ECDSA signature header")
    idx = 1
    if der[idx] & 0x80:
        len_bytes = der[idx] & 0x7F
        idx += 1 + len_bytes
    else:
        idx += 1

    coords: list[bytes] = []
    for _ in range(2):
        if idx >= len(der) or der[idx] != 0x02:
            raise ValueError("Expected ASN.1 INTEGER in ECDSA signature")
        idx += 1
        length = der[idx]
        idx += 1
        val = der[idx : idx + length].lstrip(b"\x00")
        idx += length
        if len(val) > coord_size:
            raise ValueError(f"ECDSA coordinate exceeds {coord_size} bytes")
        coords.append(val.rjust(coord_size, b"\x00"))
    return coords[0] + coords[1]


def mint_asc_jwt(key_id: str, issuer_id: str, private_key_pem: str, now_ts: int | None = None, ttl_sec: int = 900) -> str:
    """Mint an App Store Connect ES256 JWT (TTL <= 20 min per Apple spec)."""
    if ttl_sec > 1190:
        ttl_sec = 1190
    now = int(time.time()) if now_ts is None else int(now_ts)
    header = {"alg": "ES256", "kid": key_id.strip(), "typ": "JWT"}
    payload = {
        "iss": issuer_id.strip(),
        "iat": now - 10,
        "exp": now + ttl_sec,
        "aud": "appstoreconnect-v1",
    }
    signing_input = (
        f"{b64url_encode(json.dumps(header, separators=(',', ':')).encode('utf-8'))}."
        f"{b64url_encode(json.dumps(payload, separators=(',', ':')).encode('utf-8'))}"
    )

    fd, key_path = tempfile.mkstemp(prefix="asc_key_", suffix=".p8")
    try:
        os.chmod(key_path, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(private_key_pem.strip() + "\n")
        der_sig = subprocess.check_output(
            ["openssl", "dgst", "-sha256", "-sign", key_path],
            input=signing_input.encode("ascii"),
        )
    finally:
        try:
            os.remove(key_path)
        except OSError:
            pass

    raw_sig = der_ecdsa_to_raw_p1363(der_sig, 32)
    return f"{signing_input}.{b64url_encode(raw_sig)}"


class AscApiError(RuntimeError):
    def __init__(self, status: int, body: str, payload: dict[str, Any] | None = None):
        super().__init__(f"ASC API HTTP {status}: {body[:400]}")
        self.status = status
        self.body = body
        self.payload = payload or {}


class AscClient:
    """Minimal App Store Connect API v1 client with automatic ES256 token refresh."""

    def __init__(
        self,
        key_id: str,
        issuer_id: str,
        private_key_pem: str,
        base_url: str = ASC_BASE_URL,
        opener: Callable[[urllib.request.Request], Any] | None = None,
    ):
        self.key_id = key_id.strip()
        self.issuer_id = issuer_id.strip()
        self.private_key_pem = private_key_pem.strip()
        self.base_url = base_url.rstrip("/")
        self._opener = opener or urllib.request.urlopen
        self._token: str | None = None
        self._token_exp: float = 0.0

    def _bearer_token(self) -> str:
        now = time.time()
        if not self._token or now >= self._token_exp - 180:
            ttl = 900
            self._token = mint_asc_jwt(self.key_id, self.issuer_id, self.private_key_pem, int(now), ttl_sec=ttl)
            self._token_exp = now + ttl
        return self._token

    def request(self, method: str, path_or_url: str, body: dict[str, Any] | None = None) -> dict[str, Any]:
        url = path_or_url if path_or_url.startswith("http") else f"{self.base_url}{path_or_url}"
        headers = {
            "Authorization": f"Bearer {self._bearer_token()}",
            "Accept": "application/json",
        }
        data = None
        if body is not None:
            headers["Content-Type"] = "application/json"
            data = json.dumps(body).encode("utf-8")

        req = urllib.request.Request(url, data=data, headers=headers, method=method)
        try:
            with self._opener(req) as resp:
                raw = resp.read().decode("utf-8")
                return json.loads(raw) if raw else {}
        except urllib.error.HTTPError as exc:
            raw_err = exc.read().decode("utf-8", errors="replace")
            parsed = None
            try:
                parsed = json.loads(raw_err)
            except ValueError:
                parsed = None
            raise AscApiError(exc.code, raw_err, parsed) from exc


def parse_quota_until(raw_val: str | None) -> dt.datetime | None:
    if not raw_val or not raw_val.strip():
        return None
    val = raw_val.strip()
    if re.fullmatch(r"\d{4}-\d{2}-\d{2}", val):
        year, month, day = (int(part) for part in val.split("-"))
        return dt.datetime(year, month, day, 0, 0, 0, tzinfo=dt.timezone.utc)
    if val.endswith("Z"):
        val = val[:-1] + "+00:00"
    parsed = dt.datetime.fromisoformat(val)
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=dt.timezone.utc)
    return parsed.astimezone(dt.timezone.utc)


def default_next_reset_utc(now_utc: dt.datetime | None = None, reset_day: int = 1) -> str:
    now = now_utc or dt.datetime.now(dt.timezone.utc)
    reset_day = max(1, min(28, reset_day))
    candidate = dt.datetime(now.year, now.month, reset_day, 0, 0, 0, tzinfo=dt.timezone.utc)
    if candidate <= now:
        if now.month == 12:
            candidate = dt.datetime(now.year + 1, 1, reset_day, 0, 0, 0, tzinfo=dt.timezone.utc)
        else:
            candidate = dt.datetime(now.year, now.month + 1, reset_day, 0, 0, 0, tzinfo=dt.timezone.utc)
    return candidate.strftime("%Y-%m-%dT%H:%M:%SZ")


def determine_action_kind(event_name: str, git_ref: str, explicit_kind: str = "auto") -> str:
    if explicit_kind in ("archive", "test"):
        return explicit_kind
    if event_name == "pull_request":
        return "test"
    if git_ref == "refs/heads/main" or git_ref.startswith("refs/tags/v"):
        return "archive"
    return "test"


def canonical_git_ref(event_name: str, git_ref: str, head_ref: str = "") -> str:
    if event_name == "pull_request" and head_ref.strip():
        h = head_ref.strip()
        return h if h.startswith("refs/") else f"refs/heads/{h}"
    if git_ref.startswith("refs/"):
        return git_ref
    return f"refs/heads/{git_ref}"


def is_quota_api_error(err: AscApiError) -> bool:
    if err.status in (402, 429):
        return True
    lowered = err.body.lower()
    if err.status in (403, 409, 422) and any(kw in lowered for kw in QUOTA_KEYWORDS):
        return True
    # When GET /v1/ciWorkflows/{id} already succeeded (200 OK) with the same Admin key,
    # a 403 on POST /v1/ciBuildRuns indicates Xcode Cloud plan/quota gating.
    if err.status == 403:
        return True
    return False


def classify_completed_build_run(
    run_attrs: dict[str, Any],
    actions: list[dict[str, Any]],
) -> tuple[str, str]:
    """Return (outcome, reason) where outcome is 'succeeded' | 'fallback' | 'failed' | 'superseded'."""
    status = (run_attrs.get("completionStatus") or "").upper()
    cancel_reason = (run_attrs.get("cancelReason") or "").upper()

    if status == "SUCCEEDED":
        return ("succeeded", "xcode_cloud_succeeded")

    if status in ("CANCELED", "SKIPPED"):
        if "NEWER_BUILD" in cancel_reason:
            return ("superseded", f"superseded_{cancel_reason.lower()}")
        if "USER" in cancel_reason:
            return ("failed", f"canceled_by_user_{cancel_reason.lower()}")
        return ("fallback", f"xcode_cloud_{status.lower()}_{cancel_reason.lower() or 'system'}")

    if status in ("FAILED", "ERRED"):
        any_action_started = any(
            bool((act.get("attributes") or {}).get("startedDate")) for act in actions
        )
        if not actions or not any_action_started:
            return ("fallback", f"xcode_cloud_{status.lower()}_before_worker_start")
        return ("failed", f"xcode_cloud_build_{status.lower()}")

    return ("failed", f"unknown_completion_status_{status.lower() or 'empty'}")


def write_github_outputs(outputs: dict[str, str], output_path: str | None = None) -> None:
    target = output_path or os.environ.get("GITHUB_OUTPUT")
    for key, val in outputs.items():
        print(f"==> output {key}={val}")
    if not target:
        return
    with open(target, "a", encoding="utf-8") as handle:
        for key, val in outputs.items():
            handle.write(f"{key}={val}\n")


def try_update_github_quota_variable(repo: str, token: str, until_iso: str) -> bool:
    """Best-effort update of XCODE_CLOUD_QUOTA_EXHAUSTED_UNTIL via GitHub Actions Variables API."""
    if not repo or not token:
        return False
    url = f"https://api.github.com/repos/{repo}/actions/variables/XCODE_CLOUD_QUOTA_EXHAUSTED_UNTIL"
    body = json.dumps({"name": "XCODE_CLOUD_QUOTA_EXHAUSTED_UNTIL", "value": until_iso}).encode("utf-8")
    headers = {
        "Authorization": f"Bearer {token}",
        "Accept": "application/vnd.github+json",
        "Content-Type": "application/json",
        "X-GitHub-Api-Version": "2022-11-28",
    }
    req = urllib.request.Request(url, data=body, headers=headers, method="PATCH")
    try:
        with urllib.request.urlopen(req) as resp:
            return 200 <= resp.status < 300
    except urllib.error.HTTPError as exc:
        if exc.code == 404:
            create_url = f"https://api.github.com/repos/{repo}/actions/variables"
            req_post = urllib.request.Request(create_url, data=body, headers=headers, method="POST")
            try:
                with urllib.request.urlopen(req_post) as resp:
                    return 200 <= resp.status < 300
            except urllib.error.URLError:
                return False
        return False
    except urllib.error.URLError:
        return False


def discover_workflow_id_by_name(client: AscClient, app_id: str, action_kind: str, desired_name: str = "") -> str | None:
    try:
        prod_resp = client.request("GET", f"/v1/apps/{app_id}/ciProduct")
    except AscApiError as err:
        if err.status == 404:
            return None
        raise
    prod_data = prod_resp.get("data")
    if not prod_data or not prod_data.get("id"):
        return None
    wf_resp = client.request("GET", f"/v1/ciProducts/{prod_data['id']}/workflows?limit=50")
    workflows = wf_resp.get("data") or []
    if not workflows:
        return None

    if desired_name:
        for wf in workflows:
            attrs = wf.get("attributes") or {}
            if (attrs.get("name") or "").strip().lower() == desired_name.strip().lower():
                return wf["id"]

    keywords = ("testflight", "archive", "release", "main") if action_kind == "archive" else ("test", "pr", "sim", "dev")
    for wf in workflows:
        attrs = wf.get("attributes") or {}
        if not attrs.get("isEnabled", True):
            continue
        name_low = (attrs.get("name") or "").lower()
        if any(kw in name_low for kw in keywords):
            return wf["id"]

    if len(workflows) == 1 and action_kind == "archive":
        return workflows[0]["id"]
    return None


def resolve_git_ref_id(client: AscClient, repo_id: str, target_canonical_ref: str, retries: int = 4, delay_sec: float = 5.0) -> str:
    for attempt in range(retries):
        next_url: str | None = f"/v1/scmRepositories/{repo_id}/scmGitReferences?limit=200"
        while next_url:
            resp = client.request("GET", next_url)
            for item in resp.get("data") or []:
                attrs = item.get("attributes") or {}
                if attrs.get("canonicalName") == target_canonical_ref:
                    return item["id"]
            next_url = (resp.get("links") or {}).get("next")
        if attempt + 1 < retries and delay_sec > 0:
            print(f"==> Git ref '{target_canonical_ref}' not indexed by ASC yet; retrying in {delay_sec:.0f}s...")
            time.sleep(delay_sec)
    raise RuntimeError(f"SCM git reference '{target_canonical_ref}' not found in ASC scmRepository {repo_id}")


def orchestrate_xcode_cloud(
    env: dict[str, str],
    client_factory: Callable[[str, str, str], AscClient] = AscClient,
    now_utc: dt.datetime | None = None,
    sleep_fn: Callable[[float], None] = time.sleep,
) -> int:
    now = now_utc or dt.datetime.now(dt.timezone.utc)
    force_mode = (env.get("XCODE_CLOUD_FORCE_MODE") or "auto").strip().lower()
    event_name = (env.get("GITHUB_EVENT_NAME") or "push").strip()
    git_ref = (env.get("GITHUB_REF") or "refs/heads/main").strip()
    head_ref = (env.get("GITHUB_HEAD_REF") or "").strip()
    explicit_kind = (env.get("XCODE_CLOUD_ACTION_KIND") or "auto").strip().lower()
    action_kind = determine_action_kind(event_name, git_ref, explicit_kind)
    reset_day = int(env.get("XCODE_CLOUD_BILLING_RESET_DAY") or "1")

    if force_mode == "force-hermes-fallback":
        write_github_outputs(
            {
                "need_fallback": "true",
                "action_kind": action_kind,
                "fallback_reason": "forced_hermes_fallback",
            }
        )
        return 0

    if force_mode != "force-xcode-cloud":
        quota_until = parse_quota_until(env.get("XCODE_CLOUD_QUOTA_EXHAUSTED_UNTIL"))
        if quota_until and now < quota_until:
            print(f"==> Short-circuiting Xcode Cloud: quota marked exhausted until {quota_until.isoformat()}.")
            write_github_outputs(
                {
                    "need_fallback": "true",
                    "action_kind": action_kind,
                    "fallback_reason": "quota_short_circuit",
                }
            )
            return 0

    key_id = (env.get("APP_STORE_CONNECT_KEY_ID") or "").strip()
    issuer_id = (env.get("APP_STORE_CONNECT_ISSUER_ID") or "").strip()
    private_key = (env.get("APP_STORE_CONNECT_API_KEY_P8") or "").strip()
    fallback_when_unlinked = (env.get("FALLBACK_WHEN_UNLINKED") or "false").strip().lower() == "true"

    if not (key_id and issuer_id and private_key):
        msg = "App Store Connect API secrets are not configured in GitHub Secrets yet."
        if fallback_when_unlinked:
            print(f"==> {msg} Routing to hermes-macos fallback.")
            write_github_outputs(
                {"need_fallback": "true", "action_kind": action_kind, "fallback_reason": "asc_secrets_unconfigured"}
            )
            return 0
        print(f"::notice::{msg} Skipping Xcode Cloud trigger until configured.")
        write_github_outputs(
            {"need_fallback": "false", "action_kind": action_kind, "fallback_reason": "asc_secrets_unconfigured_skip"}
        )
        return 0

    client = client_factory(key_id, issuer_id, private_key)
    app_id = (env.get("APP_STORE_CONNECT_APP_ID") or DEFAULT_APP_ID).strip()
    workflow_id = (
        env.get("XCODE_CLOUD_ARCHIVE_WORKFLOW_ID") if action_kind == "archive" else env.get("XCODE_CLOUD_TEST_WORKFLOW_ID")
    ) or ""
    workflow_id = workflow_id.strip()

    if not workflow_id and app_id:
        desired_name = (
            env.get("XCODE_CLOUD_ARCHIVE_WORKFLOW_NAME", "")
            if action_kind == "archive"
            else env.get("XCODE_CLOUD_TEST_WORKFLOW_NAME", "")
        )
        workflow_id = discover_workflow_id_by_name(client, app_id, action_kind, desired_name) or ""

    if not workflow_id:
        msg = f"No Xcode Cloud workflow configured or discovered for action_kind='{action_kind}'."
        if fallback_when_unlinked:
            print(f"==> {msg} Routing to hermes-macos fallback.")
            write_github_outputs(
                {"need_fallback": "true", "action_kind": action_kind, "fallback_reason": "xcode_cloud_workflow_unlinked"}
            )
            return 0
        print(f"::notice::{msg} Complete one-time Xcode Cloud link in App Store Connect to enable.")
        write_github_outputs(
            {
                "need_fallback": "false",
                "action_kind": action_kind,
                "fallback_reason": "xcode_cloud_workflow_unlinked_skip",
            }
        )
        return 0

    wf_resp = client.request("GET", f"/v1/ciWorkflows/{workflow_id}?include=repository")
    wf_data = wf_resp.get("data") or {}
    wf_name = (wf_data.get("attributes") or {}).get("name") or workflow_id
    repo_rel = ((wf_data.get("relationships") or {}).get("repository") or {}).get("data") or {}
    scm_repo_id = repo_rel.get("id")
    if not scm_repo_id:
        repo_resp = client.request("GET", f"/v1/ciWorkflows/{workflow_id}/repository")
        scm_repo_id = (repo_resp.get("data") or {}).get("id")
    if not scm_repo_id:
        raise RuntimeError(f"Could not determine scmRepository ID for ciWorkflow {workflow_id}")

    target_ref = canonical_git_ref(event_name, git_ref, head_ref)
    ref_id = resolve_git_ref_id(client, scm_repo_id, target_ref)
    print(f"==> Triggering Xcode Cloud workflow '{wf_name}' ({workflow_id}) for {target_ref} ({ref_id})...")

    create_payload = {
        "data": {
            "type": "ciBuildRuns",
            "attributes": {},
            "relationships": {
                "workflow": {"data": {"type": "ciWorkflows", "id": workflow_id}},
                "sourceBranchOrTag": {"data": {"type": "scmGitReferences", "id": ref_id}},
            },
        }
    }

    try:
        run_resp = client.request("POST", "/v1/ciBuildRuns", create_payload)
    except AscApiError as err:
        if is_quota_api_error(err):
            until_iso = default_next_reset_utc(now, reset_day=reset_day)
            print(f"::warning::Xcode Cloud rejected build start ({err.status}); routing to hermes-macos fallback.")
            updated = try_update_github_quota_variable(
                env.get("GITHUB_REPOSITORY", ""),
                env.get("GH_VARIABLES_TOKEN", ""),
                until_iso,
            )
            if updated:
                print(f"==> Updated XCODE_CLOUD_QUOTA_EXHAUSTED_UNTIL={until_iso}")
            write_github_outputs(
                {
                    "need_fallback": "true",
                    "action_kind": action_kind,
                    "fallback_reason": f"asc_post_http_{err.status}",
                    "recommended_exhausted_until": until_iso,
                }
            )
            return 0
        raise

    run_data = run_resp.get("data") or {}
    run_id = run_data.get("id")
    run_num = (run_data.get("attributes") or {}).get("number")
    if not run_id:
        raise RuntimeError(f"ASC POST /v1/ciBuildRuns returned no run id: {run_resp}")

    print(f"==> Started Xcode Cloud build run #{run_num} (id={run_id}). Polling status...")
    poll_interval = float(env.get("XCODE_CLOUD_POLL_INTERVAL_SEC") or "30")
    poll_timeout = float(env.get("XCODE_CLOUD_POLL_TIMEOUT_SEC") or "2700")
    queue_timeout = float(env.get("XCODE_CLOUD_QUEUE_TIMEOUT_SEC") or "900")
    started_poll = time.monotonic()

    while True:
        elapsed = time.monotonic() - started_poll
        if elapsed > poll_timeout:
            raise TimeoutError(f"Timed out after {poll_timeout:.0f}s waiting for Xcode Cloud run {run_id}")

        status_resp = client.request("GET", f"/v1/ciBuildRuns/{run_id}")
        attrs = (status_resp.get("data") or {}).get("attributes") or {}
        progress = (attrs.get("executionProgress") or "").upper()
        comp_status = (attrs.get("completionStatus") or "").upper()
        started_date = attrs.get("startedDate")
        print(f"    [{int(elapsed)}s] progress={progress} status={comp_status or '-'} started={started_date or '-'}")

        if progress == "COMPLETE":
            actions_resp = client.request("GET", f"/v1/ciBuildRuns/{run_id}/actions?limit=50")
            actions = actions_resp.get("data") or []
            outcome, reason = classify_completed_build_run(attrs, actions)
            if outcome in ("succeeded", "superseded"):
                write_github_outputs(
                    {
                        "need_fallback": "false",
                        "action_kind": action_kind,
                        "fallback_reason": reason,
                        "xcode_cloud_run_id": run_id,
                    }
                )
                return 0
            if outcome == "fallback":
                until_iso = default_next_reset_utc(now, reset_day=reset_day)
                print(f"::warning::Xcode Cloud run did not execute ({reason}); falling back to hermes-macos.")
                try_update_github_quota_variable(
                    env.get("GITHUB_REPOSITORY", ""),
                    env.get("GH_VARIABLES_TOKEN", ""),
                    until_iso,
                )
                write_github_outputs(
                    {
                        "need_fallback": "true",
                        "action_kind": action_kind,
                        "fallback_reason": reason,
                        "recommended_exhausted_until": until_iso,
                        "xcode_cloud_run_id": run_id,
                    }
                )
                return 0

            print(f"::error::Xcode Cloud build #{run_num} failed ({reason}):", file=sys.stderr)
            for act in actions:
                a_attrs = act.get("attributes") or {}
                print(
                    f"  - action '{a_attrs.get('name')}' ({a_attrs.get('actionType')}): "
                    f"status={a_attrs.get('completionStatus')} issues={a_attrs.get('issueCounts')}",
                    file=sys.stderr,
                )
            write_github_outputs(
                {
                    "need_fallback": "false",
                    "action_kind": action_kind,
                    "fallback_reason": reason,
                    "xcode_cloud_run_id": run_id,
                }
            )
            return 1

        if progress == "PENDING" and not started_date and elapsed > queue_timeout:
            until_iso = default_next_reset_utc(now, reset_day=reset_day)
            print(
                f"::warning::Xcode Cloud run {run_id} remained PENDING for >{queue_timeout:.0f}s; "
                "canceling and falling back to hermes-macos."
            )
            try:
                client.request("DELETE", f"/v1/ciBuildRuns/{run_id}")
            except AscApiError:
                pass
            write_github_outputs(
                {
                    "need_fallback": "true",
                    "action_kind": action_kind,
                    "fallback_reason": "xcode_cloud_queue_timeout",
                    "recommended_exhausted_until": until_iso,
                    "xcode_cloud_run_id": run_id,
                }
            )
            return 0

        sleep_fn(poll_interval)


def compute_next_build_number(
    project_yml_path: pathlib.Path,
    client: AscClient | None = None,
    app_id: str = DEFAULT_APP_ID,
) -> int:
    text = project_yml_path.read_text(encoding="utf-8")
    match = re.search(r'CURRENT_PROJECT_VERSION:\s*"([0-9]+)"', text)
    local_ver = int(match.group(1)) if match else 1
    highest_asc = 0
    if client is not None and app_id:
        resp = client.request("GET", f"/v1/builds?filter[app]={urllib.parse.quote(app_id)}&sort=-uploadedDate&limit=25")
        for item in resp.get("data") or []:
            ver_str = ((item.get("attributes") or {}).get("version") or "").strip()
            if ver_str.isdigit():
                highest_asc = max(highest_asc, int(ver_str))
    return max(local_ver, highest_asc + 1)


def stamp_project_yml_build_number(project_yml_path: pathlib.Path, build_number: int) -> None:
    text = project_yml_path.read_text(encoding="utf-8")
    updated, count = re.subn(
        r'(CURRENT_PROJECT_VERSION:\s*")[0-9]+(")',
        rf"\g<1>{build_number}\2",
        text,
    )
    if count == 0:
        raise RuntimeError(f"CURRENT_PROJECT_VERSION not found in {project_yml_path}")
    project_yml_path.write_text(updated, encoding="utf-8")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="App Store Connect Xcode Cloud router & build-number helper.")
    sub = parser.add_subparsers(dest="cmd", required=True)

    sub.add_parser("run", help="Trigger Xcode Cloud via ASC API or emit need_fallback=true on quota exhaustion.")

    nb = sub.add_parser("next-build-number", help="Compute/stamp monotonic TestFlight build number via ASC API.")
    nb.add_argument("--project-yml", default="project.yml", help="Path to project.yml")
    nb.add_argument("--app-id", default=os.environ.get("APP_STORE_CONNECT_APP_ID", DEFAULT_APP_ID))
    nb.add_argument("--stamp", action="store_true", help="Rewrite CURRENT_PROJECT_VERSION in project.yml")

    args = parser.parse_args(argv)
    if args.cmd == "run":
        return orchestrate_xcode_cloud(dict(os.environ))

    if args.cmd == "next-build-number":
        key_id = (os.environ.get("APP_STORE_CONNECT_KEY_ID") or "").strip()
        issuer_id = (os.environ.get("APP_STORE_CONNECT_ISSUER_ID") or "").strip()
        private_key = (os.environ.get("APP_STORE_CONNECT_API_KEY_P8") or "").strip()
        client = AscClient(key_id, issuer_id, private_key) if (key_id and issuer_id and private_key) else None
        path = pathlib.Path(args.project_yml)
        next_num = compute_next_build_number(path, client=client, app_id=args.app_id)
        if args.stamp:
            stamp_project_yml_build_number(path, next_num)
            print(f"==> Stamped CURRENT_PROJECT_VERSION={next_num} in {path}", file=sys.stderr)
        print(next_num)
        return 0

    return 1


if __name__ == "__main__":
    raise SystemExit(main())
