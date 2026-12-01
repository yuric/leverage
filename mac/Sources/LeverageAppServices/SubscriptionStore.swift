import Foundation
import LeverageKit

public enum SubscriptionStoreError: Error, Equatable, Sendable {
    /// The file could not be written; its path.
    case writeFailed(path: String)
}

/// `SubscriptionStoring` on one small JSON file in the support folder, mode
/// 0600: the subscription's state as this Mac last learned it (FR-023). It
/// is kept outside the event log. It holds no card detail, which the app
/// never receives (FR-016), and no secret. A new store on the same folder
/// reads what the last one wrote, so the account row shows the plan at once
/// when the app opens.
public final class SubscriptionStore: SubscriptionStoring, @unchecked Sendable {
    public static let fileName = "subscription.json"

    private let folder: URL
    private let file: URL
    /// Serializes this store's writes; the file itself is replaced whole.
    private let lock = NSLock()

    /// `folder` is the support folder the file is kept in.
    public init(folder: URL) {
        self.folder = folder
        file = folder.appendingPathComponent(Self.fileName)
    }

    /// The stored state; `.none` when the file is missing or cannot be read
    /// as a state.
    public func load() -> SubscriptionState {
        lock.withLock {
            guard let data = FileManager.default.contents(atPath: file.path),
                  let state = try? JSONDecoder.subscription.decode(SubscriptionState.self, from: data)
            else { return .none }
            return state
        }
    }

    /// Writes the state. The file is written beside its place and moved in,
    /// so a failed write keeps the state that was there.
    public func save(_ state: SubscriptionState) throws {
        try lock.withLock {
            do {
                try FileManager.default.createDirectory(
                    at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try JSONEncoder.subscription.encode(state).write(to: file, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            } catch {
                throw SubscriptionStoreError.writeFailed(path: file.path)
            }
        }
    }
}
