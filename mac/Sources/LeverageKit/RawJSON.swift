import Foundation

/// A request body sent as these exact bytes rather than encoded again:
/// what must reach the server byte for byte, as a deploy receipt does
/// (FR-178).
public protocol PreencodedJSONBody: Encodable, Sendable {
    /// The UTF-8 JSON text of the whole body.
    var jsonBody: Data { get }
}

/// Reads the bytes of one member's value out of a JSON object's text,
/// without decoding and encoding it again.
public enum RawJSON {
    /// The exact bytes of the value of the top-level member `name` of the
    /// JSON object `data`; nil when `data` is not one object, has no such
    /// member, or has it more than once.
    public static func member(_ name: String, in data: Data) -> Data? {
        var scanner = Scanner(bytes: [UInt8](data))
        return scanner.member(name)
    }

    private struct Scanner {
        let bytes: [UInt8]
        var index = 0

        init(bytes: [UInt8]) { self.bytes = bytes }

        mutating func member(_ name: String) -> Data? {
            skipSpace()
            guard take(0x7B) else { return nil }  // {
            var found: Data?
            skipSpace()
            if take(0x7D) { return finished() ? found : nil }
            while true {
                skipSpace()
                guard let key = string() else { return nil }
                skipSpace()
                guard take(0x3A) else { return nil }  // :
                skipSpace()
                let start = index
                guard value() else { return nil }
                if key == name {
                    guard found == nil else { return nil }
                    found = Data(bytes[start..<index])
                }
                skipSpace()
                if take(0x2C) { continue }  // ,
                guard take(0x7D) else { return nil }  // }
                return finished() ? found : nil
            }
        }

        private mutating func finished() -> Bool {
            skipSpace()
            return index == bytes.count
        }

        private mutating func take(_ byte: UInt8) -> Bool {
            guard index < bytes.count, bytes[index] == byte else { return false }
            index += 1
            return true
        }

        private mutating func skipSpace() {
            while index < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[index]) { index += 1 }
        }

        /// A string, decoded, for comparing a key.
        private mutating func string() -> String? {
            let start = index
            guard skipString() else { return nil }
            return try? JSONDecoder().decode(String.self, from: Data(bytes[start..<index]))
        }

        private mutating func skipString() -> Bool {
            guard take(0x22) else { return false }
            while index < bytes.count {
                let byte = bytes[index]
                index += 1
                if byte == 0x22 { return true }
                if byte == 0x5C {
                    guard index < bytes.count else { return false }
                    index += 1
                } else if byte < 0x20 {
                    return false
                }
            }
            return false
        }

        /// Skips one value; false when it is not well formed.
        private mutating func value() -> Bool {
            guard index < bytes.count else { return false }
            switch bytes[index] {
            case 0x22: return skipString()
            case 0x7B, 0x5B: return skipContainer()
            default:
                let start = index
                while index < bytes.count, ![0x2C, 0x7D, 0x5D, 0x20, 0x09, 0x0A, 0x0D].contains(bytes[index]) {
                    index += 1
                }
                guard index > start else { return false }
                // A number, true, false or null: checked by decoding it.
                return (try? JSONDecoder().decode(JSONValue.self, from: Data(bytes[start..<index]))) != nil
            }
        }

        private mutating func skipContainer() -> Bool {
            var depth = 0
            while index < bytes.count {
                let byte = bytes[index]
                if byte == 0x22 {
                    guard skipString() else { return false }
                    continue
                }
                index += 1
                if byte == 0x7B || byte == 0x5B { depth += 1 }
                if byte == 0x7D || byte == 0x5D {
                    depth -= 1
                    if depth == 0 { return true }
                }
            }
            return false
        }
    }
}
