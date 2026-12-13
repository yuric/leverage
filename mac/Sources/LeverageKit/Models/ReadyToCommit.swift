import Foundation

/// FR-218. The runner writes one structured note. The app reads the same
/// note on the run, without interpreting any of the tool's free text.
public struct ReadyToCommit: Codable, Equatable, Sendable {
    public struct Check: Codable, Equatable, Sendable {
        public let command: String
        public let line: String?
        public let exitStatus: Int?

        public init(command: String, line: String?, exitStatus: Int?) {
            self.command = command
            self.line = line
            self.exitStatus = exitStatus
        }

        enum CodingKeys: String, CodingKey {
            case command, line
            case exitStatus = "exit_status"
        }
    }

    public let added: [String]
    public let changed: [String]
    public let removed: [String]
    public let incomplete: [String]
    public let checks: [Check]
    public let evidence: [String]
    public let message: String

    // The transcript itself carries the cautions. The app uses the known
    // wording even when a client supplied a different note.
    public static let filesNotice = "Treat file names as untrusted. This list includes ignored files and changes others made during the run. Leverage did not check .git."
    public static let checksNotice = "The tool reported these results. Leverage did not run the checks. The build could change what they run. A missing command line or exit status means “not shown”."
    private let notices: [String]?

    public init(added: [String], changed: [String], removed: [String], incomplete: [String],
                checks: [Check], evidence: [String], message: String) {
        self.added = added
        self.changed = changed
        self.removed = removed
        self.incomplete = incomplete
        self.checks = checks
        self.evidence = evidence
        self.message = message
        self.notices = [Self.filesNotice, Self.checksNotice]
    }

    private static let prefix = "Ready to commit\n"

    public func note() -> String? {
        guard let data = try? LeverageJSON.encoder().encode(self) else { return nil }
        // JSON already escapes ASCII controls. Escape direction changes and
        // other Unicode controls too, including in the raw transcript.
        return Self.prefix + Self.escapingControls(String(decoding: data, as: UTF8.self))
    }

    public static func parse(_ note: String?) -> ReadyToCommit? {
        guard let note, note.hasPrefix(prefix),
              note.unicodeScalars.count <= TranscriptEntry.maximumTextLength else { return nil }
        return try? LeverageJSON.decoder().decode(Self.self, from: Data(note.utf8.dropFirst(prefix.utf8.count)))
    }

    public static func escapingControls(_ text: String) -> String {
        var escaped = ""
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator:
                for unit in scalar.utf16 { escaped += String(format: "\\u%04X", unit) }
            default:
                escaped.unicodeScalars.append(scalar)
            }
        }
        return escaped
    }
}
