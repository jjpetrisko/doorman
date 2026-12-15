import DoormanCore
import SwiftUI

/// Adding an agent from start to finish: how to connect, the number to pick, and the outcome.
struct PairingWindow: View {
    @Bindable var model: AppModel

    var body: some View {
        switch model.pairing {
        case .offline:
            Sheet(
                symbol: "wifi.exclamationmark", tint: .orange, title: "Doorman isn’t connected",
                subtitle:
                    "Your Mac can’t reach your connector right now. Check your internet connection, then try again."
            ) {
                EmptyView()
            } footer: {
                Spacer()
                Button("Try Again") { model.addAgent() }.keyboardShortcut(.defaultAction)
            }
        case .waiting(let until):
            Waiting(until: until, model: model)
        case .request(let request):
            PairingView(request: request) { model.decide(request, code: $0) }
        case .checking:
            Sheet(symbol: "hourglass", title: "Checking…", subtitle: "Confirming the number with your agent.")
            {
                ProgressView().controlSize(.small)
            }
        case .unconfirmed:
            Sheet(symbol: "questionmark.circle", title: "Sign-in unconfirmed",
                subtitle: "Check the browser and Doorman’s agent list before starting another sign-in.") {
                EmptyView()
            } footer: {
                Spacer()
                Button("Close") { model.windows.close(.pairing) }
            }
        case .approved(let name):
            Sheet(
                symbol: "checkmark", tint: .green, title: "Sign-in approved",
                subtitle: "“\(name)” can finish connecting in your browser. Check the agent list in Doorman to confirm."
            ) {
                EmptyView()
            } footer: {
                Text("Remove it any time from the Doorman menu.").foregroundStyle(.secondary)
                Spacer()
                Button("Done") { model.windows.close(.pairing) }.keyboardShortcut(.defaultAction)
            }
        case .failed(let notice):
            Sheet(symbol: "xmark", tint: .red, title: failureTitle(notice), subtitle: failureDetail(notice)) {
                EmptyView()
            } footer: {
                Spacer()
                Button("Close") { model.windows.close(.pairing) }
                Button("Try Again") { model.addAgent() }.keyboardShortcut(.defaultAction)
            }
        }
    }

    private func failureTitle(_ notice: PairingNotice) -> String {
        switch notice {
        case .expired: "Time ran out"
        case .someoneElseTried: "Two agents tried at once"
        default: "Agent not added"
        }
    }

    private func failureDetail(_ notice: PairingNotice) -> String {
        switch notice {
        case .expired: "No number was picked in time, so nothing was connected."
        case .someoneElseTried:
            "Another sign-in started while yours was waiting, so Doorman refused both. If that wasn’t you too, someone may have your connector address."
        default: "The number didn’t match, or you chose Deny, so nothing was connected."
        }
    }
}

private struct Waiting: View {
    let until: Date
    let model: AppModel

    var body: some View {
        Sheet(
            symbol: "person.badge.plus", title: "Add an agent",
            subtitle: "Works with Claude, ChatGPT, Gemini and other agents."
        ) {
            VStack(alignment: .leading, spacing: 18) {
                Step(number: 1, title: "Copy this address") {
                    CopyField(Preferences.origin?.appending(path: "mcp").absoluteString ?? "").padding(
                        .top, 4)
                }
                Step(
                    number: 2, title: "Paste it into your agent",
                    detail: "Add it as a custom connector, then click Connect.")
                Step(number: 3, title: "Click the number your browser shows", detail: "It appears here.")
            }
        } footer: {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let left = max(0, Int(until.timeIntervalSince(context.date)))
                HStack(spacing: 8) {
                    if left > 0 {
                        ProgressView().controlSize(.small)
                        Text("Waiting for your agent")
                        Text(String(format: "%d:%02d", left / 60, left % 60))
                            .monospacedDigit().foregroundStyle(.secondary)
                    } else {
                        Image(systemName: "clock").foregroundStyle(.secondary)
                        Text("Time ran out").foregroundStyle(.secondary)
                        Button("Start Again") { model.addAgent() }.buttonStyle(.link)
                    }
                }
            }
            Spacer()
            Button("Agent on a server?") { model.windows.show(.serverKey) }
                .buttonStyle(.link)
                .foregroundStyle(Color.brand)
                .help("Connect an agent that can’t open a browser, with a key instead")
        }
    }
}

/// Number matching: the owner clicks the number their browser shows. Picking wrong, or Deny,
/// refuses the request. Deny holds the default focus.
struct PairingView: View {
    let request: PairingRequest
    let decide: (Int?) -> Void

    var body: some View {
        Sheet(
            symbol: "lock.shield", title: "Approve this agent?",
            subtitle: "Click the number your browser is showing."
        ) {
            VStack(alignment: .leading, spacing: 16) {
                Card {
                    FactRow(label: "Calls itself") { Text("“\(request.clientName)”").fontWeight(.medium) }
                    FactRow(label: "Published by") {
                        if let domain = request.clientDomain {
                            Label(domain, systemImage: "checkmark.seal.fill").foregroundStyle(.green)
                        } else {
                            Label("Unverified", systemImage: "exclamationmark.triangle.fill").foregroundStyle(
                                .orange)
                        }
                    }
                    FactRow(label: "Access goes to") { Text(request.redirectHost).monospaced() }
                }
                if request.loopback {
                    Callout(
                        symbol: "exclamationmark.triangle.fill",
                        text:
                            "Access goes to an app on a computer. Continue only if you just started it yourself."
                    )
                }
                HStack(spacing: 12) {
                    ForEach(request.codes, id: \.self) { code in
                        Button(String(code)) { decide(code) }.buttonStyle(NumberButton())
                    }
                }
            }
        } footer: {
            Text("Didn’t start this?").foregroundStyle(.secondary)
            Spacer()
            Button("Deny", role: .cancel) { decide(nil) }.keyboardShortcut(.defaultAction)
        }
    }
}

private struct NumberButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 34, weight: .semibold, design: .rounded).monospacedDigit())
            .frame(maxWidth: .infinity, minHeight: 80)
            .background(
                configuration.isPressed ? Color.brand.opacity(0.25) : Color.primary.opacity(0.06),
                in: .rect(cornerRadius: 12)
            )
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.separator))
            .contentShape(.rect(cornerRadius: 12))
    }
}
