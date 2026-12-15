import DoormanCore
import Foundation

/// Drives Mail through its scripting interface.
@MainActor
final class MailScript: MailComposer {
    private static let source = """
        on findMessage(accountID, mailboxPath, messageID)
            tell application "Mail"
                return first message of mailbox mailboxPath of account id accountID whose id is messageID
            end tell
        end findMessage

        on build(kind, accountID, mailboxPath, messageID, theSubject, theBody, toList, ccList, bccList)
            tell application "Mail"
                set m to missing value
                try
                    if kind is "new" then
                        set m to make new outgoing message with properties {visible:false, content:theBody, subject:theSubject}
                    else
                        set original to my findMessage(accountID, mailboxPath, messageID)
                        if kind is "reply" then
                            set m to reply original opening window false
                            set content of m to theBody
                        else
                            set m to forward original opening window false
                            set content of m to theBody & return & return & (content of m)
                        end if
                        delete every to recipient of m
                        delete every cc recipient of m
                        delete every bcc recipient of m
                    end if
                    if kind is not "new" then set subject of m to theSubject
                    repeat with a in toList
                        make new to recipient at end of to recipients of m with properties {address:(a as text)}
                    end repeat
                    repeat with a in ccList
                        make new cc recipient at end of cc recipients of m with properties {address:(a as text)}
                    end repeat
                    repeat with a in bccList
                        make new bcc recipient at end of bcc recipients of m with properties {address:(a as text)}
                    end repeat
                    return id of m
                on error errorText number errorNumber
                    if m is not missing value then close m saving no
                    error errorText number errorNumber
                end try
            end tell
        end build

        on readBack(outgoingID)
            tell application "Mail"
                set m to outgoing message id outgoingID
                return {subject of m, content of m, address of every to recipient of m, ¬
                    address of every cc recipient of m, address of every bcc recipient of m, sender of m}
            end tell
        end readBack

        on previewSender()
            tell application "Mail" to return primary email
        end previewSender

        on sendMessage(outgoingID)
            tell application "Mail" to send (outgoing message id outgoingID)
        end sendMessage

        on saveDraft(outgoingID)
            tell application "Mail"
                close (outgoing message id outgoingID) saving yes
            end tell
        end saveDraft

        on discard(outgoingID)
            tell application "Mail" to close (outgoing message id outgoingID) saving no
        end discard

        on trashMessage(accountID, mailboxPath, messageID)
            tell application "Mail" to delete (my findMessage(accountID, mailboxPath, messageID))
        end trashMessage
        """

    private let script = Script(source: MailScript.source, app: MacSetup.mail)

    func previewSender() throws -> String? {
        guard let sender = try script.call("previewSender").stringValue,
            OutgoingMail.isPlainAddress(sender) else { return nil }
        return sender
    }

    func build(_ mail: OutgoingMail, original: MailStore.Locator?) throws -> (handle: Int, built: BuiltMail) {
        let result = try script.call(
            "build", mail.kind.rawValue, original?.account ?? "", original?.mailbox ?? "",
            Int(original?.id ?? 0), mail.subject, mail.body, mail.to, mail.cc, mail.bcc)
        let handle = Int(result.int32Value)
        // A message left open after a failure is one Mail later saves as a draft on its own.
        let fields: NSAppleEventDescriptor
        do {
            fields = try script.call("readBack", handle)
        } catch {
            discard(handle)
            throw error
        }
        func text(_ index: Int) -> String { fields.atIndex(index)?.stringValue ?? "" }
        func list(_ index: Int) -> [String] {
            guard let descriptor = fields.atIndex(index), descriptor.numberOfItems > 0 else { return [] }
            return (1...descriptor.numberOfItems).compactMap { descriptor.atIndex($0)?.stringValue }
        }
        // Mail has no scripting access to an outgoing email's attachments; MailActions infers them.
        let sender = text(6)
        let bare = sender.split(separator: "<").last.map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: "> ")) }
        let built = BuiltMail(
            to: list(3), cc: list(4), bcc: list(5), subject: text(1), content: text(2), sender: bare.flatMap { OutgoingMail.isPlainAddress($0) ? $0 : nil } ?? sender,
            attachments: nil)
        return (handle, built)
    }

    func send(_ handle: Int) throws { try script.call("sendMessage", handle) }
    func save(_ handle: Int) throws { try script.call("saveDraft", handle) }
    func discard(_ handle: Int) { _ = try? script.call("discard", handle) }

    func trash(_ message: MailStore.Locator) throws {
        try script.call("trashMessage", message.account, message.mailbox, Int(message.id))
    }
}
