import SwiftUI

struct CalorieProfileRow: View {
    @EnvironmentObject private var coordinator: SyncCoordinator
    @State private var showProfile = false

    private var status: String {
        guard let setup = coordinator.health.energySetup else { return "Off" }
        if setup.estimatesActive { return setup.estimatesResting ? "Resting & active" : "Active only" }
        return setup.estimatesResting ? "Resting only" : "Off"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                showProfile = true
            } label: {
                HStack {
                    Label("Calorie profile", systemImage: "flame")
                        .font(DesignTokens.bodyFont)
                        .foregroundStyle(DesignTokens.inkPrimary)
                    Spacer()
                    Text(status)
                    Image(systemName: "chevron.right")
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Text("Choose which calorie estimates to share with Apple Health.")
            if let notice = coordinator.health.energyNotice {
                Text(notice)
                    .font(.footnote)
                    .foregroundStyle(DesignTokens.signalWarn)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(DesignTokens.captionFont)
        .foregroundStyle(DesignTokens.inkSecondary)
        .sheet(isPresented: $showProfile) { EnergySetupView() }
    }
}

struct CalorieProfileNotices: View {
    let form: String?
    let sync: String?

    var body: some View {
        if form != nil || sync != nil {
            VStack(alignment: .leading, spacing: 10) {
                if let form { Text(form) }
                if let sync, sync != form { Text(sync) }
            }
            .font(.footnote)
            .foregroundStyle(DesignTokens.signalWarn)
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct EnergySetupView: View {
    private typealias RestingChoice = EnergySetup.RestingChoice

    #if DEBUG && targetEnvironment(simulator)
    static let previewInvalidProfile = ProcessInfo.processInfo.arguments.contains("-PREVIEW_MOCK")
        && ProcessInfo.processInfo.arguments.contains("-PREVIEW_CALORIE_ERROR")
    #endif

    @EnvironmentObject private var coordinator: SyncCoordinator
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var original = EnergySetup()
    @State private var draft = EnergySetup()
    @State private var imported = EnergySetup()
    @State private var loading = true
    @State private var saving = false
    @State private var resting = RestingChoice.off
    @State private var active = false
    @State private var showingSteps = false
    @State private var preview: EnergyExport.StepPreview?
    @State private var previewError: String?
    @State private var refresh = 0
    @State private var notice: String?
    @State private var savedNotice: String?

    private var editing: Bool { coordinator.health.energySetup != nil }
    private var supportsSteps: Bool { StrapProtocolAdapter.supportsSteps(for: coordinator.activeFamily) }

    var body: some View {
        NavigationStack {
            ScrollView {
                if loading {
                    ProgressView("Checking Apple Health...")
                        .padding(.top, 40)
                } else {
                    VStack(alignment: .leading, spacing: DesignTokens.sectionGap) {
                        if !editing {
                            Text("Check your details to estimate calories. Sharing is optional.")
                        }
                        fields
                        if editing && imported != EnergySetup() {
                            Button("Use Apple Health values") {
                                draft.useAvailableValues(from: imported)
                                original.useAvailableValues(from: imported)
                            }
                            .foregroundStyle(DesignTokens.signalTeal)
                        }
                        sharingPanel
                        if supportsSteps { stepPanel }
                        if resting != .off || active {
                            Text("With permission, weight and height changes sync to Health. Age and sex edits stay here.")
                        } else {
                            Text("Saving this profile won't send calories, weight or height to Health.")
                        }
                        CalorieProfileNotices(form: notice, sync: coordinator.health.lastError)
                        Button {
                            guard !saving else { return }
                            saving = true
                            Task { await save() }
                        } label: {
                            Text(saving ? "Saving..." : (editing ? "Save changes" : "Save profile"))
                                .font(.subheadline.weight(.medium))
                                .frame(maxWidth: .infinity, minHeight: 26)
                        }
                        .buttonStyle(IvoryActionButtonStyle(isDisabled: saving))
                    }
                    .disabled(saving)
                    .font(.footnote)
                    .foregroundStyle(DesignTokens.inkSecondary)
                    .padding(DesignTokens.pagePadding)
                }
            }
            #if DEBUG && targetEnvironment(simulator)
            .defaultScrollAnchor(Self.previewInvalidProfile ? .bottom : nil)
            #endif
            .scrollDismissesKeyboard(.interactively)
            .background(AmbientGlassCanvas())
            .navigationTitle("Calorie profile")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(DesignTokens.canvas, for: .navigationBar)
            .toolbarBackground(.automatic, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(editing ? "Cancel" : "Not now") { dismiss() }
                        .disabled(saving)
                }
            }
            .alert("Calorie profile", isPresented: Binding(
                get: { savedNotice != nil }, set: { if !$0 { savedNotice = nil } }
            )) {
                Button("Done") { dismiss() }
            } message: {
                Text(savedNotice ?? "")
            }
        }
        .interactiveDismissDisabled(saving)
        .preferredColorScheme(.dark)
        .tint(DesignTokens.signalTeal)
        .task { await load() }
    }

    private var stepPanel: some View {
        DisclosureGroup(isExpanded: $showingSteps) {
            if showingSteps {
                stepResult
                    .task(id: draft) { await loadPreview() }
                    .id(refresh)
            }
        } label: {
            Text("Today's steps").font(.subheadline.weight(.medium)).foregroundStyle(DesignTokens.inkPrimary)
        }
        .padding(DesignTokens.panelPadding)
        .instrumentPanel()
    }

    private var stepResult: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Steps only. This isn't your Apple Health total.")
            if draft.profile == nil {
                Text("Complete your profile above to see an estimate.")
            } else if let previewError {
                Text(previewError).foregroundStyle(DesignTokens.signalWarn)
            } else if let preview {
                if preview.steps > 0 {
                    LabeledContent("Strap steps", value: preview.steps.formatted())
                    LabeledContent("Calories from steps") {
                        Text("\(preview.activeKcal, format: .number.precision(.fractionLength(1))) kcal")
                            .foregroundStyle(DesignTokens.inkPrimary)
                    }
                } else if preview.hasReadings {
                    Text("No eligible steps yet. Only completed minutes outside strap-detected sleep count.")
                } else {
                    Text("No step readings yet. Sync your strap, then refresh.")
                }
            } else {
                ProgressView("Checking today's steps...")
            }
            Button("Refresh") { refresh += 1 }
                .frame(minHeight: 44)
                .foregroundStyle(DesignTokens.signalTeal)
        }
        .monospacedDigit()
    }

    private func restingLabel(_ choice: RestingChoice) -> Text {
        switch choice {
        case .off: Text("Off")
        case .strap: Text("Strap only")
        case .strapAndSleep: Text("Strap + sleep")
        case .allDay: Text("All day")
        }
    }

    private var sharingPanel: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("Share with Apple Health")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(DesignTokens.inkPrimary)
                .accessibilityAddTraits(.isHeader)
            profileRow("Resting calories", controlSpeaksLabel: true) {
                Picker(selection: $resting) {
                    ForEach(RestingChoice.allCases, id: \.self) { choice in
                        restingLabel(choice).tag(choice)
                    }
                } label: {
                    EmptyView()
                }
                .pickerStyle(.menu)
                .frame(minHeight: 44)
                .accessibilityLabel("Resting calories")
                .accessibilityValue(restingLabel(resting))
            }
            .font(.subheadline)
            .foregroundStyle(DesignTokens.inkPrimary)
            switch resting {
            case .off:
                Text("Calories you burn at rest won't be shared.")
            case .strap:
                Text("Uses only the time your strap records your heart rate.")
            case .strapAndSleep:
                Text("Uses your strap and fills gaps with sleep recorded in Apple Health.")
            case .allDay:
                Text("Uses your profile all day, even when you're not wearing your strap.")
                if let profile = draft.profile {
                    Text("Estimated rate: \(profile.restingKcalPerMinute * 1_440, format: .number.precision(.fractionLength(0))) kcal per 24 hours.")
                        .monospacedDigit()
                        .foregroundStyle(DesignTokens.inkPrimary)
                } else {
                    Text("Complete your profile to see the estimated rate.")
                }
            }
            Divider()
            Toggle("Active calories", isOn: $active)
                .font(.subheadline)
                .foregroundStyle(DesignTokens.inkPrimary)
                .tint(DesignTokens.signalLive)
                .frame(minHeight: 44)
            Text(supportsSteps
                 ? "Estimates calories from movement and heart rate while you're awake."
                 : "Uses heart rate while you're awake because 4.0 straps don't report steps.")
            Divider()
            DisclosureGroup {
                estimateDetails
            } label: {
                Text("How estimates work")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(DesignTokens.inkPrimary)
                    .frame(minHeight: 44)
            }
        }
        .padding(DesignTokens.panelPadding)
        .instrumentPanel()
    }

