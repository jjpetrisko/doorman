import AppKit
import SwiftUI

/// Opens Doorman's windows in front of everything. A menu bar app's menu exists only while it's
/// open, so a request that arrives with the menu closed must open its window from here.
@MainActor
final class Windows: NSObject, NSWindowDelegate {
    enum Kind: String {
        case setup = "Set up Doorman"
        case pairing = "Add an agent"
        case serverKey = "Add an agent on a server"
        case approval = "Approve"
    }

    private var open: [Kind: NSWindow] = [:]
    /// The menu's panel while it's open. It floats above every window, so it closes before one opens.
    weak var panel: NSWindow?
    private unowned let model: AppModel

    init(model: AppModel) {
        self.model = model
    }

    private func content(_ kind: Kind) -> AnyView {
        switch kind {
        case .setup: AnyView(SetupView(model: model))
        case .pairing: AnyView(PairingWindow(model: model))
        case .serverKey: AnyView(ServerKeyView(model: model))
        case .approval: AnyView(ApprovalWindow(model: model))
        }
    }

    func show(_ kind: Kind) {
        panel?.close()
        let window = open[kind] ?? make(kind)
        // Activation is only a request on current macOS; ordering front regardless is not.
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    // The window follows its content's size but never feeds a size back: the content is fixed at
    // its ideal size, and the window is resized after the layout pass that measured it. Letting
    // AppKit size the window from constraints looped and crashed while the countdown ticked.
    private func make(_ kind: Kind) -> NSWindow {
        let root = content(kind)
            .fixedSize()
            .onGeometryChange(for: CGSize.self, of: \.size) { [weak self] size in
                DispatchQueue.main.async { self?.resize(kind, to: size) }
            }
        let controller = NSHostingController(rootView: root)
        controller.sizingOptions = []
        controller.safeAreaRegions = []
        let window = NSWindow(contentViewController: controller)
        window.delegate = self
        window.title = kind.rawValue
        window.styleMask = [.titled, .closable]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.setContentSize(controller.view.fittingSize)
        window.center()
        open[kind] = window
        return window
    }

    /// Keeps the window's top edge in place, so it grows and shrinks downward.
    private func resize(_ kind: Kind, to size: CGSize) {
        guard let window = open[kind], size.width > 0, size.height > 0,
            window.contentRect(forFrameRect: window.frame).size != size
        else { return }
        let fitted = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
        var frame = window.frame
        frame.origin.y += frame.height - fitted.height
        frame.size = fitted.size
        window.setFrame(frame, display: true)
    }

    func windowWillClose(_ notification: Notification) {
        if let window = notification.object as? NSWindow, window === open[.serverKey] {
            model.dismissKey()
        }
    }

    func close(_ kind: Kind) {
        open[kind]?.close()
    }
}
