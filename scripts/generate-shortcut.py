#!/usr/bin/env python3
"""
Generates `Shortcuts/RelaySyncImport.unsigned.shortcut` — a valid Apple Shortcuts
binary plist that reads `relaysync_sync.json` from the user's `RelaySync` folder
(selected once on import via WFWorkflowImportQuestions) and logs every new metric
into Apple Health without duplicates:
  - Heart Rate Variability (ms)
  - Heart Rate (count/min)
  - Resting Heart Rate (count/min)
  - Blood Oxygen (%)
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


def action_output_attachment(output_uuid: str, output_name: str, aggrandizements=None) -> dict:
    val = {
        "OutputName": output_name,
        "OutputUUID": output_uuid,
        "Type": "ActionOutput",
    }
    if aggrandizements:
        val["Aggrandizements"] = aggrandizements
    return {
        "Value": val,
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
    """Appends: Get Dictionary Value(json_key) -> Repeat with Each -> Log Health Sample -> End Repeat."""
    get_val_uuid = new_uuid()
    group_uuid = new_uuid()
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

    # 3. Log Health Sample (Quantity)
    actions.append({
        "WFWorkflowActionIdentifier": "is.workflow.actions.health.quantity.log",
        "WFWorkflowActionParameters": {
            "UUID": log_uuid,
            "WFQuantitySampleType": health_type,
            "WFQuantitySampleQuantity": {
                "Value": {
                    "Magnitude": repeat_item_key_attachment("value"),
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

    # 4. End Repeat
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


def build_shortcut() -> dict:
    actions = []

    # Comment explaining setup + universal compatibility
    actions.append({
        "WFWorkflowActionIdentifier": "is.workflow.actions.comment",
        "WFWorkflowActionParameters": {
            "WFCommentActionText": (
                "RelaySync Import — logs new WHOOP 4.0 / 5.0 metrics from RelaySync into Health "
                "with zero duplicates. Tip: set a Shortcuts Automation for 'When Bevel Is Opened' "
                "(Run Immediately = ON) to run this shortcut automatically. Optional: drag RelaySync's "
                "'Export Latest RelaySync Data' action above Get File if you want live on-demand refresh."
            )
        },
    })

    # Action 1: Get File `relaysync_sync.json` from the RelaySync folder chosen on import
    get_file_uuid = new_uuid()
    actions.append({
        "WFWorkflowActionIdentifier": "is.workflow.actions.documentpicker.open",
        "WFWorkflowActionParameters": {
            "UUID": get_file_uuid,
            "WFFileErrorIfNotFound": False,
            "WFGetFilePath": "relaysync_sync.json",
            "WFShowFilePicker": False,
        },
    })

    # Action 2: Parse JSON into Dictionary
    dict_uuid = new_uuid()
    actions.append({
        "WFWorkflowActionIdentifier": "is.workflow.actions.detect.dictionary",
        "WFWorkflowActionParameters": {
            "UUID": dict_uuid,
            "WFInput": action_output_attachment(get_file_uuid, "File"),
        },
    })

    # Action 3..N: Loop each biometric metric array
    metrics = [
        ("hrv", "Heart Rate Variability", "ms"),
        ("heart_rate", "Heart Rate", "count/min"),
        ("resting_hr", "Resting Heart Rate", "count/min"),
        ("spo2", "Blood Oxygen", "%"),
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
        "WFWorkflowHasShortcutInputVariables": False,
        "WFWorkflowIcon": {
            "WFWorkflowIconGlyphNumber": 59819,
            "WFWorkflowIconStartColor": 4274264319,  # teal/emerald tint
        },
        "WFWorkflowImportQuestions": [
            {
                "ActionIndex": 1,
                "Category": "Parameter",
                "DefaultValue": {},
                "ParameterKey": "WFFile",
                "Text": "Select the 'RelaySync' folder inside On My iPhone (where RelaySync writes relaysync_sync.json).",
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
