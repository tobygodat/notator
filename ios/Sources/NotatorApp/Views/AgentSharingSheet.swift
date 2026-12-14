import SwiftUI

struct AgentSharingSheet: View {
    let store: NotatorStore
    @Environment(\.dismiss) private var dismiss
    @State private var link = ""
    @State private var drawing = false

    var body: some View {
        let pairing = AgentPairing(link, drawing: drawing)
        NavigationStack {
            Form {
                Section {
                    SecureField("Paste pairing link", text: $link)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .frame(minHeight: 44)
                    if let pairing {
                        Label(pairing.host, systemImage: "link")
                    } else if !link.isEmpty {
                        Text("Use the full link from your agent.").foregroundStyle(NotatorTokens.semanticDestructive)
                    }
                } footer: {
                    Text("Ask your agent to connect to Notator. It can see each page you open in this notebook, including PDFs, after you pause writing.")
                }
                Section {
                    Toggle("Allow saved drawings", isOn: $drawing)
                } footer: {
                    Text("Each drawing becomes editable ink. Undo removes one drawing. Leaving the notebook stops sharing. Switching apps pauses sharing for up to five minutes, then returning resumes it automatically.")
                }
                Button {
                    guard let pairing, store.agentShare == nil else { return }
                    let share = AgentShare(store: store, pairing: pairing, drawing: drawing)
                    store.agentShare = share
                    share.start()
                    dismiss()
                } label: {
                    Label("Start Sharing", systemImage: "person.crop.circle.badge.checkmark")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .disabled(pairing == nil || store.isBenchmarkRunning)
            }
            .scrollContentBackground(.hidden)
            .background(NotatorTokens.surfaceDesk)
            .navigationTitle("Share with Agent")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
        .tint(NotatorTokens.accentText)
        .presentationDetents([.medium, .large])
    }
}
