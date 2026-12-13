#!/usr/bin/env python3
"""
Generates `Shortcuts/RelaySyncImport.unsigned.shortcut` — a valid Apple Shortcuts
binary plist that reads `relaysync_sync.json` from the user's `RelaySync` folder
(selected once on import via WFWorkflowImportQuestions) and logs the batch
into Apple Health:
  - Heart Rate Variability (ms)
  - Heart Rate (count/min)
  - Resting Heart Rate (count/min)
  - Oxygen Saturation (%)
  - Respiratory Rate (count/min)
  - Steps (count)
  - Body Temperature (degF)
  - Sleep (In Bed / Asleep / Core / Deep / REM / Awake)

Sign on macOS before distributing to iOS 15+:
  shortcuts sign --mode anyone \
    --input Shortcuts/RelaySyncImport.unsigned.shortcut \
    --output WhoopBevelSync/Resources/RelaySyncImport.shortcut
"""

import os
import plistlib
import uuid

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT_DIR = os.path.join(ROOT, "Shortcuts")
OUT_PATH = os.path.join(OUT_DIR, "RelaySyncImport.unsigned.shortcut")

OBJ_CHAR = "\ufffc"


def new_uuid() -> str:
    return str(uuid.uuid4()).upper()


def action_output_token(output_uuid: str, output_name: str, aggrandizements=None) -> dict:
    token = {
        "OutputName": output_name,
        "OutputUUID": output_uuid,
        "Type": "ActionOutput",
    }
    if aggrandizements:
        token["Aggrandizements"] = aggrandizements
    return token


def action_output_attachment(output_uuid: str, output_name: str) -> dict:
    return {
        "Value": action_output_token(output_uuid, output_name),
        "WFSerializationType": "WFTextTokenAttachment",
    }


def repeat_item_key_token_string(dict_key: str) -> dict:
    """Builds a WFTextTokenString referencing Repeat Item -> Dictionary Value for `dict_key`."""
    return {
        "Value": {
            "attachmentsByRange": {
                "{0, 1}": {
                    "Aggrandizements": [
                        {
                            "CoercionItemClass": "WFDictionaryContentItem",
                            "Type": "WFCoercionVariableAggrandizement",
                        },
                        {
                            "DictionaryKey": dict_key,
                            "Type": "WFDictionaryValueVariableAggrandizement",
                        },
                    ],
                    "Type": "Variable",
                    "VariableName": "Repeat Item",
                }
            },
            "string": OBJ_CHAR,
        },
        "WFSerializationType": "WFTextTokenString",
    }


def repeat_item_key_attachment(dict_key: str) -> dict:
    """Builds a WFTextTokenAttachment referencing Repeat Item -> Dictionary Value for `dict_key`."""
    return {
        "Value": {
            "Aggrandizements": [
                {
                    "CoercionItemClass": "WFDictionaryContentItem",
                    "Type": "WFCoercionVariableAggrandizement",
                },
                {
                    "DictionaryKey": dict_key,
                    "Type": "WFDictionaryValueVariableAggrandizement",
                },
            ],
            "Type": "Variable",
            "VariableName": "Repeat Item",
        },
        "WFSerializationType": "WFTextTokenAttachment",
    }