    private var estimateDetails: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("Resting calories are what your body burns at rest. Apple Health calls them Resting Energy.")
            if resting == .strapAndSleep {
                Text("Only Strap + sleep uses sleep you share from Apple Health. Time in bed alone doesn't count.")
                if original.sleepStart == nil {
                    Text("Only sleep from the next full minute after you save counts.")
                }
                Text("Sync at least 20 minutes after waking, or two hours later if the strap has no new readings.")
                if active {
                    Text("When you sync, sleep recorded in Health can reduce Active Energy\(supportsSteps ? " compared with the steps preview" : "").")
                }
            } else {
                Text("This choice doesn't read Sleep from Apple Health.")
                if resting == .allDay {
                    Text("Each completed minute counts. The 24-hour rate isn't today's total or a prediction of your Watch total.")
                    if original.allDayStart == nil {
                        Text("All day starts with the next full minute after you save.")
                    }
                }
                if original.sleepStart != nil {
                    Text("Stopping Sleep reads doesn't change your Sleep permission in Health.")
                }
            }
            if active {
                Text("Active calories need strap readings and skip sleep detected by your strap.")
                if supportsSteps {
                    Text("Steps and wrist movement help measure activity. The steps preview isn't sent to Health.")
                }
                Text("Without enough movement data, RelaySync adds a small estimate from your profile.")
                if !original.estimatesActive {
                    Text("Active Energy starts with the next full minute after you save.")
                } else if original.pulseStart == nil {
                    Text("Save to include heart rate estimates from the next full minute.")
                } else if supportsSteps && original.walkingStart == nil {
                    Text("Save to include steps and wrist movement from the next full minute.")
                }
                if original.healthPulseStart == nil {
                    Text("When you save, Health may ask to share Resting Heart Rate. You can decline.")
                }
                Text("For Active Energy only, RelaySync uses Resting Heart Rate from Health during your main sleep, or your strap's resting pulse. Without either, it skips the heart rate bonus.")
            }
            if resting != .off {
                Text("Allow RelaySync to write Resting Energy to save estimates.")
            }
            if active {
                Text("Allow RelaySync to write Active Energy to Health.")
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: 9) {
            profileRow("Weight") {
                number("Weight", unit: "lb", value: $draft.pounds)
            }
            Divider()
            profileRow("Height") {
                number("Height in feet", unit: "ft", value: $draft.feet, whole: true)
                number("Height in inches", unit: "in", value: $draft.inches)
            }
            Divider()
            profileRow("Age") {
                number("Age", unit: "yr", value: $draft.age, whole: true)
            }
            Divider()
            profileRow("Sex") {
                Picker("Sex", selection: $draft.sex) {
                    Text("Choose").tag("")
                    Text("Female").tag("female")
                    Text("Male").tag("male")
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }
        }
        .font(dynamicTypeSize.isAccessibilitySize ? .subheadline : DesignTokens.bodyFont)
        .foregroundStyle(DesignTokens.inkPrimary)
        .padding(DesignTokens.panelPadding)
        .instrumentPanel()
    }

