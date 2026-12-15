import DoormanCore
import SwiftUI

/// First-time setup: the owner's Cloudflare account, Mac access, then a first agent.
struct SetupView: View {
    @Bindable var model: AppModel
    private let token = State(initialValue: "")

    var body: some View {
        switch model.setup {
        case .token, .failed:
            connect
        case .retrying:
            Sheet(
                symbol: "cloud", title: "Checking Cloudflare access…",
                subtitle: "New tokens can take a moment."
            ) {
                ProgressView().controlSize(.small).accessibilityLabel("Retrying Cloudflare access")
            }
        case .deploying:
            Sheet(
                symbol: "cloud", title: "Setting up your connector…",
                subtitle: "This takes a few seconds."
            ) {
                ProgressView().controlSize(.small)
            }
        case .done:
            ready
        }
    }

    private var connect: some View {
        Sheet(
            symbol: "cloud.fill", title: model.isSetUp ? "Paste a new Cloudflare token" : "Set up Doorman",
            subtitle: model.isSetUp
                ? "Doorman uses it to keep your connector up to date. Your agents stay connected."
                : "Your connector runs in your Cloudflare account. It processes requests and shares results with your agent."
        ) {
            VStack(alignment: .leading, spacing: 18) {
                Step(
                    number: 1, title: "Create a token in Cloudflare",
                    detail:
                        "Use a dedicated account. Review the account-wide permissions, then choose Create token."
                ) {
                    Button("Open Cloudflare") { NSWorkspace.shared.open(CloudflareDeployer.tokenPage) }
                        .padding(.top, 4)
                }
                Step(
                    number: 2, title: "Paste your API token here",
                    detail: "Copy the top value, starting with cfat_. You don’t need the Account ID."
                ) {
                    SecureField("cfat_…  Paste with ⌘V", text: token.projectedValue)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(start)
                        .padding(.top, 4)
                }
                if case .failed(let message) = model.setup {
                    Callout(symbol: "exclamationmark.triangle.fill", text: message)
                }
            }
        } footer: {
            Text("Can edit Workers and KV and read account settings.").foregroundStyle(.secondary)
            Spacer()
            Button("Set Up", action: start)
                .keyboardShortcut(.defaultAction)
                .disabled(trimmed(token.wrappedValue).isEmpty)
        }
    }

    /// Everything else happens in the menu: agents, and access to Mail, Messages and Calendar,
    /// each asked for when it's needed.
    private var ready: some View {
        Sheet(
            symbol: "checkmark", tint: .green, title: "Doorman is ready",
            subtitle: "Open it from the door in the menu bar to connect agents and choose what they can use."
        ) {
            EmptyView()
        } footer: {
            Spacer()
            Button("Done") { model.windows.close(.setup) }.keyboardShortcut(.defaultAction)
        }
    }

    private func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func start() {
        let code = trimmed(token.wrappedValue)
        guard !code.isEmpty, !model.setup.inProgress else { return }
        model.setUp(token: code)
    }
}
