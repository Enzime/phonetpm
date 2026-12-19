import Foundation

/// Longest host name or key label shown, in code points (as `proto::MAX_NAME_CHARS`).
let maxNameChars = 64

/// Longest request description shown, in code points (as `proto::MAX_DESCRIPTION_CHARS`).
let maxDescriptionChars = 200

/// Makes peer-supplied text safe to display, with the rules of the Rust
/// `proto::sanitize_text`: drops control (Cc) and format (Cf: bidi overrides
/// and isolates, zero-width characters, ...) characters, collapses whitespace
/// runs (including newlines) to one space, trims, and truncates to `maxChars`
/// code points, ending in '…' when truncated. The phone applies it on its own
/// and never relies on the host having done so.
func sanitizeText(_ s: String, maxChars: Int) -> String {
    var out = String.UnicodeScalarView()
    var pendingSpace = false
    for scalar in s.unicodeScalars {
        let props = scalar.properties
        if props.isWhitespace {
            // Unicode White_Space, as Rust's `char::is_whitespace`.
            pendingSpace = !out.isEmpty
        } else if props.generalCategory == .control || props.generalCategory == .format {
            continue
        } else {
            if pendingSpace {
                out.append(" ")
                pendingSpace = false
            }
            out.append(scalar)
        }
    }
    if out.count <= maxChars { return String(out) }
    var cut = String(String.UnicodeScalarView(out.prefix(max(maxChars - 1, 0))))
    while cut.hasSuffix(" ") { cut.removeLast() }
    return cut + "…"
}

/// How a host appears wherever the user decides about it: `<name> (<first 8 of peer id>)`.
func hostLabel(_ hostName: String, _ peerId: String) -> String {
    "\(sanitizeText(hostName, maxChars: maxNameChars)) (\(peerId.prefix(8)))"
}
