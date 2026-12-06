import Foundation

/// `SetAppShareRequest`: Share on (true) makes a public link; Share off
/// (false) makes the app private to its owner again (FR-187, HA-14).
public struct SetAppShareRequest: Codable, Equatable, Sendable {
    public let shared: Bool
    /// The revision of the Live app card the owner clicked, or nil.
    public let liveAppRevision: Int?

    public init(shared: Bool, liveAppRevision: Int? = nil) {
        self.shared = shared
        self.liveAppRevision = liveAppRevision
    }

    enum CodingKeys: String, CodingKey {
        case shared
        case liveAppRevision = "live_app_revision"
    }
}

/// `RenameAppRequest`: the prefix of a live app's new name, which the
/// hosting service completes with a hyphen and four random lowercase letters
/// and digits (FR-205, HA-28).
public struct RenameAppRequest: Codable, Equatable, Sendable {
    public let prefix: String
    /// The revision of the Live app card the owner clicked, or nil.
    public let liveAppRevision: Int?

    public init(prefix: String, liveAppRevision: Int? = nil) {
        self.prefix = prefix
        self.liveAppRevision = liveAppRevision
    }

    enum CodingKeys: String, CodingKey {
        case prefix
        case liveAppRevision = "live_app_revision"
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(prefix, forKey: .prefix)
        try container.encodeIfPresent(liveAppRevision, forKey: .liveAppRevision)
    }
}

/// The body of a Live app card command with no other field (`retry_snapshot`,
/// `retry_build`, `retry_deploy`, `waive_action`, `remove_app`,
/// `read_app_name`): the
/// revision of the card the owner clicked, so the server refuses the click
/// once the deploy has an event since (FR-176, FR-181, FR-187). The
/// contract's `BoundChoiceRequest` without its binding, which a command that
/// answers a Needs you item sends through `InboxSolutionCommand`.
public struct LiveAppCommandRequest: Encodable, Equatable, Sendable {
    public let liveAppRevision: Int?

    public init(liveAppRevision: Int?) {
        self.liveAppRevision = liveAppRevision
    }

    enum CodingKeys: String, CodingKey {
        case liveAppRevision = "live_app_revision"
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(liveAppRevision, forKey: .liveAppRevision)
    }
}
