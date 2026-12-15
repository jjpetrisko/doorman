import AppKit
import SwiftUI

/// The frame every Doorman window shares: an icon tile, a title and a subtitle, the content, then
/// an optional footer on a quieter band.
struct Sheet<Content: View, Footer: View>: View {
    let symbol: String
    var tint: Color = .brand
    let title: String
    var subtitle: String?
    var width: CGFloat = 480
    @ViewBuilder let content: Content
    @ViewBuilder let footer: Footer

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 20) {
                HStack(alignment: .center, spacing: 14) {
                    IconTile(symbol: symbol, tint: tint)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title).font(.title2.weight(.semibold))
                        if let subtitle {
                            Text(subtitle).foregroundStyle(.secondary).wrapping()
                        }
                    }
                }
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 28)
            .padding(.top, 8)
            .padding(.bottom, 24)
            if Footer.self != EmptyView.self {
                Divider()
                HStack(spacing: 10) { footer }
                    .padding(.horizontal, 28)
                    .padding(.vertical, 14)
                    .background(.background.secondary)
            }
        }
        .frame(width: width)
        .tint(.brand)
    }
}

extension Sheet where Footer == EmptyView {
    init(
        symbol: String, tint: Color = .brand, title: String, subtitle: String? = nil,
        width: CGFloat = 480, @ViewBuilder content: () -> Content
    ) {
        self.init(
            symbol: symbol, tint: tint, title: title, subtitle: subtitle, width: width, content: content,
            footer: { EmptyView() })
    }
}

struct IconTile: View {
    let symbol: String
    let tint: Color

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 22, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 48, height: 48)
            .background(tint.gradient, in: .rect(cornerRadius: 12))
            .shadow(color: tint.opacity(0.35), radius: 6, y: 3)
    }
}

/// A numbered step in a short how-to.
struct Step<Accessory: View>: View {
    let number: Int
    let title: String
    var detail: String?
    @ViewBuilder var accessory: Accessory

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(number)")
                .font(.callout.weight(.semibold).monospacedDigit())
                .foregroundStyle(Color.brand)
                .frame(width: 24, height: 24)
                .background(Color.brand.opacity(0.15), in: .circle)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).fontWeight(.medium)
                if let detail { Text(detail).foregroundStyle(.secondary).wrapping() }
                accessory
            }
        }
    }
}

extension Step where Accessory == EmptyView {
    init(number: Int, title: String, detail: String) {
        self.init(number: number, title: title, detail: detail, accessory: { EmptyView() })
    }
}

/// A value to paste elsewhere, with a Copy button that confirms. `concealed` asks clipboard
/// managers not to keep it (nspasteboard.org).
struct CopyField: View {
    let value: String
    var concealed = false
    // `State` spelled out: the @State macro needs Xcode's macro plugins. SwiftUI finds it all the same.
    private let copied = State(initialValue: false)

    init(_ value: String, concealed: Bool = false) {
        self.value = value
        self.concealed = concealed
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(value)
                .font(.callout)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                let board = NSPasteboard.general
                board.clearContents()
                board.setString(value, forType: .string)
                if concealed {
                    board.setString(
                        "", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
                }
                copied.wrappedValue = true
            } label: {
                Label(
                    copied.wrappedValue ? "Copied" : "Copy",
                    systemImage: copied.wrappedValue ? "checkmark" : "doc.on.doc"
                )
                .frame(minWidth: 64)
            }
            .controlSize(.small)
        }
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .background(.background.secondary, in: .rect(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator))
    }
}

/// A labelled row in a card of facts.
struct FactRow<Value: View>: View {
    let label: String
    @ViewBuilder let value: Value

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label).foregroundStyle(.secondary).frame(width: 96, alignment: .leading)
            value.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct Card<Content: View>: View {
    var spacing: CGFloat = 10
    var padding = EdgeInsets(top: 14, leading: 14, bottom: 14, trailing: 14)
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) { content }
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.background.secondary, in: .rect(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator))
    }
}

/// A warning the owner must not miss.
struct Callout: View {
    let symbol: String
    let text: String
    var tint: Color = .orange

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol).foregroundStyle(tint)
            Text(text).wrapping()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.12), in: .rect(cornerRadius: 10))
    }
}

extension View {
    /// Wraps onto as many lines as it needs inside a fixed-width window.
    func wrapping() -> some View {
        fixedSize(horizontal: false, vertical: true)
    }
}

extension Color {
    /// The raised selection in a segmented control: white in light mode, a lighter gray in dark.
    static let selectedSegment = Color(
        nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                ? NSColor(white: 1, alpha: 0.16) : .white
        })
}
