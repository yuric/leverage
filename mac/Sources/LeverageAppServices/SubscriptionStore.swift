import Foundation
import LeverageKit

public enum SubscriptionStoreError: Error, Equatable, Sendable {
    /// The file could not be written; its path.
    case writeFailed(path: String)
}

/// `SubscriptionStoring` on one small JSON file in the support folder, mode
/// 0600: the subscription's state as this Mac last learned it (FR-023). It
/// is kept outside the event log. Of the payment method it holds only the
/// summary of FR-016 (its kind, and for a card its brand, last four digits
/// and expiry date), and it holds no secret. A new store on the same folder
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

    /// The stored snapshot; `.none` when the file is missing or cannot be read
    /// as a snapshot.
    public func load() -> SubscriptionSnapshot {
        lock.withLock {
            guard let data = FileManager.default.contents(atPath: file.path),
                  let snapshot = try? JSONDecoder.subscription.decode(SubscriptionSnapshot.self, from: data)
            else { return .none }
            return snapshot
        }
    }

    /// Writes the snapshot. The file is written beside its place and moved in,
    /// so a failed write keeps the state that was there.
    public func save(_ snapshot: SubscriptionSnapshot) throws {
        try lock.withLock {
            do {
                try FileManager.default.createDirectory(
                    at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try JSONEncoder.subscription.encode(snapshot).write(to: file, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            } catch {
                throw SubscriptionStoreError.writeFailed(path: file.path)
            }
        }
    }
}

/// `SubscriptionPlansStoring` on one small JSON file beside
/// `subscription.json`, mode 0600: the plan list the subscription service
/// last answered with, written in the service's own shape. It holds nothing
/// private, and it is kept outside the event log.
public final class SubscriptionPlansStore: SubscriptionPlansStoring, @unchecked Sendable {
    public static let fileName = "subscription-plans.json"

    private struct Document: Codable { let plans: [SubscriptionPlanDetails] }

    private let folder: URL
    private let file: URL
    private let lock = NSLock()

    /// `folder` is the support folder the file is kept in.
    public init(folder: URL) {
        self.folder = folder
        file = folder.appendingPathComponent(Self.fileName)
    }

    /// The stored list; nil when the file is missing or cannot be read.
    public func load() -> [SubscriptionPlanDetails]? {
        lock.withLock {
            guard let data = FileManager.default.contents(atPath: file.path),
                  let document = try? JSONDecoder().decode(Document.self, from: data)
            else { return nil }
            return document.plans
        }
    }

    /// Writes the list beside its place and moves it in, so a failed write
    /// keeps the list that was there.
    public func save(_ plans: [SubscriptionPlanDetails]) throws {
        try lock.withLock {
            do {
                try FileManager.default.createDirectory(
                    at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                try encoder.encode(Document(plans: plans)).write(to: file, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            } catch {
                throw SubscriptionStoreError.writeFailed(path: file.path)
            }
        }
    }
}
