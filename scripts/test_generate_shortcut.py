import importlib.util
import pathlib
import plistlib
import unittest


SCRIPT = pathlib.Path(__file__).with_name("generate-shortcut.py")
SPEC = importlib.util.spec_from_file_location("generate_shortcut", SCRIPT)
GENERATOR = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(GENERATOR)


class ShortcutTemplateTests(unittest.TestCase):
    def test_dual_input_shortcut_prefers_direct_input_with_silent_file_fallback(self):
        workflows = {
            "generator": GENERATOR.build_shortcut(),
            "checked-in template": plistlib.loads(pathlib.Path(GENERATOR.OUT_PATH).read_bytes()),
        }
        for name, workflow in workflows.items():
            with self.subTest(template=name):
                self.assertTrue(workflow["WFWorkflowHasShortcutInputVariables"])
                self.assertIn("WFStringContentItem", workflow["WFWorkflowInputContentItemClasses"])
                self.assertNotIn("WFWorkflowNoInputBehavior", workflow)

                actions = workflow["WFWorkflowActions"]
                # Action 1: If Shortcut Input (ExtensionInput) has any value (WFCondition == 100)
                if_start = actions[1]
                self.assertEqual(if_start["WFWorkflowActionIdentifier"], "is.workflow.actions.conditional")
                self.assertEqual(if_start["WFWorkflowActionParameters"]["WFControlFlowMode"], 0)
                self.assertEqual(if_start["WFWorkflowActionParameters"]["WFCondition"], 100)
                self.assertEqual(
                    if_start["WFWorkflowActionParameters"]["WFInput"]["Variable"]["Value"]["Type"],
                    "ExtensionInput",
                )

                # Action 2: Text(Shortcut Input)
                text_action = actions[2]
                self.assertEqual(text_action["WFWorkflowActionIdentifier"], "is.workflow.actions.gettext")
                self.assertEqual(
                    text_action["WFWorkflowActionParameters"]["WFTextActionText"]["Value"]["attachmentsByRange"]["{0, 1}"]["Type"],
                    "ExtensionInput",
                )

                # Action 3: Otherwise
                if_otherwise = actions[3]
                self.assertEqual(if_otherwise["WFWorkflowActionIdentifier"], "is.workflow.actions.conditional")
                self.assertEqual(if_otherwise["WFWorkflowActionParameters"]["WFControlFlowMode"], 1)
                self.assertEqual(
                    if_otherwise["WFWorkflowActionParameters"]["GroupingIdentifier"],
                    if_start["WFWorkflowActionParameters"]["GroupingIdentifier"],
                )

                # Action 4: Get File fallback (WFFileErrorIfNotFound == False, wired to WFWorkflowImportQuestions)
                folder_question, = workflow["WFWorkflowImportQuestions"]
                self.assertEqual(folder_question["ActionIndex"], 4)
                self.assertEqual(folder_question["ParameterKey"], "WFFile")
                file_action = actions[4]
                self.assertEqual(file_action["WFWorkflowActionIdentifier"], "is.workflow.actions.documentpicker.open")
                file_params = file_action["WFWorkflowActionParameters"]
                self.assertEqual(file_params["WFGetFilePath"], "relaysync_sync.json")
                self.assertFalse(file_params["WFShowFilePicker"])
                self.assertFalse(file_params["WFFileErrorIfNotFound"])

                # Action 5: End If producing If Result
                if_end = actions[5]
                self.assertEqual(if_end["WFWorkflowActionIdentifier"], "is.workflow.actions.conditional")
                self.assertEqual(if_end["WFWorkflowActionParameters"]["WFControlFlowMode"], 2)
                if_result_uuid = if_end["WFWorkflowActionParameters"]["UUID"]

                # Actions 6..8: Guard -> If [If Result] does not have any value (101) -> Stop This Shortcut -> End If
                guard_start, guard_exit, guard_end = actions[6], actions[7], actions[8]
                self.assertEqual(guard_start["WFWorkflowActionIdentifier"], "is.workflow.actions.conditional")
                self.assertEqual(guard_start["WFWorkflowActionParameters"]["WFCondition"], 101)
                self.assertEqual(
                    guard_start["WFWorkflowActionParameters"]["WFInput"]["Variable"]["Value"]["OutputUUID"],
                    if_result_uuid,
                )
                self.assertEqual(guard_exit["WFWorkflowActionIdentifier"], "is.workflow.actions.exit")
                self.assertEqual(guard_end["WFWorkflowActionIdentifier"], "is.workflow.actions.conditional")
                self.assertEqual(guard_end["WFWorkflowActionParameters"]["WFControlFlowMode"], 2)

                # Action 9: Get Dictionary from If Result
                dict_action = actions[9]
                self.assertEqual(dict_action["WFWorkflowActionIdentifier"], "is.workflow.actions.detect.dictionary")
                self.assertEqual(
                    dict_action["WFWorkflowActionParameters"]["WFInput"]["Value"]["OutputUUID"],
                    if_result_uuid,
                )

    def test_numeric_health_samples_resolve_values_from_their_own_loop(self):
        workflows = {
            "generator": GENERATOR.build_shortcut(),
            "checked-in template": plistlib.loads(pathlib.Path(GENERATOR.OUT_PATH).read_bytes()),
        }
        for name, workflow in workflows.items():
            with self.subTest(template=name):
                actions = workflow["WFWorkflowActions"]
                quantity_count = 0
                active_group = None
                outputs = {}
                for action in actions:
                    identifier = action["WFWorkflowActionIdentifier"]
                    params = action["WFWorkflowActionParameters"]
                    if identifier == "is.workflow.actions.repeat.each":
                        active_group = params["GroupingIdentifier"] if params["WFControlFlowMode"] == 0 else None
                    quantity = params.get("WFQuantitySampleQuantity")
                    if quantity:
                        quantity_count += 1
                        magnitude = quantity["Value"]["Magnitude"]
                        self.assertEqual(
                            magnitude.get("Type"), "ActionOutput",
                            f"{params['WFQuantitySampleType']} needs a bare action token, as exported by Apple Shortcuts",
                        )
                        lookup, lookup_group = outputs[magnitude["OutputUUID"]]
                        self.assertIsNotNone(active_group)
                        self.assertEqual(lookup_group, active_group)
                        self.assertEqual(lookup["WFDictionaryKey"], "value")
                        self.assertEqual(
                            lookup["WFInput"]["Value"],
                            {"Type": "Variable", "VariableName": "Repeat Item"},
                        )
                    if identifier == "is.workflow.actions.getvalueforkey":
                        outputs[params["UUID"]] = (params, active_group)
                self.assertEqual(quantity_count, 7)

    def test_health_sample_types_units_and_strict_action_order(self):
        expected_quantity_loops = [
            ("hrv", "Heart Rate Variability", "ms"),
            ("heart_rate", "Heart Rate", "count/min"),
            ("resting_hr", "Resting Heart Rate", "count/min"),
            ("spo2", "Oxygen Saturation", "%"),
            ("respiratory_rate", "Respiratory Rate", "count/min"),
            ("steps", "Steps", "count"),
            ("body_temp_f", "Body Temperature", "degF"),
        ]
        workflows = {
            "generator": GENERATOR.build_shortcut(),
            "checked-in template": plistlib.loads(pathlib.Path(GENERATOR.OUT_PATH).read_bytes()),
        }
        for name, workflow in workflows.items():
            with self.subTest(template=name):
                actions = workflow["WFWorkflowActions"]
                # Locate detect.dictionary and walk every 5-action quantity loop right after it
                dict_idx = next(
                    i for i, a in enumerate(actions)
                    if a["WFWorkflowActionIdentifier"] == "is.workflow.actions.detect.dictionary"
                )
                start_idx = dict_idx + 1
                actual = []
                for idx in range(start_idx, start_idx + 5 * len(expected_quantity_loops), 5):
                    key_act, repeat_start, val_act, log_act, repeat_end = actions[idx:idx + 5]
                    self.assertEqual(key_act["WFWorkflowActionIdentifier"], "is.workflow.actions.getvalueforkey")
                    self.assertEqual(repeat_start["WFWorkflowActionIdentifier"], "is.workflow.actions.repeat.each")
                    # Regression for swapped actions [20]/[21]: `value` lookup MUST precede `health.quantity.log`
                    self.assertEqual(val_act["WFWorkflowActionIdentifier"], "is.workflow.actions.getvalueforkey")
                    self.assertEqual(val_act["WFWorkflowActionParameters"]["WFDictionaryKey"], "value")
                    self.assertEqual(log_act["WFWorkflowActionIdentifier"], "is.workflow.actions.health.quantity.log")
                    self.assertEqual(repeat_end["WFWorkflowActionIdentifier"], "is.workflow.actions.repeat.each")

                    val_uuid = val_act["WFWorkflowActionParameters"]["UUID"]
                    log_params = log_act["WFWorkflowActionParameters"]
                    q_val = log_params["WFQuantitySampleQuantity"]["Value"]
                    self.assertEqual(q_val["Magnitude"]["OutputUUID"], val_uuid)
                    actual.append((
                        key_act["WFWorkflowActionParameters"]["WFDictionaryKey"],
                        log_params["WFQuantitySampleType"],
                        q_val["Unit"],
                    ))

                self.assertEqual(actual, expected_quantity_loops)
                # Ensure legacy unrecognized 'Blood Oxygen' string never appears anywhere
                for action in actions:
                    sample_type = action["WFWorkflowActionParameters"].get("WFQuantitySampleType")
                    self.assertNotEqual(sample_type, "Blood Oxygen")

    def test_audit_shortcut_plist_distinguishes_universal_vs_personal_sidestore_binding(self):
        clean_wf = GENERATOR.build_shortcut()
        self.assertEqual(GENERATOR.audit_shortcut_plist(clean_wf, require_universal=True), [])

        comment_text = clean_wf["WFWorkflowActions"][0]["WFWorkflowActionParameters"]["WFCommentActionText"]
        self.assertIn("sharing an iCloud link", comment_text)

        # Simulate swapping Get File inside Otherwise (action 4) with a personal SideStore AppIntent
        personal_wf = GENERATOR.build_shortcut()
        intent_uuid = "214A9DDA-1F41-4DCB-A073-B783C907C095"
        personal_wf["WFWorkflowActions"][4] = {
            "WFWorkflowActionIdentifier": "com.relaysync.app.95Z7W63GW8.ExportRelaySyncDataIntent",
            "WFWorkflowActionParameters": {
                "UUID": intent_uuid,
                "AppIntentDescriptor": {
                    "TeamIdentifier": "95Z7W63GW8",
                    "BundleIdentifier": "com.relaysync.app.95Z7W63GW8",
                    "Name": "RelaySync",
                    "AppIntentIdentifier": "ExportRelaySyncDataIntent",
                },
            },
        }
        personal_wf["WFWorkflowImportQuestions"] = []
        universal_issues = GENERATOR.audit_shortcut_plist(personal_wf, require_universal=True)
        self.assertTrue(any("95Z7W63GW8" in issue for issue in universal_issues), universal_issues)
        self.assertEqual(GENERATOR.audit_shortcut_plist(personal_wf, require_universal=False), [])

        # Simulate mismatched WFWorkflowImportQuestions ActionIndex
        misindexed_wf = GENERATOR.build_shortcut()
        misindexed_wf["WFWorkflowImportQuestions"][0]["ActionIndex"] = 1
        index_issues = GENERATOR.audit_shortcut_plist(misindexed_wf, require_universal=True)
        self.assertTrue(any("ActionIndex" in issue for issue in index_issues), index_issues)

        # Simulate swapped spo2 value/log actions inside the Oxygen Saturation loop
        broken_spo2_wf = GENERATOR.build_shortcut()
        spo2_log_idx = next(
            i for i, a in enumerate(broken_spo2_wf["WFWorkflowActions"])
            if a["WFWorkflowActionParameters"].get("WFQuantitySampleType") == "Oxygen Saturation"
        )
        broken_spo2_wf["WFWorkflowActions"][spo2_log_idx - 1], broken_spo2_wf["WFWorkflowActions"][spo2_log_idx] = (
            broken_spo2_wf["WFWorkflowActions"][spo2_log_idx],
            broken_spo2_wf["WFWorkflowActions"][spo2_log_idx - 1],
        )
        spo2_issues = GENERATOR.audit_shortcut_plist(broken_spo2_wf, require_universal=False)
        self.assertTrue(any("Oxygen Saturation" in issue for issue in spo2_issues), spo2_issues)


if __name__ == "__main__":
    unittest.main()
