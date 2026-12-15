import Carbon
import Foundation

/// A compiled AppleScript whose handlers Doorman calls. Every value goes in as an Apple Event
/// parameter to a fixed handler, never spliced into script text, so what an agent wrote can't
/// become script.
@MainActor
final class Script {
    struct Failure: Error {
        let message: String
    }

    private let source: String
    /// The app the script drives, started hidden before each call.
    private let app: String

    init(source: String, app: String) {
        self.source = source
        self.app = app
    }

    private lazy var compiled: NSAppleScript? = {
        let script = NSAppleScript(source: source)
        var error: NSDictionary?
        return script?.compileAndReturnError(&error) == true ? script : nil
    }()

    @discardableResult
    func call(_ handler: String, _ arguments: Any...) throws -> NSAppleEventDescriptor {
        guard MacSetup.isReady(app) else { throw Failure(message: "The app isn’t ready.") }
        guard let compiled else { throw Failure(message: "Doorman’s script didn’t compile.") }
        let event = NSAppleEventDescriptor.appleEvent(
            withEventClass: AEEventClass(kASAppleScriptSuite), eventID: AEEventID(kASSubroutineEvent),
            targetDescriptor: .currentProcess(), returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID))
        event.setDescriptor(.init(string: handler.lowercased()), forKeyword: AEKeyword(keyASSubroutineName))
        let parameters = NSAppleEventDescriptor.list()
        for (index, argument) in arguments.enumerated() {
            parameters.insert(try Self.descriptor(argument), at: index + 1)
        }
        event.setDescriptor(parameters, forKeyword: keyDirectObject)
        var error: NSDictionary?
        let result = compiled.executeAppleEvent(event, error: &error)
        if let error {
            throw Failure(
                message: error[NSAppleScript.errorMessage] as? String ?? "The app refused the request.")
        }
        return result
    }

    private static func descriptor(_ value: Any) throws -> NSAppleEventDescriptor {
        switch value {
        case let value as String: return .init(string: value)
        case let value as Int:
            guard let exact = Int32(exactly: value) else { throw Failure(message: "Number out of range.") }
            return .init(int32: exact)
        case let values as [String]:
            let list = NSAppleEventDescriptor.list()
            for (index, value) in values.enumerated() { list.insert(.init(string: value), at: index + 1) }
            return list
        default: return .null()
        }
    }
}
