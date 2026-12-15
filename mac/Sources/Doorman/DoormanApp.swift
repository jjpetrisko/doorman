import DoormanCore
import SwiftUI

@main
enum Launcher {
    /// Launched through `open`, so Doorman, not a terminal, is the process macOS checks for access:
    /// - `--diagnose` writes a content-free report of the Messages and Mail stores and quits.
    /// - `--snapshot <folder>` draws the panel in a few states, for design review, and quits.
    @MainActor static func main() {
        let arguments = CommandLine.arguments
        if arguments.contains("--diagnose") {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try? encoder.encode(Diagnostics.report()).write(to: support("diagnose.json"))
            return
        }
        if let flag = arguments.firstIndex(of: "--snapshot"), arguments.indices.contains(flag + 1) {
            return Snapshot.write(to: URL(filePath: arguments[flag + 1]))
        }
        DoormanApp.main()
    }

    private static func support(_ file: String) -> URL {
        let folder = FileManager.default.homeDirectoryForCurrentUser.appending(
            path: "Library/Application Support/Doorman")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appending(path: file)
    }
}

struct DoormanApp: App {
    // A plain stored model: SwiftUI's @State macro needs Xcode's macro plugins, and the App
    // value lives for the whole process anyway. Observation still tracks reads in `body`.
    private let model = AppModel()

    var body: some Scene {
        MenuBarExtra {
            PanelView(model: model)
        } label: {
            Image(nsImage: model.paused ? .menuBarPaused : .menuBarMark)
        }
        .menuBarExtraStyle(.window)
    }
}

struct ApprovalWindow: View {
    @Bindable var model: AppModel

    var body: some View {
        if let request = model.approvals.pending.first {
            ApprovalView(
                request: request, waiting: model.approvals.pending.count,
                armed: model.armedApproval == request.id
            ) { model.decide(request, send: $0) }
            .id(request.id)
            .task(id: request.id) {
                model.armedApproval = nil
                try? await Task.sleep(for: .seconds(1))
                model.armedApproval = request.id
            }
        } else {
            // Nothing left to decide, whether sent, denied or expired.
            Color.clear.frame(width: 1, height: 1).task { model.windows.close(.approval) }
        }
    }
}