def add_quantity_loop(actions: list, dict_uuid: str, json_key: str, health_type: str, unit: str):
    """Reads each sample's value before passing it to Log Health Sample."""
    get_val_uuid = new_uuid()
    group_uuid = new_uuid()
    magnitude_uuid = new_uuid()
    log_uuid = new_uuid()
    end_uuid = new_uuid()

    # 1. Get Dictionary Value for `json_key`
    actions.append({
        "WFWorkflowActionIdentifier": "is.workflow.actions.getvalueforkey",
        "WFWorkflowActionParameters": {
            "UUID": get_val_uuid,
            "WFDictionaryKey": json_key,
            "WFInput": action_output_attachment(dict_uuid, "Dictionary"),
        },
    })

    # 2. Repeat with Each item in Dictionary Value
    actions.append({
        "WFWorkflowActionIdentifier": "is.workflow.actions.repeat.each",
        "WFWorkflowActionParameters": {
            "GroupingIdentifier": group_uuid,
            "WFControlFlowMode": 0,
            "WFInput": action_output_attachment(get_val_uuid, "Dictionary Value"),
        },
    })

    actions.append({
        "WFWorkflowActionIdentifier": "is.workflow.actions.getvalueforkey",
        "WFWorkflowActionParameters": {
            "UUID": magnitude_uuid,
            "WFDictionaryKey": "value",
            "WFInput": {
                "Value": {"Type": "Variable", "VariableName": "Repeat Item"},
                "WFSerializationType": "WFTextTokenAttachment",
            },
        },
    })

    actions.append({
        "WFWorkflowActionIdentifier": "is.workflow.actions.health.quantity.log",
        "WFWorkflowActionParameters": {
            "UUID": log_uuid,
            "WFQuantitySampleType": health_type,
            "WFQuantitySampleQuantity": {
                "Value": {
                    # Health quantities store the token directly, not a text attachment.
                    "Magnitude": action_output_token(magnitude_uuid, "Dictionary Value", [{
                        "Type": "WFCoercionVariableAggrandizement",
                        "CoercionItemClass": "WFNumberContentItem",
                    }]),
                    "Unit": unit,
                },
                "WFSerializationType": "WFQuantityFieldValue",
            },
            "WFQuantitySampleAdditionalQuantity": {
                "Value": {
                    "Unit": unit,
                },
                "WFSerializationType": "WFQuantityFieldValue",
            },
            "WFQuantitySampleDate": repeat_item_key_token_string("date"),
        },
    })

    # End Repeat
    actions.append({
        "WFWorkflowActionIdentifier": "is.workflow.actions.repeat.each",
        "WFWorkflowActionParameters": {
            "GroupingIdentifier": group_uuid,
            "UUID": end_uuid,
            "WFControlFlowMode": 2,
        },
    })


def add_sleep_loop(actions: list, dict_uuid: str):
    """Appends: Get Dictionary Value('sleep') -> Repeat with Each -> Log Health Sample (Sleep) -> End Repeat."""
    get_val_uuid = new_uuid()
    group_uuid = new_uuid()
    log_uuid = new_uuid()
    end_uuid = new_uuid()

    actions.append({
        "WFWorkflowActionIdentifier": "is.workflow.actions.getvalueforkey",
        "WFWorkflowActionParameters": {
            "UUID": get_val_uuid,
            "WFDictionaryKey": "sleep",
            "WFInput": action_output_attachment(dict_uuid, "Dictionary"),
        },
    })

    actions.append({
        "WFWorkflowActionIdentifier": "is.workflow.actions.repeat.each",
        "WFWorkflowActionParameters": {
            "GroupingIdentifier": group_uuid,
            "WFControlFlowMode": 0,
            "WFInput": action_output_attachment(get_val_uuid, "Dictionary Value"),
        },
    })

    actions.append({
        "WFWorkflowActionIdentifier": "is.workflow.actions.health.quantity.log",
        "WFWorkflowActionParameters": {
            "UUID": log_uuid,
            "WFQuantitySampleType": "Sleep",
            "WFCategorySampleEnumeration": repeat_item_key_attachment("stage"),
            "WFQuantitySampleDate": repeat_item_key_token_string("start"),
            "WFSampleEndDate": repeat_item_key_token_string("end"),
        },
    })

    actions.append({
        "WFWorkflowActionIdentifier": "is.workflow.actions.repeat.each",
        "WFWorkflowActionParameters": {
            "GroupingIdentifier": group_uuid,
            "UUID": end_uuid,
            "WFControlFlowMode": 2,
        },
    })


