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

/// Bech32 (BIP 173), the encoding of age recipients.
func bech32(_ prefix: String, _ data: Data) -> String {
    let alphabet = Array("qpzry9x8gf2tvdw0s3jn54khce6mua7l")
    // Eight-bit bytes to five-bit groups, padded with zeros.
    var groups: [UInt8] = []
    var bits = 0
    var buffer = 0
    for byte in data {
        buffer = (buffer << 8 | Int(byte)) & 0xfff
        bits += 8
        while bits >= 5 {
            bits -= 5
            groups.append(UInt8(buffer >> bits & 31))
        }
    }
    if bits > 0 { groups.append(UInt8(buffer << (5 - bits) & 31)) }

    func polymod(_ values: [UInt8]) -> UInt32 {
        let generator: [UInt32] = [0x3b6a_57b2, 0x2650_8e6d, 0x1ea1_19fa, 0x3d42_33dd, 0x2a14_62b3]
        var sum: UInt32 = 1
        for value in values {
            let top = sum >> 25
            sum = (sum & 0x1ff_ffff) << 5 ^ UInt32(value)
            for i in 0..<5 where top >> i & 1 == 1 { sum ^= generator[i] }
        }
        return sum
    }
    let expanded = prefix.utf8.map { $0 >> 5 } + [0] + prefix.utf8.map { $0 & 31 }
    let sum = polymod(expanded + groups + [UInt8](repeating: 0, count: 6)) ^ 1
    let checksum = (0..<6).map { UInt8(sum >> (5 * (5 - $0)) & 31) }
    return prefix + "1" + String((groups + checksum).map { alphabet[Int($0)] })
}
