import Foundation

/// Maps a relay operation to the store that answers it. Only these names are ever executed;
/// anything else from the wire is refused.
public struct Operations: Sendable {
    let messages: MessagesStore
    let mail: MailStore

    public init(messages: MessagesStore = MessagesStore(), mail: MailStore = MailStore()) {
        self.messages = messages
        self.mail = mail
    }

    public func run(op: String, args: JSONValue) -> Result<JSONValue, RelayError> {
        let limit = args["limit"]?.int ?? MessagesStore.maxPageSize
        let cursor = args["cursor"]?.string
        do {
            switch op {
            case "messages_lookup_contact":
                return .success(try messages.names.lookup(args["name"]?.string ?? ""))
            case "messages_list_chats":
                return .success(try messages.listChats(limit: limit, cursor: cursor))
            case "messages_read_chat":
                guard let chat = args["chat_id"]?.string else {
                    return .failure(RelayError("chat_id is required."))
                }
                return .success(
                    try messages.readChat(
                        chatID: chat, since: args["since"]?.string, before: args["before"]?.string,
                        limit: limit, cursor: cursor))
            case "messages_search":
                return .success(
                    try messages.scan(
                        since: args["since"]?.string, before: args["before"]?.string, cursor: cursor))
            case "mail_list_folders":
                return .success(try mail.listFolders())
            case "mail_search":
                return .success(
                    try mail.scan(
                        folder: args["folder"]?.string, from: args["from"]?.string, to: args["to"]?.string,
                        since: args["since"]?.string, before: args["before"]?.string,
                        unread: args["unread"]?.bool, includeBodies: !(args["query"]?.string ?? "").isEmpty,
                        includeRecipients: args["match_to"]?.bool == true,
                        cursor: cursor))
            case "mail_get_attachment":
                guard let id = args["id"]?.string, let index = args["index"]?.int else {
                    return .failure(RelayError("id and index are required."))
                }
                return .success(try mail.attachment(id: id, index: index))
            case "mail_read_thread":
                guard let id = args["thread_id"]?.string else {
                    return .failure(RelayError("thread_id is required."))
                }
                return .success(try mail.readThread(id: id))
            case "mail_read":
                guard let id = args["id"]?.string else { return .failure(RelayError("id is required.")) }
                return .success(try mail.read(id: id, allParts: args["all_parts"]?.bool ?? false))
            default:
                return .failure(RelayError("This Mac doesn’t support \(op) yet."))
            }
        } catch let error as RelayError {
            return .failure(error)
        } catch is ReadOnlyDatabase.Failure {
            return .failure(.noDiskAccess)
        } catch {
            return .failure(RelayError("Doorman couldn’t complete this request."))
        }
    }
}
