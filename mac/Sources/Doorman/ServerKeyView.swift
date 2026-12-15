import AppKit
import DoormanCore
import SwiftUI

/// Creates and removes access keys for agents that run on a server and can't open a sign-in page.
struct ServerKeyView: View {
    @Bindable var model: AppModel

    var body: some View {
        if let new = model.newKey {
            created(new.key, secret: new.secret)
        } else {
            create
        }
    }

    private var keyAgents: [AgentSummary] { model.agents.filter { $0.kind == .key } }

    private var trimmedName: String { model.keyName.trimmingCharacters(in: .whitespaces) }

    private var create: some View {
        Sheet(
            symbol: "key.fill", tint: .indigo, title: "Add an agent with a key",
            subtitle:
                "For an agent on a server that can’t open a sign-in page, such as Hermes. You paste a key into its settings."
        ) {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Name").fontWeight(.medium)
                    TextField("Hermes on my server", text: $model.keyName)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { if !trimmedName.isEmpty { model.createKey(name: trimmedName) } }
                    if let message = model.keyMessage {
                        Text(message).font(.callout).foregroundStyle(.secondary)
                    }
                }
                if !keyAgents.isEmpty { existing }
            }
        } footer: {
            Spacer()
            Button("Create Key") { model.createKey(name: trimmedName) }
                .keyboardShortcut(.defaultAction)
                .disabled(trimmedName.isEmpty || model.creatingKey)
        }
    }

    private var existing: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Agents with keys").fontWeight(.medium)
            Card {
                ForEach(keyAgents) { key in
                    HStack {
                        Image(systemName: "server.rack").foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(key.name)
                            Text("Added \(key.created.formatted(date: .abbreviated, time: .omitted))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if model.removingAgents.contains(key.id) {
                            Text("Disconnecting…").font(.callout).foregroundStyle(.secondary)
                        } else {
                            Button("Disconnect", role: .destructive) { model.removeAgent(key) }.controlSize(
                                .small)
                        }
                    }
                    if key.id != keyAgents.last?.id { Divider() }
                }
            }
        }
    }

    private func created(_ key: ServerKey, secret: String) -> some View {
        Sheet(
            symbol: "checkmark", tint: .green, title: "Key for “\(key.name)”",
            subtitle: "Add Doorman to the agent’s MCP servers with these two values."
        ) {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Server URL").fontWeight(.medium)
                    CopyField(Preferences.origin.map { $0.appending(path: "mcp").absoluteString } ?? "")
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Header").fontWeight(.medium)
                    CopyField("Authorization: Bearer \(secret)", concealed: true)
                }
                Callout(
                    symbol: "eye.slash.fill",
                    text:
                        "Doorman won’t show this key again. Anyone with it can use Doorman as you allow, until you remove it.",
                    tint: .indigo
                )
            }
        } footer: {
            Spacer()
            Button("Done") {
                model.dismissKey()
            }
            .keyboardShortcut(.defaultAction)
        }
    }
}
