// Renders Resources/AppIcon.icns from the app's own mark:
//   swiftc -parse-as-library scripts/make-icon.swift Sources/Doorman/Brand.swift -o /tmp/make-icon && /tmp/make-icon
import AppKit
import SwiftUI

@main
enum MakeIcon {
    @MainActor static func main() throws {
        let iconset = URL(filePath: NSTemporaryDirectory()).appending(path: "AppIcon.iconset")
        try? FileManager.default.removeItem(at: iconset)
        try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
        for points in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                let renderer = ImageRenderer(
                    content: AppIconArt().frame(width: CGFloat(points), height: CGFloat(points)))
                renderer.scale = CGFloat(scale)
                guard let image = renderer.cgImage else { throw CocoaError(.fileWriteUnknown) }
                let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!
                let name = scale == 1 ? "icon_\(points)x\(points).png" : "icon_\(points)x\(points)@2x.png"
                try png.write(to: iconset.appending(path: name))
            }
        }
        let iconutil = Process()
        iconutil.executableURL = URL(filePath: "/usr/bin/iconutil")
        iconutil.arguments = ["-c", "icns", iconset.path, "-o", "Resources/AppIcon.icns"]
        try iconutil.run()
        iconutil.waitUntilExit()
    }
}
