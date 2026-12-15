/// Shortens text sent to an agent. The Mac never makes the final cut: a cut made before redaction
/// could fall between a code and its code word. It sends `redactionMargin` characters past the
/// limit and marks the field `<name>_truncated`; the Worker redacts, then drops those characters
/// (`CUT_MARGIN` in worker/src/redact.ts, which must equal this).
enum Excerpt {
    static let redactionMargin = 64

    /// `text` limited to `limit` UTF-16 units plus the margin. `wasCut` says the text was already
    /// cut elsewhere, so the Worker must still drop its last characters.
    static func cut(_ text: String, to limit: Int, wasCut: Bool = false) -> (text: String, cut: Bool) {
        guard wasCut || text.utf16.count > limit else { return (text, false) }
        let units = text.utf16.prefix(limit + redactionMargin)
        let end = units.last.map { (0xD800...0xDBFF).contains($0) } == true ? 1 : 0
        return (String(decoding: units.dropLast(end), as: UTF16.self), true)
    }
}