def audit_shortcut_plist(workflow: dict, require_universal: bool = True) -> list:
    """Validates action bindings, sample types, import question indices, and universal compatibility."""
    issues = []
    actions = workflow.get("WFWorkflowActions", [])
    if len(actions) < 4:
        return [f"Expected >= 4 actions, found {len(actions)}"]

    if require_universal:
        doc_picker_indices = []
        for idx, action in enumerate(actions):
            ident = action.get("WFWorkflowActionIdentifier", "")
            params = action.get("WFWorkflowActionParameters", {})
            if ident == "is.workflow.actions.documentpicker.open":
                doc_picker_indices.append(idx)
            if not ident.startswith("is.workflow.actions.") or "AppIntentDescriptor" in params:
                descriptor = params.get("AppIntentDescriptor", {})
                team_id = descriptor.get("TeamIdentifier", "unknown")
                bundle_id = descriptor.get("BundleIdentifier", ident)
                issues.append(
                    f"Action [{idx}] is bound to non-universal AppIntent ({bundle_id}, TeamID={team_id}); "
                    "public link must keep only built-in Apple Shortcuts actions"
                )
        if not doc_picker_indices:
            issues.append("Universal shortcut is missing is.workflow.actions.documentpicker.open fallback")
        else:
            questions = workflow.get("WFWorkflowImportQuestions", [])
            wffile_questions = [q for q in questions if q.get("ParameterKey") == "WFFile"]
            if not wffile_questions:
                issues.append("Universal shortcut is missing WFWorkflowImportQuestions entry for WFFile")
            else:
                q_idx = wffile_questions[0].get("ActionIndex")
                if q_idx not in doc_picker_indices:
                    issues.append(
                        f"WFWorkflowImportQuestions ActionIndex={q_idx} does not match Get File action at {doc_picker_indices}"
                    )

    seen_outputs = {}
    active_group = None
    expected_types = {
        "Heart Rate Variability",
        "Heart Rate",
        "Resting Heart Rate",
        "Oxygen Saturation",
        "Respiratory Rate",
        "Steps",
        "Body Temperature",
    }
    found_types = set()

    for idx, action in enumerate(actions):
        ident = action.get("WFWorkflowActionIdentifier", "")
        params = action.get("WFWorkflowActionParameters", {})
        if ident == "is.workflow.actions.repeat.each":
            active_group = params.get("GroupingIdentifier") if params.get("WFControlFlowMode") == 0 else None

        sample_type = params.get("WFQuantitySampleType")
        if sample_type == "Blood Oxygen":
            issues.append(f"Action [{idx}] uses invalid sample type 'Blood Oxygen' instead of 'Oxygen Saturation'")

        quantity = params.get("WFQuantitySampleQuantity")
        if quantity:
            found_types.add(sample_type)
            magnitude = quantity.get("Value", {}).get("Magnitude", {})
            out_uuid = magnitude.get("OutputUUID")
            if not out_uuid or out_uuid not in seen_outputs:
                issues.append(
                    f"Action [{idx}] ({sample_type}) references OutputUUID={out_uuid} before it is produced"
                )
            elif seen_outputs[out_uuid] != active_group:
                issues.append(
                    f"Action [{idx}] ({sample_type}) references OutputUUID={out_uuid} from wrong Repeat group"
                )

        if "UUID" in params and ident != "is.workflow.actions.health.quantity.log":
            seen_outputs[params["UUID"]] = active_group

    missing = expected_types - found_types
    if missing:
        issues.append(f"Missing expected Health quantity sample types: {sorted(missing)}")

    return issues


