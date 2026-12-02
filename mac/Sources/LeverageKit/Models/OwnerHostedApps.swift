import Foundation

/// `SetAppShareRequest`: Share on (true) makes a public link; Share off
/// (false) makes the app private to its owner again (FR-187, HA-14).
public struct SetAppShareRequest: Codable, Equatable, Sendable {
    public let shared: Bool

    public init(shared: Bool) {
        self.shared = shared
    }
}
