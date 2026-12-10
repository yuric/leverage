import Foundation

/// Compares installed provider CLI versions against `readers.json` tested
/// versions (ADR 0018).
public enum ToolVersionGate {
    private struct ParsedVersion {
        let components: [Int]
        let normalized: String
    }

    /// True when `version` and at least one entry in `testedVersions` contain a
    /// dotted numeric version with the same component count and major version,
    /// and `version >= tested` lexicographically by integer component.
    public static func accepts(_ version: String, testedVersions: [String]) -> Bool {
        guard let candidate = parse(version) else { return false }
        return testedVersions.contains { tested in
            guard let minimum = parse(tested) else { return false }
            return candidate.components.count == minimum.components.count
                && candidate.components[0] == minimum.components[0]
                && !candidate.components.lexicographicallyPrecedes(minimum.components)
        }
    }

    /// Extract the first valid dotted numeric version run from printed tool
    /// output (for example `"codex-cli 0.169.0"` -> `"0.169.0"`).
    public static func versionNumber(in text: String) -> String? {
        parse(text)?.normalized
    }

    private static func parse(_ text: String) -> ParsedVersion? {
        let bytes = Array(text.utf8)
        guard let start = bytes.firstIndex(where: isDigit) else { return nil }
        if start > 0 {
            let prev = bytes[start - 1]
            if prev == UInt8(ascii: ".") { return nil }
            if prev == UInt8(ascii: "-"), start == 1 || isWhitespace(bytes[start - 2]) {
                return nil
            }
        }
        var end = start
        while end < bytes.count, isDigit(bytes[end]) || bytes[end] == UInt8(ascii: ".") {
            end += 1
        }
        let slice = String(decoding: bytes[start..<end], as: UTF8.self)
        let parts = slice.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2, !parts.contains(where: \.isEmpty) else { return nil }
        var components: [Int] = []
        components.reserveCapacity(parts.count)
        for part in parts {
            guard let value = Int(part), value >= 0 else { return nil }
            components.append(value)
        }
        return ParsedVersion(components: components, normalized: slice)
    }

    private static func isDigit(_ byte: UInt8) -> Bool {
        (48...57).contains(byte)
    }

    private static func isWhitespace(_ byte: UInt8) -> Bool {
        byte == 32 || byte == 9 || byte == 10 || byte == 13
    }
}
