import AppKit
import SwiftUI

extension Color {
    /// Doorman's accent: a calm teal, beside Mail's blue and Messages' green.
    static let brand = Color(red: 0.08, green: 0.62, blue: 0.56)
}

/// Doorman's mark, drawn rather than taken from SF Symbols, whose license excludes logos and app
/// icons. `scripts/make-icon.swift` renders the app icon from this file.
struct Mark: Shape {
    func path(in rect: CGRect) -> Path {
        let size = min(rect.width, rect.height)
        let origin = CGPoint(x: rect.midX - size / 2, y: rect.midY - size / 2)
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: origin.x + x * size, y: origin.y + y * size)
        }
        // A door standing ajar in its frame: the frame's outline, and the open door in perspective
        // with its knob cut out. Both stay legible at menu bar size.
        var frame = Path()
        frame.move(to: point(0.27, 0.92))
        frame.addLine(to: point(0.27, 0.1))
        frame.addLine(to: point(0.77, 0.1))
        frame.addLine(to: point(0.77, 0.92))
        var door = Path()
        door.move(to: point(0.27, 0.1))
        door.addLine(to: point(0.55, 0.02))
        door.addLine(to: point(0.55, 0.98))
        door.addLine(to: point(0.27, 0.92))
        door.closeSubpath()
        let knob = Path(
            ellipseIn: CGRect(
                origin: point(0.445, 0.5), size: CGSize(width: size * 0.07, height: size * 0.07)))
        return frame.strokedPath(StrokeStyle(lineWidth: size * 0.07, lineCap: .round, lineJoin: .round))
            .union(door).subtracting(knob)
    }
}

/// The app icon's artwork: the mark on a brand squircle, inset as macOS icons are.
struct AppIconArt: View {
    var body: some View {
        GeometryReader { geometry in
            let side = geometry.size.width * 824 / 1024
            ZStack {
                RoundedRectangle(cornerRadius: side * 0.2237, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.16, green: 0.72, blue: 0.64), .brand.mix(with: .black, by: 0.15),
                            ],
                            startPoint: .top, endPoint: .bottom)
                    )
                    .frame(width: side, height: side)
                    .shadow(color: .black.opacity(0.25), radius: side * 0.02, y: side * 0.01)
                Mark().fill(.white).frame(width: side * 0.6, height: side * 0.6)
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
    }
}

extension NSImage {
    /// The mark as template images, which the menu bar tints for light and dark. Paused, the
    /// door dims behind a pause badge, so the state shows without opening the panel.
    @MainActor static let menuBarMark = template(Mark().fill(.black).frame(width: 16, height: 16))
    @MainActor static let menuBarPaused = template(
        HStack(alignment: .bottom, spacing: 1.5) {
            Mark().fill(.black.opacity(0.35)).frame(width: 15, height: 15)
            HStack(spacing: 1.5) {
                Capsule().frame(width: 2.5, height: 8)
                Capsule().frame(width: 2.5, height: 8)
            }
        }
        .frame(height: 16))

    @MainActor private static func template(_ content: some View) -> NSImage {
        let renderer = ImageRenderer(content: content)
        renderer.scale = 2
        let image = renderer.nsImage ?? NSImage()
        image.isTemplate = true
        return image
    }
}
