import Foundation
import LeverageKit

/// Local image storage and transport. HostedApps owns the snapshot, the
/// order of approval and grant calls, and the names in pending clean-ups.
protocol HostedImageTool: Sendable {
    func unavailable() async -> BuildUnavailableCause?
    func build(snapshot: URL, dockerfile: String, dockerignore: String, taskID: UUID, scratch: URL) async throws -> String
    func verifyApprovedImage(taskID: UUID, digest: String) throws
    func push(taskID: UUID, digest: String, grant: PushGrant, configParent: URL) async throws -> String
    func listImages(taskID: UUID) async -> [String]?
    func removeImages(tags: [String], taskID: UUID) async -> Bool
}

/// Engine-backed images keep their existing deploy path. The managed store
/// verifies the retained layout before a grant and before giving bytes to crane.
extension HostedImageTool {
    func verifyApprovedImage(taskID: UUID, digest: String) throws {}
}

enum HostedImageError: Error {
    case approvedImageUnavailable
}