def build_shortcut() -> dict:
    actions = []

    # Action 0: Comment explaining zero-folder Run Sync + Bevel auto-sync + universal sharing rule
    actions.append({
        "WFWorkflowActionIdentifier": "is.workflow.actions.comment",
        "WFWorkflowActionParameters": {
            "WFCommentActionText": (
                "RelaySync Import logs Heart Rate, HRV, Resting HR, Oxygen Saturation, "
                "Respiratory Rate, Steps, Body Temperature, and Sleep into Apple Health.\n"
                "• Tapping Run Sync inside RelaySync sends data directly via Shortcut Input (no folder needed).\n"
                "• For automatic background sync when Bevel opens, pick your 'RelaySync' folder inside On My iPhone "
                "when adding this Shortcut (or replace Get File inside Otherwise with your app's "
                "'Export Latest RelaySync Data' action — keep built-in actions intact when sharing an iCloud link)."
            )
        },
    })

    # Action 1..5: Prefer direct Shortcut Input when present; Otherwise fall back to Get File (silent if missing)
    source_group_uuid = new_uuid()
    input_text_uuid = new_uuid()
    get_file_uuid = new_uuid()
    source_if_uuid = new_uuid()

    actions.append({
        "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
        "WFWorkflowActionParameters": {
            "GroupingIdentifier": source_group_uuid,
            "WFCondition": 100,  # has any value
            "WFControlFlowMode": 0,
            "WFInput": {
                "Type": "Variable",
                "Variable": {
                    "Value": {"Type": "ExtensionInput"},
                    "WFSerializationType": "WFTextTokenAttachment",
                },
            },
        },
    })

    actions.append({
        "WFWorkflowActionIdentifier": "is.workflow.actions.gettext",
        "WFWorkflowActionParameters": {
            "UUID": input_text_uuid,
            "WFTextActionText": {
                "Value": {
                    "attachmentsByRange": {
                        "{0, 1}": {"Type": "ExtensionInput"},
                    },
                    "string": OBJ_CHAR,
                },
                "WFSerializationType": "WFTextTokenString",
            },
        },
    })

    actions.append({
        "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
        "WFWorkflowActionParameters": {
            "GroupingIdentifier": source_group_uuid,
            "WFControlFlowMode": 1,  # Otherwise
        },
    })

    get_file_action_index = len(actions)
    actions.append({
        "WFWorkflowActionIdentifier": "is.workflow.actions.documentpicker.open",
        "WFWorkflowActionParameters": {
            "UUID": get_file_uuid,
            "WFFileErrorIfNotFound": False,
            "WFGetFilePath": "relaysync_sync.json",
            "WFShowFilePicker": False,
        },
    })

    actions.append({
        "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
        "WFWorkflowActionParameters": {
            "GroupingIdentifier": source_group_uuid,
            "UUID": source_if_uuid,
            "WFControlFlowMode": 2,  # End If -> If Result
        },
    })

    # Action 6..8: If [If Result] does not have any value -> Stop This Shortcut cleanly
    guard_group_uuid = new_uuid()
    guard_end_uuid = new_uuid()
    actions.append({
        "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
        "WFWorkflowActionParameters": {
            "GroupingIdentifier": guard_group_uuid,
            "WFCondition": 101,  # does not have any value
            "WFControlFlowMode": 0,
            "WFInput": {
                "Type": "Variable",
                "Variable": action_output_attachment(source_if_uuid, "If Result"),
            },
        },
    })
    actions.append({
        "WFWorkflowActionIdentifier": "is.workflow.actions.exit",
        "WFWorkflowActionParameters": {},
    })
    actions.append({
        "WFWorkflowActionIdentifier": "is.workflow.actions.conditional",
        "WFWorkflowActionParameters": {
            "GroupingIdentifier": guard_group_uuid,
            "UUID": guard_end_uuid,
            "WFControlFlowMode": 2,
        },
    })

    # Action 9: Parse JSON into Dictionary from If Result
    dict_uuid = new_uuid()
    actions.append({
        "WFWorkflowActionIdentifier": "is.workflow.actions.detect.dictionary",
        "WFWorkflowActionParameters": {
            "UUID": dict_uuid,
            "WFInput": action_output_attachment(source_if_uuid, "If Result"),
        },
    })

    # Action 10..49: Loop each biometric metric array
    metrics = [
        ("hrv", "Heart Rate Variability", "ms"),
        ("heart_rate", "Heart Rate", "count/min"),
        ("resting_hr", "Resting Heart Rate", "count/min"),
        ("spo2", "Oxygen Saturation", "%"),
        ("respiratory_rate", "Respiratory Rate", "count/min"),
        ("steps", "Steps", "count"),
        ("body_temp_f", "Body Temperature", "degF"),
    ]
    for json_key, health_type, unit in metrics:
        add_quantity_loop(actions, dict_uuid, json_key, health_type, unit)

    # Sleep stages loop
    add_sleep_loop(actions, dict_uuid)

    return {
        "WFWorkflowActions": actions,
        "WFWorkflowClientVersion": "2605.0.5",
        "WFWorkflowHasOutputFallback": False,
        "WFWorkflowHasShortcutInputVariables": True,
        "WFWorkflowIcon": {
            "WFWorkflowIconGlyphNumber": 59819,
            "WFWorkflowIconStartColor": 4274264319,  # teal/emerald tint
        },
        "WFWorkflowImportQuestions": [
            {
                "ActionIndex": get_file_action_index,
                "Category": "Parameter",
                "DefaultValue": {},
                "ParameterKey": "WFFile",
                "Text": (
                    "Optional (for automatic sync when Bevel opens): select your 'RelaySync' folder "
                    "inside On My iPhone. Running Sync from inside RelaySync works with no folder."
                ),
            }
        ],
        "WFWorkflowInputContentItemClasses": [
            "WFStringContentItem",
            "WFGenericFileContentItem",
        ],
        "WFWorkflowMinimumClientVersion": 900,
        "WFWorkflowMinimumClientVersionString": "900",
        "WFWorkflowOutputContentItemClasses": [],
        "WFWorkflowTypes": ["NCWidget", "WatchKit"],
    }


def main():
    os.makedirs(OUT_DIR, exist_ok=True)
    wf = build_shortcut()
    with open(OUT_PATH, "wb") as f:
        plistlib.dump(wf, f, fmt=plistlib.FMT_BINARY)
    # Round-trip sanity check
    with open(OUT_PATH, "rb") as f:
        loaded = plistlib.load(f)
    assert len(loaded["WFWorkflowActions"]) == len(wf["WFWorkflowActions"])
    print(f"Generated {OUT_PATH} ({os.path.getsize(OUT_PATH):,} bytes, {len(loaded['WFWorkflowActions'])} actions)")


if __name__ == "__main__":
    main()
