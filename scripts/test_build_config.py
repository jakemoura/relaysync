import pathlib
import re
import unittest


ROOT = pathlib.Path(__file__).resolve().parent.parent


class ProductionBuildConfigTests(unittest.TestCase):
    def test_about_shows_version_and_legal_links_without_signing_identity(self):
        settings = (ROOT / "WhoopBevelSync/SettingsView.swift").read_text()
        for surface in (settings, (ROOT / "preview/relaysync-preview.html").read_text()):
            self.assertNotRegex(surface, r"Bundle ID|bundleIdLabel|bundleIdentifier")
        for label in ('infoRow("Version", appVersionLabel', 'NavigationLink("Privacy Policy")',
                      'NavigationLink("Licenses and Notices")'):
            self.assertIn(label, settings)

    def test_project_yml_uses_production_relaysync_name_and_version(self):
        text = (ROOT / "project.yml").read_text(encoding="utf-8")
        self.assertIn('MARKETING_VERSION: "1.5.13"', text)
        self.assertIn('CURRENT_PROJECT_VERSION: "84"', text)
        self.assertIn("RELAYSYNC_NAME: RelaySync\n", text)
        self.assertRegex(text, r"Debug:\s+RELAYSYNC_NAME: RelaySync-Dev\n")

        app_section = text.split("  RelaySync:\n", 1)[1].split("  RelaySyncWidget:\n", 1)[0]
        self.assertIn('CFBundleName: "$(RELAYSYNC_NAME)"', app_section)
        self.assertIn('CFBundleDisplayName: "$(RELAYSYNC_NAME)"', app_section)
        self.assertIn("PRODUCT_NAME: $(RELAYSYNC_NAME)\n", app_section)
        self.assertIn("PRODUCT_MODULE_NAME: RelaySync\n", app_section)
        self.assertIn("PRODUCT_BUNDLE_IDENTIFIER: $(BUNDLE_ID_PREFIX).app", app_section)
        self.assertIn("CFBundleURLTypes:", app_section)
        self.assertIn("- relaysync\n", app_section)
        self.assertNotIn("relaysync-dev", app_section)

        widget_section = text.split("  RelaySyncWidget:\n", 1)[1].split("  RelaySyncTests:\n", 1)[0]
        self.assertIn('CFBundleName: "$(RELAYSYNC_NAME)"', widget_section)
        self.assertIn('CFBundleDisplayName: "$(RELAYSYNC_NAME)"', widget_section)

        tests_section = text.split("  RelaySyncTests:\n", 1)[1]
        self.assertIn(
            'TEST_HOST: "$(BUILT_PRODUCTS_DIR)/$(RELAYSYNC_NAME).app/$(BUNDLE_EXECUTABLE_FOLDER_PATH)/$(RELAYSYNC_NAME)"',
            tests_section,
        )

    def test_zero_dev_branding_leakage_and_no_testflight_md_on_public_main(self):
        self.assertFalse((ROOT / "TESTFLIGHT.md").exists(), "TESTFLIGHT.md must not exist on public main")
        readme_text = (ROOT / "README.md").read_text(encoding="utf-8")
        self.assertNotIn("TESTFLIGHT.md", readme_text)

        paths_to_check = [
            ROOT / "project.yml",
            ROOT / ".github/workflows/ios-build.yml",
            ROOT / "README.md",
            ROOT / "SHORTCUTS_GUIDE.md",
            ROOT / "scripts/generate-shortcut.py",
            *sorted((ROOT / "WhoopBevelSync").glob("*.swift")),
            *sorted((ROOT / "RelaySyncWidget").glob("*.swift")),
            *sorted((ROOT / "scripts").glob("*.sh")),
        ]
        for path in paths_to_check:
            text = path.read_text(encoding="utf-8")
            if path.name == "project.yml":
                text = re.sub(r"Debug:\s+RELAYSYNC_NAME: RelaySync-Dev\n", "", text)
            if path.name == "preview-sim.sh":
                continue
            if path.name == "RelaySyncAppIntents.swift":
                text = re.sub(r"#if DEBUG\b.*?#else", "", text, flags=re.S)
            self.assertNotIn("RelaySync-Dev", text, f"Unexpected -Dev branding found in {path.relative_to(ROOT)}")

        shortcut_bytes = (ROOT / "Shortcuts/RelaySyncImport.unsigned.shortcut").read_bytes()
        self.assertNotIn(b"RelaySync-Dev", shortcut_bytes)

    def test_app_intents_and_views_expose_production_relaysync_without_itms_90626_words(self):
        intents = (ROOT / "WhoopBevelSync/RelaySyncAppIntents.swift").read_text(encoding="utf-8")
        self.assertIn('title: LocalizedStringResource = "Export Latest RelaySync Data"', intents)
        self.assertIn('shortTitle: "Export RelaySync Data"', intents)

        string_literals = re.findall(r'"([^"\\]*(?:\\.[^"\\]*)*)"', intents)
        for lit in string_literals:
            lowered = lit.lower()
            for banned in ("apple", "siri", "shortcuts"):
                self.assertNotIn(banned, lowered, f"ITMS-90626 banned word '{banned}' in literal: {lit}")

        content_view = (ROOT / "WhoopBevelSync/ContentView.swift").read_text(encoding="utf-8")
        self.assertIn('.navigationTitle("RelaySync")', content_view)

        settings_view = (ROOT / "WhoopBevelSync/SettingsView.swift").read_text(encoding="utf-8")
        self.assertIn('infoRow("App", Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName")', settings_view)

        tutorial = (ROOT / "WhoopBevelSync/ShortcutsTutorialView.swift").read_text(encoding="utf-8")
        self.assertIn("On My iPhone → RelaySync", tutorial)
        self.assertIn("Export Latest RelaySync Data", tutorial)

    def test_build_scripts_and_ci_workflow_build_production_relaysync_ipa(self):
        ipa_script = (ROOT / "scripts/build-unsigned-ipa.sh").read_text(encoding="utf-8")
        self.assertIn('APP="build/dd/Build/Products/Release-iphoneos/RelaySync.app"', ipa_script)
        self.assertIn("RelaySync-unsigned.ipa", ipa_script)
        self.assertIn("RelaySync-v${VER}-unsigned.ipa", ipa_script)
        self.assertIn("python3 scripts/test_build_config.py", ipa_script)
        self.assertIn("--test", ipa_script)
        self.assertIn("--publish", ipa_script)
        self.assertIn('PUBLIC_REPO="${PUBLIC_REPO:-jakemoura/relaysync}"', ipa_script)

        qa_script = (ROOT / "scripts/qa-and-release.sh").read_text(encoding="utf-8")
        self.assertIn('IPA_OUT="build/RelaySync-${TAG}-unsigned.ipa"', qa_script)
        self.assertIn('PUBLIC_REPO="${PUBLIC_REPO:-jakemoura/relaysync}"', qa_script)
        self.assertIn('--repo "$PUBLIC_REPO"', qa_script)
        self.assertIn("grep -v 'Duo'", qa_script)

        sim_script = (ROOT / "scripts/preview-sim.sh").read_text(encoding="utf-8")
        self.assertIn('APP_NAME="RelaySync-Dev.app"', sim_script)

        workflow_text = (ROOT / ".github/workflows/ios-build.yml").read_text(encoding="utf-8")
        self.assertNotIn('branches: ["dev"]', workflow_text)
        self.assertNotIn('branches: ["release/**"]', workflow_text)
        self.assertIn("python3 scripts/test_build_config.py -v", workflow_text)
        self.assertIn("RelaySync-v${{ steps.ver.outputs.version }}-unsigned.ipa", workflow_text)
        self.assertIn("RelaySync-v${{ steps.ver.outputs.version }}-b${{ steps.ver.outputs.build }}-unsigned-ipa", workflow_text)
        self.assertIn("grep -v 'Duo'", workflow_text)
        for publisher in (ipa_script, qa_script, workflow_text):
            self.assertIn("build/RelaySyncImport.shortcut", publisher)
            self.assertNotIn("RelaySyncImport.unsigned.shortcut", publisher)

    def test_shortcut_exporter_uses_one_minute_heart_rate_buckets_with_24h_cap(self):
        exporter = (ROOT / "WhoopBevelSync/ShortcutHealthExporter.swift").read_text(encoding="utf-8")
        self.assertIn("static let hrBucketSeconds = 60", exporter)
        self.assertIn("static let hrMaxLookbackSeconds = 86_400", exporter)
        self.assertIn("static func hrWatermarkKey(deviceId: String)", exporter)
        self.assertIn("bucketSeconds: hrBucketSeconds", exporter)
        self.assertNotIn("bucketSeconds: windowSeconds", exporter)

    def test_whoop5_spo2_scoring_and_single_sleep_window_export_wiring(self):
        spo2_file = ROOT / "WhoopBevelSync/Spo2Scoring.swift"
        self.assertTrue(spo2_file.exists(), "WhoopBevelSync/Spo2Scoring.swift must exist")
        spo2_text = spo2_file.read_text(encoding="utf-8")
        self.assertIn("static let validRange = 70...100", spo2_text)
        self.assertIn("static let windowMaxGapSec = 2", spo2_text)
        self.assertIn("static let windowMinValidSec = 5", spo2_text)
        self.assertIn("static func enrichDailyMetric(", spo2_text)
        self.assertIn("static func isSleepEnded(", spo2_text)
        self.assertIn("static func sleepCycleSampleTimestamp(", spo2_text)
        self.assertIn("static func resolveDashboardDaily(", spo2_text)

        coord_text = (ROOT / "WhoopBevelSync/SyncCoordinator.swift").read_text(encoding="utf-8")
        self.assertIn("v18AuxSamples(", coord_text)
        self.assertIn("Spo2Scoring.enrichDailyMetric(", coord_text)
        self.assertIn("newestHeartRateTs:", coord_text)
        self.assertIn("Spo2Scoring.resolveDashboardDaily(", coord_text)
        self.assertIn("includeSpo2", coord_text)

        exporter_text = (ROOT / "WhoopBevelSync/ShortcutHealthExporter.swift").read_text(encoding="utf-8")
        self.assertIn("includeSpo2: Bool = true", exporter_text)
        self.assertIn("Spo2Scoring.isSleepEnded(", exporter_text)
        self.assertIn("Spo2Scoring.sleepCycleSampleTimestamp(", exporter_text)
        self.assertIn("mergeSingleDailyMetricSamples(", exporter_text)

        writer_text = (ROOT / "WhoopBevelSync/HealthKitWriter.swift").read_text(encoding="utf-8")
        self.assertIn("includeSpo2: Bool = true", writer_text)
        self.assertIn("Spo2Scoring.isSleepEnded(", writer_text)
        self.assertIn("Spo2Scoring.sleepCycleSampleTimestamp(", writer_text)

        intents_text = (ROOT / "WhoopBevelSync/RelaySyncAppIntents.swift").read_text(encoding="utf-8")
        self.assertIn("wbs.includeSpo2", intents_text)

    def test_clean_apple_health_sync_ui_and_updated_shortcuts_guide(self):
        exporter_text = (ROOT / "WhoopBevelSync/ShortcutHealthExporter.swift").read_text(encoding="utf-8")
        self.assertNotIn("icloud.com/shortcuts/", exporter_text)

        guide_text = (ROOT / "SHORTCUTS_GUIDE.md").read_text(encoding="utf-8")
        self.assertNotIn("icloud.com/shortcuts/", guide_text)
        self.assertNotIn("Unknown Variable", guide_text)
        self.assertNotIn("temporary diagnostic build", guide_text)
        self.assertIn("Save to Files", guide_text)
        self.assertIn("Run Sync", guide_text)

        settings_text = (ROOT / "WhoopBevelSync/SettingsView.swift").read_text(encoding="utf-8")
        self.assertIn('"Apple Health Sync"', settings_text)
        self.assertIn("$coordinator.includeSpo2", settings_text)
        self.assertIn("isRunningShortcut", settings_text)
        sync_section = settings_text.split("private var syncPreferencesSection", 1)[1].split(
            "private var notificationsSection", 1
        )[0]
        self.assertIn("showShortcutsTutorial = true", sync_section)
        self.assertIn("minHeight: 44", sync_section)
        bevel_section = settings_text.split("private var bevelSetupSection", 1)[1].split(
            "private func bevelSettingRow", 1
        )[0]
        self.assertIn("DisclosureGroup", bevel_section)

        tutorial_text = (ROOT / "WhoopBevelSync/ShortcutsTutorialView.swift").read_text(encoding="utf-8")
        self.assertIn("Step 1", tutorial_text)
        self.assertIn("Step 2", tutorial_text)
        self.assertIn("Step 3", tutorial_text)
        self.assertNotIn("icloud.com/shortcuts/", tutorial_text)
        self.assertIn("Save to Files", tutorial_text)
        self.assertIn("DisclosureGroup", tutorial_text)
        self.assertIn(".toolbarBackground(.automatic, for: .navigationBar)", tutorial_text)
        self.assertIn("isRunningShortcut", tutorial_text)
        self.assertIn("minHeight: 44", tutorial_text)

        content_text = (ROOT / "WhoopBevelSync/ContentView.swift").read_text(encoding="utf-8")
        self.assertIn("isRunningShortcut", content_text)
        self.assertIn("minHeight: 44", content_text)

    def test_direct_x_callback_handoff_and_initial_file_seeding(self):
        exporter_text = (ROOT / "WhoopBevelSync/ShortcutHealthExporter.swift").read_text(encoding="utf-8")
        self.assertIn("shortcuts://x-callback-url/run-shortcut", exporter_text)
        self.assertIn("compactJsonString", exporter_text)
        self.assertIn("static func seedInitialFileIfNeeded(", exporter_text)
        self.assertIn("static func clearPendingFile(", exporter_text)
        self.assertIn("static func isShortcutCompletionCallback(", exporter_text)

        coord_text = (ROOT / "WhoopBevelSync/SyncCoordinator.swift").read_text(encoding="utf-8")
        self.assertIn("seedInitialFileIfNeeded(", coord_text)
        self.assertIn("func handleIncomingURL(", coord_text)
        self.assertIn("clearPendingFile(", coord_text)
        self.assertIn("await exportForShortcuts(trigger: .liveSync)", coord_text)
        self.assertIn("await exportForShortcuts(trigger: .fullSync)", coord_text)
        self.assertIn("await health.writeLiveEnergy(", coord_text)
        self.assertIn("await health.writeFullBackfill(", coord_text)

        app_text = (ROOT / "WhoopBevelSync/WhoopBevelSyncApp.swift").read_text(encoding="utf-8")
        self.assertIn(".onOpenURL", app_text)
        self.assertIn("handleIncomingURL", app_text)

        for view_name in ("ContentView.swift", "SettingsView.swift", "ShortcutsTutorialView.swift"):
            view_text = (ROOT / "WhoopBevelSync" / view_name).read_text(encoding="utf-8")
            self.assertIn("runShortcutURL(jsonPayload: result.compactJsonString)", view_text)


if __name__ == "__main__":
    unittest.main()
