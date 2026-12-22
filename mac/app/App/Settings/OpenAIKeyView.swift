import SwiftUI
import DesignKit
import OperatorCore

struct OpenAIKeyView: View {
    static let notice = "OpenAI receives your dictation audio and relevant Dictionary terms. Usage is billed to your OpenAI API account."
    static let keysURL = URL(string: "https://platform.openai.com/api-keys")!

    let model: AppModel
    @Bindable var setup: OpenAISetup
    private var client: OpenAIClient? { model.coordinator.openAIClient }
    let select: () -> Void
    @State private var draft = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(RemoteProvider.openAI.name).font(.kitHeading)
            Text(Self.notice).fixedSize(horizontal: false, vertical: true)
            Link("OpenAI API keys", destination: Self.keysURL)
            SecureField("API key", text: $draft)
                .textFieldStyle(.roundedBorder)
                .onChange(of: draft) { setup.cancelTest() }
            if let problem = setup.problem { Text(problem).foregroundStyle(.secondary) }
            HStack {
                Button("Test connection") { if let client { setup.test(client, draft: draft, mode: model.settings.server.openAIMode) } }
                    .buttonStyle(.kit).disabled(draft.isEmpty)
                Spacer()
                Button("Cancel") { setup.editing = false }.buttonStyle(.kitSecondary).keyboardShortcut(.cancelAction)
                Button("Save") { if let client { Task { await setup.save(draft, client: client, select: select) } } }
                    .buttonStyle(.kitPrimary).keyboardShortcut(.defaultAction).disabled(draft.isEmpty)
            }
        }
        .disabled(setup.busy)
        .interactiveDismissDisabled(setup.busy)
        .padding(24)
        .frame(width: 440)
        .kitFrosted(state: .active)
        .kitAppearance()
        .sheet(isPresented: Binding(get: { setup.testing }, set: { if !$0 { setup.cancelTest() } })) {
            ServerTestView(model: model, done: setup.cancelTest, openAI: setup, retry: { if let client { setup.test(client, draft: draft, mode: model.settings.server.openAIMode) } })
        }
        .onDisappear { draft = ""; setup.cancelTest() }
    }
}
