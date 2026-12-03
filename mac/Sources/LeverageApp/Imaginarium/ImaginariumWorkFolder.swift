import Foundation
import LeverageKit

/// Where a gallery task builds (FR-038; the owner's answer of 2026-12-03):
/// a new folder per task, `~/Leverage/Imaginarium/<task id>`, which the app
/// makes on this Mac and sets as the task's work reference when the task is
/// sent to Ready. The reference is written from `~`, so that it names no
/// home folder in the task, the log or an export, and the runner reads it
/// as it reads any `~` reference.
enum ImaginariumWorkFolder {
    /// The folders under the home folder that hold every gallery task's.
    static let parent = ["Leverage", "Imaginarium"]

    static func reference(for taskID: UUID) -> String {
        "~/" + (parent + [taskID.contractString]).joined(separator: "/")
    }

    /// Makes the task's folder under `home` if it is not there yet.
    /// Returns the folder.
    @discardableResult
    static func make(for taskID: UUID, home: URL) throws -> URL {
        let folder = (parent + [taskID.contractString]).reduce(home) { $0.appendingPathComponent($1, isDirectory: true) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
}
