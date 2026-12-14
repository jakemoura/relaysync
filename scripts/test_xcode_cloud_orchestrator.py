#!/usr/bin/env python3
"""Unit tests for scripts/xcode_cloud_orchestrator.py."""

from __future__ import annotations

import base64
import datetime as dt
import json
import os
import pathlib
import subprocess
import tempfile
import unittest
from typing import Any

import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import xcode_cloud_orchestrator as orch  # noqa: E402


class FakeAscClient:
    def __init__(self, responses: list[tuple[str, str, Any]]):
        self.responses = list(responses)
        self.calls: list[tuple[str, str, Any]] = []

    def request(self, method: str, path: str, body: dict[str, Any] | None = None) -> dict[str, Any]:
        self.calls.append((method, path, body))
        if not self.responses:
            raise AssertionError(f"Unexpected ASC request: {method} {path}")
        exp_method, exp_prefix, result = self.responses.pop(0)
        if method != exp_method or not path.startswith(exp_prefix):
            raise AssertionError(f"Expected {exp_method} {exp_prefix}*, got {method} {path}")
        if isinstance(result, Exception):
            raise result
        return result


class XcodeCloudOrchestratorTests(unittest.TestCase):
    def test_mint_asc_jwt_produces_valid_es256_compact_jws(self) -> None:
        pem = subprocess.check_output(
            ["openssl", "ecparam", "-name", "prime256v1", "-genkey", "-noout"],
            text=True,
        )
        pkcs8 = subprocess.check_output(
            ["openssl", "pkcs8", "-topk8", "-nocrypt"],
            input=pem,
            text=True,
        )
        token = orch.mint_asc_jwt("TESTKEY123", "00000000-1111-2222-3333-444444444444", pkcs8, now_ts=1_800_000_000)
        parts = token.split(".")
        self.assertEqual(len(parts), 3)

        def decode_seg(seg: str) -> bytes:
            pad = "=" * ((4 - len(seg) % 4) % 4)
            return base64.urlsafe_b64decode(seg + pad)

        header = json.loads(decode_seg(parts[0]))
        payload = json.loads(decode_seg(parts[1]))
        sig = decode_seg(parts[2])
        self.assertEqual(header["alg"], "ES256")
        self.assertEqual(header["kid"], "TESTKEY123")
        self.assertEqual(payload["aud"], "appstoreconnect-v1")
        self.assertLessEqual(payload["exp"] - payload["iat"], 1200)
        self.assertEqual(len(sig), 64)

    def test_quota_short_circuit_skips_api_when_future_timestamp_set(self) -> None:
        with tempfile.NamedTemporaryFile(mode="w+", delete=False) as out_f:
            out_path = out_f.name
        try:
            old_out = os.environ.get("GITHUB_OUTPUT")
            os.environ["GITHUB_OUTPUT"] = out_path
            now = dt.datetime(2026, 12, 15, 12, 0, tzinfo=dt.timezone.utc)
            rc = orch.orchestrate_xcode_cloud(
                {
                    "XCODE_CLOUD_QUOTA_EXHAUSTED_UNTIL": "2027-01-01T00:00:00Z",
                    "GITHUB_EVENT_NAME": "push",
                    "GITHUB_REF": "refs/heads/main",
                },
                client_factory=lambda *_: (_ for _ in ()).throw(AssertionError("API must not be called")),
                now_utc=now,
            )
            self.assertEqual(rc, 0)
            out_text = pathlib.Path(out_path).read_text(encoding="utf-8")
            self.assertIn("need_fallback=true", out_text)
            self.assertIn("action_kind=archive", out_text)
            self.assertIn("fallback_reason=quota_short_circuit", out_text)
        finally:
            if old_out is None:
                os.environ.pop("GITHUB_OUTPUT", None)
            else:
                os.environ["GITHUB_OUTPUT"] = old_out
            os.remove(out_path)

    def test_expired_quota_timestamp_proceeds_to_xcode_cloud_and_succeeds(self) -> None:
        fake = FakeAscClient(
            [
                (
                    "GET",
                    "/v1/ciWorkflows/wf-123",
                    {
                        "data": {
                            "id": "wf-123",
                            "attributes": {"name": "TestFlight"},
                            "relationships": {"repository": {"data": {"id": "repo-1"}}},
                        }
                    },
                ),
                (
                    "GET",
                    "/v1/scmRepositories/repo-1/scmGitReferences",
                    {"data": [{"id": "ref-main", "attributes": {"canonicalName": "refs/heads/main"}}]},
                ),
                (
                    "POST",
                    "/v1/ciBuildRuns",
                    {"data": {"id": "run-99", "attributes": {"number": 42}}},
                ),
                (
                    "GET",
                    "/v1/ciBuildRuns/run-99",
                    {
                        "data": {
                            "id": "run-99",
                            "attributes": {
                                "executionProgress": "COMPLETE",
                                "completionStatus": "SUCCEEDED",
                                "startedDate": "2026-12-15T12:01:00Z",
                            },
                        }
                    },
                ),
                ("GET", "/v1/ciBuildRuns/run-99/actions", {"data": []}),
            ]
        )
        with tempfile.NamedTemporaryFile(mode="w+", delete=False) as out_f:
            out_path = out_f.name
        try:
            os.environ["GITHUB_OUTPUT"] = out_path
            now = dt.datetime(2027, 1, 2, 0, 0, tzinfo=dt.timezone.utc)
            rc = orch.orchestrate_xcode_cloud(
                {
                    "XCODE_CLOUD_QUOTA_EXHAUSTED_UNTIL": "2027-01-01T00:00:00Z",
                    "APP_STORE_CONNECT_KEY_ID": "KEY1",
                    "APP_STORE_CONNECT_ISSUER_ID": "ISS1",
                    "APP_STORE_CONNECT_API_KEY_P8": "DUMMY",
                    "XCODE_CLOUD_ARCHIVE_WORKFLOW_ID": "wf-123",
                    "GITHUB_EVENT_NAME": "push",
                    "GITHUB_REF": "refs/heads/main",
                },
                client_factory=lambda *_: fake,
                now_utc=now,
                sleep_fn=lambda _: None,
            )
            self.assertEqual(rc, 0)
            out_text = pathlib.Path(out_path).read_text(encoding="utf-8")
            self.assertIn("need_fallback=false", out_text)
            self.assertIn("xcode_cloud_run_id=run-99", out_text)
        finally:
            os.environ.pop("GITHUB_OUTPUT", None)
            os.remove(out_path)

    def test_post_403_quota_rejection_triggers_hermes_fallback(self) -> None:
        fake = FakeAscClient(
            [
                (
                    "GET",
                    "/v1/ciWorkflows/wf-test",
                    {
                        "data": {
                            "id": "wf-test",
                            "attributes": {"name": "Simulator Tests"},
                            "relationships": {"repository": {"data": {"id": "repo-1"}}},
                        }
                    },
                ),
                (
                    "GET",
                    "/v1/scmRepositories/repo-1/scmGitReferences",
                    {"data": [{"id": "ref-pr", "attributes": {"canonicalName": "refs/heads/feat/health"}}]},
                ),
                (
                    "POST",
                    "/v1/ciBuildRuns",
                    orch.AscApiError(403, '{"errors":[{"detail":"Monthly compute hours quota reached"}]}'),
                ),
            ]
        )
        with tempfile.NamedTemporaryFile(mode="w+", delete=False) as out_f:
            out_path = out_f.name
        try:
            os.environ["GITHUB_OUTPUT"] = out_path
            rc = orch.orchestrate_xcode_cloud(
                {
                    "APP_STORE_CONNECT_KEY_ID": "KEY1",
                    "APP_STORE_CONNECT_ISSUER_ID": "ISS1",
                    "APP_STORE_CONNECT_API_KEY_P8": "DUMMY",
                    "XCODE_CLOUD_TEST_WORKFLOW_ID": "wf-test",
                    "GITHUB_EVENT_NAME": "pull_request",
                    "GITHUB_REF": "refs/pull/12/merge",
                    "GITHUB_HEAD_REF": "feat/health",
                },
                client_factory=lambda *_: fake,
                now_utc=dt.datetime(2026, 12, 20, 8, 0, tzinfo=dt.timezone.utc),
                sleep_fn=lambda _: None,
            )
            self.assertEqual(rc, 0)
            out_text = pathlib.Path(out_path).read_text(encoding="utf-8")
            self.assertIn("need_fallback=true", out_text)
            self.assertIn("action_kind=test", out_text)
            self.assertIn("recommended_exhausted_until=2027-01-01T00:00:00Z", out_text)
        finally:
            os.environ.pop("GITHUB_OUTPUT", None)
            os.remove(out_path)

    def test_real_compile_failure_exits_nonzero_without_fallback(self) -> None:
        fake = FakeAscClient(
            [
                (
                    "GET",
                    "/v1/ciWorkflows/wf-test",
                    {
                        "data": {
                            "id": "wf-test",
                            "attributes": {"name": "Simulator Tests"},
                            "relationships": {"repository": {"data": {"id": "repo-1"}}},
                        }
                    },
                ),
                (
                    "GET",
                    "/v1/scmRepositories/repo-1/scmGitReferences",
                    {"data": [{"id": "ref-dev", "attributes": {"canonicalName": "refs/heads/dev"}}]},
                ),
                ("POST", "/v1/ciBuildRuns", {"data": {"id": "run-fail", "attributes": {"number": 8}}}),
                (
                    "GET",
                    "/v1/ciBuildRuns/run-fail",
                    {
                        "data": {
                            "id": "run-fail",
                            "attributes": {
                                "executionProgress": "COMPLETE",
                                "completionStatus": "FAILED",
                                "startedDate": "2026-12-20T08:01:00Z",
                            },
                        }
                    },
                ),
                (
                    "GET",
                    "/v1/ciBuildRuns/run-fail/actions",
                    {
                        "data": [
                            {
                                "id": "act-1",
                                "attributes": {
                                    "name": "Test - iOS",
                                    "actionType": "TEST",
                                    "startedDate": "2026-12-20T08:01:10Z",
                                    "completionStatus": "FAILED",
                                    "issueCounts": {"errors": 2, "testFailures": 1},
                                },
                            }
                        ]
                    },
                ),
            ]
        )
        with tempfile.NamedTemporaryFile(mode="w+", delete=False) as out_f:
            out_path = out_f.name
        try:
            os.environ["GITHUB_OUTPUT"] = out_path
            rc = orch.orchestrate_xcode_cloud(
                {
                    "APP_STORE_CONNECT_KEY_ID": "KEY1",
                    "APP_STORE_CONNECT_ISSUER_ID": "ISS1",
                    "APP_STORE_CONNECT_API_KEY_P8": "DUMMY",
                    "XCODE_CLOUD_TEST_WORKFLOW_ID": "wf-test",
                    "GITHUB_EVENT_NAME": "push",
                    "GITHUB_REF": "refs/heads/dev",
                },
                client_factory=lambda *_: fake,
                sleep_fn=lambda _: None,
            )
            self.assertEqual(rc, 1)
            out_text = pathlib.Path(out_path).read_text(encoding="utf-8")
            self.assertIn("need_fallback=false", out_text)
        finally:
            os.environ.pop("GITHUB_OUTPUT", None)
            os.remove(out_path)

    def test_next_build_number_exceeds_uploaded_asc_builds(self) -> None:
        fake = FakeAscClient(
            [
                (
                    "GET",
                    "/v1/builds",
                    {
                        "data": [
                            {"id": "b1", "attributes": {"version": "38"}},
                            {"id": "b2", "attributes": {"version": "34"}},
                        ]
                    },
                )
            ]
        )
        with tempfile.NamedTemporaryFile(mode="w+", suffix=".yml", delete=False) as yf:
            yf.write('name: RelaySync\nsettings:\n  base:\n    CURRENT_PROJECT_VERSION: "34"\n')
            yml_path = pathlib.Path(yf.name)
        try:
            nxt = orch.compute_next_build_number(yml_path, client=fake, app_id="1000000000")
            self.assertEqual(nxt, 39)
            orch.stamp_project_yml_build_number(yml_path, nxt)
            self.assertIn('CURRENT_PROJECT_VERSION: "39"', yml_path.read_text(encoding="utf-8"))
        finally:
            yml_path.unlink(missing_ok=True)


if __name__ == "__main__":
    unittest.main()