    private func profileRow<Controls: View>(_ label: LocalizedStringKey, controlSpeaksLabel: Bool = false,
                                             @ViewBuilder controls: () -> Controls) -> some View {
        let stacked = dynamicTypeSize.isAccessibilitySize
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout())
        return layout {
            Text(label).accessibilityHidden(controlSpeaksLabel)
            if !stacked { Spacer() }
            controls()
        }
    }

    private func number(_ label: String, unit: String, value: Binding<String>, whole: Bool = false) -> some View {
        let stacked = dynamicTypeSize.isAccessibilitySize
        return HStack(spacing: 6) {
            TextField("", text: value, prompt: Text("--"))
                .accessibilityLabel(label)
                .keyboardType(whole ? .numberPad : .decimalPad)
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
                .padding(.horizontal, 9)
                .padding(.vertical, stacked ? 6 : 0)
                .frame(width: stacked ? nil : (whole ? 58 : 76))
                .frame(minHeight: 44)
                .background(DesignTokens.surfaceWell, in: RoundedRectangle(cornerRadius: 10))
            Text(unit)
                .font(stacked ? .footnote : DesignTokens.captionFont)
                .foregroundStyle(DesignTokens.inkSecondary)
                .fixedSize()
        }
    }

    private func load() async {
        guard loading else { return }
        let health = coordinator.health
        #if DEBUG && targetEnvironment(simulator)
        if Self.previewInvalidProfile {
            original = health.energySetup ?? EnergySetup()
            draft = original
            draft.age = ""
            resting = original.restingChoice
            active = original.estimatesActive
            notice = EnergySetup.InvalidProfile().localizedDescription
            loading = false
            return
        }
        #endif
        await health.requestAuthorization(forCalorieProfile: true)
        guard !Task.isCancelled else { return }
        let prefill = await health.energyPrefill()
        imported = prefill.values
        original = health.energySetup ?? imported
        draft = original
        resting = original.restingChoice
        active = original.estimatesActive
        notice = prefill.notice
        loading = false
    }

    private func loadPreview() async {
        preview = nil
        previewError = nil
        guard let profile = draft.profile else { return }
        do {
            try await Task.sleep(for: .milliseconds(300))
            let result = try await coordinator.stepPreview(profile: profile)
            try Task.checkCancellation()
            preview = result
        } catch {
            if !Task.isCancelled { previewError = "Could not check steps: \(error.localizedDescription)" }
        }
    }

    private func save() async {
        defer { saving = false }
        var updated = draft
        updated.choose(resting: resting, active: active, at: Int(Date().timeIntervalSince1970.rounded(.up)))
        do {
            savedNotice = try await coordinator.health.saveEnergySetup(updated, from: original)
            if savedNotice == nil { dismiss() }
        } catch {
            notice = error.localizedDescription
        }
    }
}
