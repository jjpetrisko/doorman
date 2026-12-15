import AppKit
import DoormanCore
import SwiftUI

/// Shows exactly what will be sent. Send has no keyboard shortcut, so a keypress can't send, and
/// stays off until a request has been on screen for a moment, so a click meant for the previous
/// one can't approve it.
struct ApprovalView: View {
    let request: Approvals.Request
    let waiting: Int
    let armed: Bool
    let decide: (Bool) -> Void

    var body: some View {
        switch request.item {
        case .email(let email):
            sheet(
                title: "Send this email?",
                subtitle: email.context.map { "\(request.agent) · \($0)" }
                    ?? "\(request.agent) wrote this email and wants to send it.",
                content: email.built.content
            ) {
                Card {
                    FactRow(label: "From") { Text(email.built.sender).monospaced().textSelection(.enabled) }
                    recipients(
                        "To", email.built.to.map { ($0, nil) }, new: email.newRecipients, kind: "emailed")
                    recipients(
                        "Cc", email.built.cc.map { ($0, nil) }, new: email.newRecipients, kind: "emailed")
                    recipients(
                        "Bcc", email.built.bcc.map { ($0, nil) }, new: email.newRecipients, kind: "emailed")
                    FactRow(label: "Subject") { Text(email.built.subject).textSelection(.enabled) }
                }
            } extra: {
                if let attachments = email.built.attachments, !attachments.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Attachments from the original email").font(.caption).foregroundStyle(.secondary)
                        ForEach(attachments.indices, id: \.self) { index in
                            Label(MailActions.oneLine(attachments[index]), systemImage: "paperclip")
                                .font(.callout.monospaced())
                        }
                    }
                }
            }
        case .text(let conversation, let text):
            sheet(
                title: "Send this text?", subtitle: "\(request.agent) wrote this text and wants to send it.",
                content: text
            ) {
                Card {
                    if let name = conversation.name { FactRow(label: "Group") { Text(name) } }
                    recipients(
                        "To", conversation.people.map { ($0.handle, $0.name) },
                        new: conversation.newRecipients,
                        kind: "texted")
                }
            } extra: {
                EmptyView()
            }
        case .event(let change):
            let deleting = change.after == nil
            sheet(
                symbol: "calendar", title: deleting ? "Delete this event?" : "Change this event?",
                subtitle:
                    "\(request.agent) wants to \(deleting ? "delete" : "change") an event in your calendar.",
                content: change.after.flatMap { $0.notes != change.before.notes ? $0.notes ?? "" : nil },
                action: deleting ? "Delete" : "Change"
            ) {
                eventFacts(change)
            } extra: {
                EmptyView()
            }
        }
    }

    /// The event as it is, with each field the agent would change shown struck out above its new value.
    private func eventFacts(_ change: EventChange) -> some View {
        let before = change.before, after = change.after ?? change.before
        return Card {
            changed("Event", before.title, after.title)
            FactRow(label: "Calendar") { Text(before.calendar) }
            changed("When", Self.when(before), Self.when(after),
                changed: before.start != after.start || before.end != after.end || before.allDay != after.allDay)
            if before.location != nil || after.location != nil {
                changed("Where", before.location ?? "None", after.location ?? "None")
            }
            if after.notes != before.notes {
                FactRow(label: "Notes") {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(before.notes ?? "None").strikethrough().foregroundStyle(.secondary).lineLimit(3)
                        Text("New notes below").foregroundStyle(.secondary)
                    }
                }
            } else if let notes = before.notes {
                FactRow(label: "Notes") { Text(notes).lineLimit(3) }
            }
        }
    }

    private func changed(_ label: String, _ old: String, _ new: String, changed: Bool? = nil) -> some View {
        let differs = changed ?? (old != new)
        return FactRow(label: label) {
            VStack(alignment: .leading, spacing: 2) {
                if differs {
                    Text(old).strikethrough().foregroundStyle(.secondary).lineLimit(3)
                }
                // What would change is shown in full, so nothing new can sit out of view.
                Text(new).lineLimit(differs ? nil : 3).textSelection(.enabled)
            }
        }
    }

    private static func when(_ event: CalendarEvent) -> String {
        event.allDay
            ? (event.start..<max(event.start, event.end.addingTimeInterval(-1)))
                .formatted(.interval.weekday(.abbreviated).month(.abbreviated).day().year()) + ", all day"
            : [event.start, event.end].map {
                $0.formatted(.dateTime.year().month().day().hour().minute().second().timeZone(.iso8601(.long)))
            }.joined(separator: " – ")
    }

    private func sheet<Facts: View, Extra: View>(
        symbol: String = "paperplane.fill", title: String, subtitle: String, content: String?,
        action: String = "Send", @ViewBuilder facts: () -> Facts, @ViewBuilder extra: () -> Extra
    ) -> some View {
        Sheet(symbol: symbol, title: title, subtitle: subtitle, width: 560) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    facts()
                    if let content {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(content)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(12)
                                .background(.background, in: .rect(cornerRadius: 10))
                                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator))
                            Text(Self.size(content)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    extra()
                }
                .padding(.trailing, 8)
            }
            .frame(height: min(520, max(160, (NSScreen.main?.visibleFrame.height ?? 720) - 240)))
        } footer: {
            if waiting > 1 { Text("\(waiting - 1) more waiting").foregroundStyle(.secondary) }
            Spacer()
            Button("Deny", role: .cancel) { decide(false) }.keyboardShortcut(.cancelAction)
            Button(action) { decide(true) }
                .buttonStyle(.borderedProminent)
                .disabled(!armed)
        }
    }

    private static func size(_ content: String) -> String {
        let lines = content.split(separator: "\n", omittingEmptySubsequences: false).count
        return "\(lines) \(lines == 1 ? "line" : "lines"), \(content.count) characters"
    }

    /// Each address with its contact name if known, and a warning for one never written to before.
    @ViewBuilder
    private func recipients(
        _ label: String, _ people: [(address: String, name: String?)], new: Set<String>, kind: String
    )
        -> some View
    {
        if !people.isEmpty {
            FactRow(label: label) {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(people, id: \.address) { person in
                        VStack(alignment: .leading, spacing: 2) {
                            if let name = person.name { Text(name) }
                            Text(person.address).monospaced().textSelection(.enabled)
                                .foregroundStyle(person.name == nil ? .primary : .secondary)
                            if new.contains(person.address) {
                                Label(
                                    kind == "texted" ? "No previous direct text found" : "No previous email found",
                                    systemImage: "exclamationmark.triangle.fill"
                                )
                                .font(.caption).foregroundStyle(.orange)
                            }
                        }
                    }
                }
            }
        }
    }
}
