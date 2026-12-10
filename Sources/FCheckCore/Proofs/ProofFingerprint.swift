public import SwiftSyntax

/// Deterministic, trivia-insensitive fingerprints for Swift declarations and formal SMT-LIB2 specs.
///
/// Uses pure-Swift FIPS 180-4 SHA-256 so fingerprints are identical across macOS and Linux with
/// zero external crypto dependencies and zero unsafe pointers.
public enum ProofFingerprint {
    /// Normalizes a Swift declaration by hashing its syntax token stream without comments,
    /// whitespace trivia, or `@Proof(...)` citation attributes. Reformatting, editing comments,
    /// or updating a `@Proof` note keeps the fingerprint unchanged; any edit to code tokens or
    /// `@Spec`/`@Invariant` contracts changes it.
    public static func declaration(_ decl: DeclSyntax) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(512)
        let skipped = proofAttributeTokenIDs(in: decl)
        for token in decl.tokens(viewMode: .sourceAccurate) where !skipped.contains(token.id) {
            bytes.append(contentsOf: token.text.utf8)
            bytes.append(0)
        }
        return sha256Hex(bytes)
    }

    private static func proofAttributeTokenIDs(in decl: DeclSyntax) -> Set<SyntaxIdentifier> {
        guard let attributed = decl.asProtocol((any WithAttributesSyntax).self) else { return [] }
        var ids: Set<SyntaxIdentifier> = []
        for element in attributed.attributes {
            guard case .attribute(let attr) = element,
                isProofAttribute(attr)
            else { continue }
            for token in attr.tokens(viewMode: .sourceAccurate) {
                ids.insert(token.id)
            }
        }
        return ids
    }

    static func isProofAttribute(_ attr: AttributeSyntax) -> Bool {
        let name = attr.attributeName.trimmedDescription
        return name == "Proof" || name.hasSuffix(".Proof")
    }

    /// Normalizes SMT-LIB2 text by stripping `;` line comments and collapsing runs of whitespace
    /// outside string literals, then returns its SHA-256 hex digest.
    public static func smt2(_ text: String) -> String {
        let normalized = normalizeSMT2(text)
        return sha256Hex([UInt8](normalized.utf8))
    }

    static func normalizeSMT2(_ text: String) -> String {
        var out: [Character] = []
        out.reserveCapacity(text.count)
        var inString = false
        var inComment = false
        var lastWasSpace = true
        for ch in text {
            if inComment {
                if ch == "\n" || ch == "\r" {
                    inComment = false
                    if !lastWasSpace {
                        out.append(" ")
                        lastWasSpace = true
                    }
                }
                continue
            }
            if inString {
                out.append(ch)
                if ch == "\"" { inString = false }
                lastWasSpace = false
                continue
            }
            if ch == ";" {
                inComment = true
                continue
            }
            if ch == "\"" {
                inString = true
                out.append(ch)
                lastWasSpace = false
                continue
            }
            if ch == " " || ch == "\t" || ch == "\n" || ch == "\r" {
                if !lastWasSpace {
                    out.append(" ")
                    lastWasSpace = true
                }
            } else {
                if ch == ")" && lastWasSpace && !out.isEmpty && out.last == " " {
                    out.removeLast()
                }
                out.append(ch)
                lastWasSpace = (ch == "(")
            }
        }
        if out.last == " " { out.removeLast() }
        return String(out)
    }

    /// Pure-Swift FIPS 180-4 SHA-256 returning 64 lowercase hex characters.
    public static func sha256Hex(_ message: [UInt8]) -> String {
        let k: [UInt32] = [
            0x428a_2f98, 0x7137_4491, 0xb5c0_fbcf, 0xe9b5_dba5, 0x3956_c25b, 0x59f1_11f1, 0x923f_82a4, 0xab1c_5ed5,
            0xd807_aa98, 0x1283_5b01, 0x2431_85be, 0x550c_7dc3, 0x72be_5d74, 0x80de_b1fe, 0x9bdc_06a7, 0xc19b_f174,
            0xe49b_69c1, 0xefbe_4786, 0x0fc1_9dc6, 0x240c_a1cc, 0x2de9_2c6f, 0x4a74_84aa, 0x5cb0_a9dc, 0x76f9_88da,
            0x983e_5152, 0xa831_c66d, 0xb003_27c8, 0xbf59_7fc7, 0xc6e0_0bf3, 0xd5a7_9147, 0x06ca_6351, 0x1429_2967,
            0x27b7_0a85, 0x2e1b_2138, 0x4d2c_6dfc, 0x5338_0d13, 0x650a_7354, 0x766a_0abb, 0x81c2_c92e, 0x9272_2c85,
            0xa2bf_e8a1, 0xa81a_664b, 0xc24b_8b70, 0xc76c_51a3, 0xd192_e819, 0xd699_0624, 0xf40e_3585, 0x106a_a070,
            0x19a4_c116, 0x1e37_6c08, 0x2748_774c, 0x34b0_bcb5, 0x391c_0cb3, 0x4ed8_aa4a, 0x5b9c_ca4f, 0x682e_6ff3,
            0x748f_82ee, 0x78a5_636f, 0x84c8_7814, 0x8cc7_0208, 0x90be_fffa, 0xa450_6ceb, 0xbef9_a3f7, 0xc671_78f2,
        ]
        var h: [UInt32] = [
            0x6a09_e667, 0xbb67_ae85, 0x3c6e_f372, 0xa54f_f53a,
            0x510e_527f, 0x9b05_688c, 0x1f83_d9ab, 0x5be0_cd19,
        ]
        var padded = message
        let bitLen = UInt64(message.count) &* 8
        padded.append(0x80)
        while (padded.count % 64) != 56 { padded.append(0) }
        for shift in stride(from: 56, through: 0, by: -8) {
            padded.append(UInt8(truncatingIfNeeded: bitLen >> shift))
        }
        var w = [UInt32](repeating: 0, count: 64)
        for chunkStart in stride(from: 0, to: padded.count, by: 64) {
            for i in 0..<16 {
                let j = chunkStart + i * 4
                w[i] =
                    (UInt32(padded[j]) << 24)
                    | (UInt32(padded[j + 1]) << 16)
                    | (UInt32(padded[j + 2]) << 8)
                    | UInt32(padded[j + 3])
            }
            for i in 16..<64 {
                let s0 = ror(w[i - 15], 7) ^ ror(w[i - 15], 18) ^ (w[i - 15] >> 3)
                let s1 = ror(w[i - 2], 17) ^ ror(w[i - 2], 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }
            var a = h[0]
            var b = h[1]
            var c = h[2]
            var d = h[3]
            var e = h[4]
            var f = h[5]
            var g = h[6]
            var hh = h[7]
            for i in 0..<64 {
                let s1 = ror(e, 6) ^ ror(e, 11) ^ ror(e, 25)
                let ch = (e & f) ^ ((~e) & g)
                let temp1 = hh &+ s1 &+ ch &+ k[i] &+ w[i]
                let s0 = ror(a, 2) ^ ror(a, 13) ^ ror(a, 22)
                let maj = (a & b) ^ (a & c) ^ (b & c)
                let temp2 = s0 &+ maj
                hh = g
                g = f
                f = e
                e = d &+ temp1
                d = c
                c = b
                b = a
                a = temp1 &+ temp2
            }
            h[0] &+= a
            h[1] &+= b
            h[2] &+= c
            h[3] &+= d
            h[4] &+= e
            h[5] &+= f
            h[6] &+= g
            h[7] &+= hh
        }
        let digits: [UInt8] = Array("0123456789abcdef".utf8)
        var hex: [UInt8] = []
        hex.reserveCapacity(64)
        for word in h {
            for shift in stride(from: 28, through: 0, by: -4) {
                hex.append(digits[Int((word >> shift) & 0xF)])
            }
        }
        return String(decoding: hex, as: UTF8.self)
    }

    private static func ror(_ x: UInt32, _ n: UInt32) -> UInt32 {
        (x >> n) | (x << (32 - n))
    }
}
