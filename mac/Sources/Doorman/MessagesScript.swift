import AppKit
import DoormanCore

/// Sends through Messages' scripting interface, and opens drafts through its sms: links.
@MainActor
final class MessagesScript: TextSender {
    private static let source = """
        on sendToChat(chatID, theText)
            tell application "Messages" to send theText to chat id chatID
        end sendToChat

        on sendToHandle(handle, theText)
            tell application "Messages"
                set targetAccount to first account whose service type is iMessage
                send theText to participant handle of targetAccount
            end tell
        end sendToHandle
        """

    private let script = Script(source: MessagesScript.source, app: MacSetup.messages)

    func send(_ text: String, chat: String) throws { try script.call("sendToChat", chat, text) }
    func send(_ text: String, to handle: String) throws { try script.call("sendToHandle", handle, text) }

    func openDraft(_ text: String, to handles: [String]) throws {
        // Encoded by hand: a + in a phone number left as is would be read back as a space.
        func encoded(_ value: String) -> String {
            value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        }
        let link = "sms://open?addresses=\(handles.map(encoded).joined(separator: ","))&body=\(encoded(text))"
        guard let url = URL(string: link), NSWorkspace.shared.open(url) else {
            throw RelayError("Messages couldn’t open the conversation.")
        }
    }
}
