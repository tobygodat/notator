import SwiftUI

struct InkStylePicker: View {
    let store: NotatorStore
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let columns = typeSize.isAccessibilitySize ? 1 : (typeSize >= .xLarge ? 2 : 3)
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: columns), spacing: 6) {
            ForEach(InkStyle.allCases) { style in
                let settings = style.applying(to: store.toolSettings)
                let selected = settings == store.toolSettings
                Button {
                    store.toolSettings = settings
                    store.syncBrush()
                    store.activePopover = .none
                } label: {
                    VStack(spacing: 3) {
                        if let path = InkStyle.previews[style] {
                            Path(path)
                                .fill(style == .highlighter ? Color(hex: 0xE7B53E) : NotatorTokens.inkPrimary)
                                .opacity(style == .graphite ? 0.58 : 1)
                                .frame(width: 68, height: 21)
                                .accessibilityHidden(true)
                        }
                        Text(style.rawValue)
                            .font(NotatorTokens.Typography.sectionLabel)
                            .foregroundStyle(NotatorTokens.inkPrimary)
                            .minimumScaleFactor(0.88)
                    }
                    .frame(maxWidth: .infinity, minHeight: 52)
                    .background(selected ? NotatorTokens.accentSubtle : NotatorTokens.surfaceControl,
                                in: RoundedRectangle(cornerRadius: 11))
                    .overlay {
                        if selected {
                            RoundedRectangle(cornerRadius: 11).strokeBorder(NotatorTokens.accentPrimary, lineWidth: 2)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(NotatorPressButtonStyle())
                .accessibilityLabel(style.rawValue)
                .accessibilityValue(String(format: "%.1f millimeters", settings.activeStrokeWidthMM))
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }
}

struct PersonalPenSetup: View {
    let store: NotatorStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var session = HandwritingSession()
    @State private var showSuggestion = false

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                VStack(spacing: 12) {
                    HStack {
                        Picker("Compare handwriting", selection: $showSuggestion) {
                            Text("Current").tag(false)
                            Text("Suggested").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .disabled(session.analysis == nil)
                        Button("Clear") {
                            showSuggestion = false
                            session.clear()
                        }
                        .frame(minWidth: 48, minHeight: 44)
                        .disabled(session.count == 0)
                    }
                    writingPad
                        .frame(height: min(220, max(100, geo.size.height * 0.37)))
                        .privacySensitive()
                        .opacity(scenePhase == .active ? 1 : 0)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            if session.unavailable {
                                Text("The pen preview is unavailable. Close setup and try again.")
                            } else if let analysis = session.analysis {
                                reading(analysis)
                            } else {
                                Text(session.count == 0
                                     ? "Write a few words, pressing lightly and firmly. We’ll fit the pen to your speed, steadiness and pressure."
                                     : "Keep writing to get a suggestion.")
                            }
                            if session.full {
                                Text("The sample is full. Clear it to start again.")
                            }
                            Label("Only pen settings are saved. Your sample is discarded when you close this sheet.", systemImage: "lock")
                                .font(NotatorTokens.Typography.metadata)
                                .foregroundStyle(NotatorTokens.inkSecondary)
                            if let profile = store.toolSettings.personalPen,
                               profile.response == store.toolSettings.penResponse {
                                Button("Revert to previous pen") {
                                    store.toolSettings.revertPersonalPen()
                                    finish()
                                }
                                .frame(minHeight: 44)
                            }
                        }
                        .font(NotatorTokens.Typography.menuRow)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 4)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                }
                .padding(.horizontal, 20)
            }
            .background(NotatorTokens.surfacePopover)
            .foregroundStyle(NotatorTokens.inkPrimary)
            .navigationTitle("Personal pen")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        guard let response = session.analysis?.suggestion else { return }
                        store.toolSettings.usePersonalPen(response)
                        finish()
                    }
                    .disabled(!showSuggestion || session.analysis == nil)
                    .accessibilityHint("Save the suggested settings as My pen for future strokes.")
                }
            }
        }
        .tint(NotatorTokens.accentText)
        .onChange(of: session.analysis != nil) { _, ready in showSuggestion = ready }
        .onDisappear { session.clear() }
    }

    private func finish() {
        store.syncBrush()
        store.saveWorkspacePreferences()
        dismiss()
    }

    private var writingPad: some View {
        let preview = showSuggestion ? session.suggested : session.original
        let source = session.sourceSize
        return ZStack {
            Canvas { context, size in
                var rules = Path()
                for y in stride(from: CGFloat(36), to: size.height, by: 36) {
                    rules.move(to: CGPoint(x: 0, y: y))
                    rules.addLine(to: CGPoint(x: size.width, y: y))
                }
                context.stroke(rules, with: .color(NotatorTokens.borderHairline), lineWidth: 0.5)
                if let path = preview, source.width > 0, source.height > 0 {
                    context.scaleBy(x: size.width / source.width, y: size.height / source.height)
                    context.fill(Path(path), with: .color(NotatorTokens.inkPrimary))
                }
            }
            .accessibilityHidden(true)
            HandwritingPad(session: session, settings: store.toolSettings)
        }
        .background(NotatorTokens.surfaceSidebar)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(NotatorTokens.borderHairline)
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private func reading(_ analysis: HandwritingAnalysis) -> some View {
        let current = store.toolSettings.penResponse
        let response = analysis.suggestion
        Text("Apply saves the suggested settings as My pen. Existing ink stays the same.")
        comparison("Nib", current.tip.displayName, response.tip.displayName)
        comparison("Stabilization", current.cleanInk ? percent(current.stabilization) : "Off", percent(response.stabilization))
        comparison("Tip sharpness", percent(current.sharpness), percent(response.sharpness))
        comparison("Pressure dynamics", percent(current.pressure), percent(response.pressure))
        if analysis.pressureRange == nil {
            Text("Pressure unchanged. Try light and firm Apple Pencil strokes.")
                .font(NotatorTokens.Typography.metadata)
                .foregroundStyle(NotatorTokens.inkSecondary)
        }
        DisclosureGroup("Sample measurements") {
            LabeledContent("Writing speed", value: String(format: "%.0f pt/s", analysis.speed))
            LabeledContent("Line jitter", value: String(format: "%.2f pt", analysis.jitter))
        }
    }

    private func percent(_ value: Float) -> String {
        value.formatted(.percent.precision(.fractionLength(0)))
    }

    private func comparison(_ label: String, _ current: String, _ suggested: String) -> some View {
        LabeledContent {
            HStack(spacing: 8) {
                Text(current)
                    .foregroundStyle(showSuggestion && current != suggested ? NotatorTokens.inkSecondary : NotatorTokens.inkPrimary)
                if current != suggested {
                    Image(systemName: "arrow.forward").font(.caption)
                    Text(suggested)
                        .foregroundStyle(showSuggestion ? NotatorTokens.accentText : NotatorTokens.inkSecondary)
                }
            }
            .monospacedDigit()
        } label: {
            Text(label)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(current == suggested ? "\(current), unchanged" : "Current \(current), suggested \(suggested)")
    }
}
