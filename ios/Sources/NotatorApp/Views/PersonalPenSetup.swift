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
                                     ? "Write a few words at your usual pace. Try a light stroke and a firm one."
                                     : "Keep writing to get a suggestion.")
                            }
                            if session.full {
                                Text("The sample is full. Clear it to start again.")
                            }
                            Label("Samples stay on this iPad and are discarded when you close setup.", systemImage: "lock")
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
                    .disabled(session.analysis == nil)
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
        .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(NotatorTokens.borderHairline) }
    }

    @ViewBuilder
    private func reading(_ analysis: HandwritingAnalysis) -> some View {
        let response = analysis.suggestion
        LabeledContent("Suggested nib", value: response.tip.displayName)
        LabeledContent("Stabilization", value: response.stabilization.formatted(.percent.precision(.fractionLength(0))))
        LabeledContent("Tip sharpness", value: response.sharpness.formatted(.percent.precision(.fractionLength(0))))
        LabeledContent("Pressure dynamics", value: response.pressure.formatted(.percent.precision(.fractionLength(0))))
        if analysis.pressureRange == nil {
            Text("Pressure unchanged. Use Apple Pencil with varied pressure to tune it.")
                .font(NotatorTokens.Typography.metadata)
                .foregroundStyle(NotatorTokens.inkSecondary)
        }
        Divider()
        LabeledContent("Writing speed", value: String(format: "%.0f pt/s", analysis.speed))
        LabeledContent("Line jitter", value: String(format: "%.2f pt", analysis.jitter))
    }
}
