import Foundation
import LeverageKit

/// Writes a `WorkspaceExport` as a new private folder holding `workspace.json`
/// (the contract's own shape) and `workspace.md` (a readable copy). The folder
/// is built beside its final place and moved into it, so a failed export
/// leaves no half-written folder.
enum WorkspaceExportWriter {
    static let jsonName = "workspace.json"
    static let markdownName = "workspace.md"

    /// The folder's name, e.g. `Leverage export 2026-11-30 1405`.
    static func folderName(at date: Date, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HHmm"
        return "Leverage export \(formatter.string(from: date))"
    }

    static func jsonData(_ export: WorkspaceExport) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(export) + Data("\n".utf8)
    }

    /// Writes the export into a new folder of `parent` and returns the folder.
    @discardableResult
    static func write(
        _ export: WorkspaceExport, into parent: URL, at date: Date, timeZone: TimeZone = .current,
        fileManager: FileManager = .default
    ) throws -> URL {
        let json = try jsonData(export)
        let markdown = Data(WorkspaceExportMarkdown.render(export).utf8)

        let staging = parent.appending(path: ".Leverage export \(UUID().uuidString).partial", directoryHint: .isDirectory)
        try fileManager.createDirectory(
            at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: staging.path)
            for (name, data) in [(jsonName, json), (markdownName, markdown)] {
                let file = staging.appending(path: name)
                try data.write(to: file, options: .atomic)
                try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            }
            let base = folderName(at: date, timeZone: timeZone)
            var attempt = 1
            while true {
                let name = attempt == 1 ? base : "\(base) \(attempt)"
                let final = parent.appending(path: name, directoryHint: .isDirectory)
                if !fileManager.fileExists(atPath: final.path) {
                    do {
                        try fileManager.moveItem(at: staging, to: final)
                        return final
                    } catch where fileManager.fileExists(atPath: final.path) {
                        // Taken since the check: try the next name.
                    }
                }
                attempt += 1
            }
        } catch {
            try? fileManager.removeItem(at: staging)
            throw error
        }
    }
}
