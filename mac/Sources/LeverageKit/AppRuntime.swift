import Foundation

// What the app's screens depend on to start the server and the helper and to
// keep the owner's session. LeverageAppServices implements these on the Mac;
// tests use LeverageTestSupport's FakeAppRuntime; and where the services are
// not built, UnavailableRuntime reports every service as not started.

/// Where the server on this Mac stands (plan PK-2, PK-3).
public enum ServerState: Equatable, Sendable {
    case notStarted
    /// No `docker` program was found.
    case dockerMissing
    /// Docker Desktop is installed and was asked to start.
    case dockerStarting
    /// Docker Desktop did not start in time; the owner opens it by hand.
    case dockerNotStarting
    /// The API image is not in this Mac's Docker.
    case imageMissing
    case newerWorkspaceSchema
    /// The database is still in Docker, but the support folder lost the
    /// passwords it was made with; nothing was written or started.
    case databasePasswordsMissing
    /// `docker compose up` ran; waiting for the health check.
    case starting
    /// The API answers its health check at this address.
    case running(apiBaseURL: URL)
    /// Anything else, with a line for the log (never shown as is).
    case failed(reason: String)
}

/// Where the helper stands (plan PK-4).
public enum HelperState: Equatable, Sendable {
    case notStarted
    case starting
    case running
    /// It exited with code 3 (its token ended) and is being started again.
    case restarting(attempt: Int)
    /// It failed to start three times in a minute; the owner can try again.
    case stoppedTrying
    /// It was stopped, as when the app quits.
    case stopped
}

/// The helper could not receive a local message because it was not running.
public enum HelperSendError: Error, Equatable, Sendable {
    case notRunning
}

/// Starts the server and reports its state.
public protocol ServerSupervising: AnyObject, Sendable {
    func state() async -> ServerState
    /// Starts what is not running yet and returns the state it reached.
    func start() async -> ServerState
    func pauseForRelease() async
}

extension ServerSupervising {
    public func pauseForRelease() async {}
}

/// Starts, restarts and stops the helper.
public protocol HelperSupervising: AnyObject, Sendable {
    func state() async -> HelperState
    /// Issues the helper's token through `issuer` and starts the helper.
    func start(apiBaseURL: URL, issuer: any HelperTokenIssuing) async -> HelperState
    /// After `stoppedTrying`: starts counting again and starts the helper.
    func tryAgain() async -> HelperState
    /// Sends a local message to the running helper. Throws if no helper is running.
    func send(_ message: LocalHelperMessage) async throws
    /// Asks the helper to stop and waits for it, at most ten seconds.
    func stop() async
}

/// Keeps the owner's session token between launches.
public protocol SessionStoring: AnyObject, Sendable {
    func load() throws -> String?
    func save(_ token: String) throws
    func clear() throws
}

/// A session store that can say when its item was last written: the
/// Keychain's own date on the item, not one the item's bytes carry.
/// `HostedAccountAccess` asks it before it binds a lease an earlier build
/// stored to the hosted session stored beside it.
public protocol SessionWriteDating: SessionStoring {
    /// When the stored session was last written; nil when there is none or
    /// the store cannot say.
    func writtenAt() throws -> Date?
}

/// The one server call the app services make: `issue_helper_token`.
public protocol HelperTokenIssuing: Sendable {
    /// Sends `issue_helper_token` with `name` and `idempotencyKey`. Returns
    /// the token from a `HelperTokenIssued` answer, or nil for a
    /// `HelperTokenIssuedRepeated` answer, which carries none.
    func issueHelperToken(name: String, idempotencyKey: String) async throws -> String?
}

/// One macOS notification about a Needs you item (HM-30): the item's
/// heading and its sentence, with the task's title and the account's name
/// and never an email.
public struct OwnerNotification: Equatable, Sendable {
    /// The Needs you item it is about; a click reports it.
    public let itemID: UUID
    public let title: String
    public let body: String

    public init(itemID: UUID, title: String, body: String) {
        self.itemID = itemID
        self.title = title
        self.body = body
    }
}

/// Tells the owner a Needs you item opened (HM-27 to HM-31). The real one
/// is `UserNotifier`; where none is made (tests, `swift run`, Linux) the app
/// gets `SilentNotifier`.
public protocol Notifying: AnyObject, Sendable {
    /// Asks the system for permission, once the app is signed in (HM-28);
    /// whether it was given.
    func requestPermission() async -> Bool
    /// Whether permission is given now. Asks nothing.
    func isPermitted() async -> Bool
    /// Shows one notification, also while the app is in front (HM-31).
    func post(_ notification: OwnerNotification) async
    /// What a click on a notification does: it is handed the item's id, and
    /// the app opens the Needs you tab. nil removes it.
    func onClick(_ handler: (@Sendable (UUID) -> Void)?)
}

/// Keeps the one number the inbox watcher needs to outlive the app: the
/// highest `inbox.opened` `seq` it announced (HM-29). No secret.
public protocol InboxCursorStoring: AnyObject, Sendable {
    /// The stored number; 0 when none was stored or it cannot be read.
    func load() -> Int
    func save(_ seq: Int) throws
}

/// What the owner chose about first-run setup on this Mac
/// (docs/onboarding/PRD.md). The steps of setup are never stored: the app
/// reads them from the workspace each time.
public enum SetupChoice: String, CaseIterable, Sendable {
    /// Nothing chosen yet: a new installation, or one from before setup existed.
    case notChosen = "not_chosen"
    /// The setup assistant was opened and neither finished nor left.
    case started
    /// The owner left the setup assistant; the setup checklist takes over.
    case skipped
    /// Setup is over: finished, or hidden by the owner.
    case finished
}

/// Keeps the owner's setup choice so that it outlives the app. No secret.
public protocol SetupProgressStoring: AnyObject, Sendable {
    /// The stored choice; `.notChosen` when none was stored or it cannot be read.
    func load() -> SetupChoice
    func save(_ choice: SetupChoice) throws
}

/// The services the app runs with.
public protocol AppRuntime: Sendable {
    var hostedAccount: HostedAccountAccess? { get }
    var releaseGate: ReleaseGate? { get }
    var server: any ServerSupervising { get }
    var helper: any HelperSupervising { get }
    var sessions: any SessionStoring { get }
    var notifier: any Notifying { get }
    var inboxCursor: any InboxCursorStoring { get }
    var setupProgress: any SetupProgressStoring { get }
    /// The subscription's state on this Mac (FR-023).
    var subscriptionStore: any SubscriptionStoring { get }
    /// The last plan list the service answered with, kept on this Mac.
    var subscriptionPlansStore: any SubscriptionPlansStoring { get }
    /// What answers "what is this owner's subscription?" (FR-021).
    var subscriptionService: any SubscriptionServiceClient { get }
    /// The hosting service's control API with the Mac's hosted session, which
    /// the Live app card reads a task's app through (FR-181); nil where there
    /// is no hosted session or no control host.
    var hosting: (any HostingAPI)? { get }
}

extension AppRuntime {
    public var hostedAccount: HostedAccountAccess? { nil }
    public var releaseGate: ReleaseGate? { nil }

    /// A runtime that names no notifier posts nothing.
    public var notifier: any Notifying { SilentNotifier.shared }
    /// A runtime that names no cursor store keeps the cursor in memory.
    public var inboxCursor: any InboxCursorStoring { InMemoryInboxCursor.shared }
    /// A runtime that names no setup store keeps the choice in memory.
    public var setupProgress: any SetupProgressStoring { InMemorySetupProgress.shared }
    /// A runtime that names no subscription store keeps the state in memory.
    public var subscriptionStore: any SubscriptionStoring { InMemorySubscriptionStore.shared }
    /// A runtime that names no plans store keeps the list in memory.
    public var subscriptionPlansStore: any SubscriptionPlansStoring { InMemorySubscriptionPlansStore.shared }
    /// A runtime that names no subscription service has no subscription.
    public var subscriptionService: any SubscriptionServiceClient { NoSubscriptionService() }
    /// A runtime that names no hosting service reads no live app.
    public var hosting: (any HostingAPI)? { nil }
}

/// The notifier that posts nothing. Permission is never given, so the app's
/// own line says notifications are off (HM-28).
public final class SilentNotifier: Notifying {
    public static let shared = SilentNotifier()

    public init() {}

    public func requestPermission() async -> Bool { false }
    public func isPermitted() async -> Bool { false }
    public func post(_ notification: OwnerNotification) async {}
    public func onClick(_ handler: (@Sendable (UUID) -> Void)?) {}
}

/// A cursor kept in memory: gone when the app quits.
public final class InMemoryInboxCursor: InboxCursorStoring, @unchecked Sendable {
    public static let shared = InMemoryInboxCursor()

    private let lock = NSLock()
    private var stored = 0

    public init() {}

    public func load() -> Int { lock.withLock { stored } }
    public func save(_ seq: Int) throws { lock.withLock { stored = seq } }
}

/// A setup choice kept in memory: gone when the app quits.
public final class InMemorySetupProgress: SetupProgressStoring, @unchecked Sendable {
    public static let shared = InMemorySetupProgress()

    private let lock = NSLock()
    private var stored = SetupChoice.notChosen

    public init() {}

    public func load() -> SetupChoice { lock.withLock { stored } }
    public func save(_ choice: SetupChoice) throws { lock.withLock { stored = choice } }
}

/// The runtime where the services are not built: every service reports
/// that it is not started, and no session is kept.
public struct UnavailableRuntime: AppRuntime {
    public init() {}

    public let server: any ServerSupervising = UnavailableServer()
    public let helper: any HelperSupervising = UnavailableHelper()
    public let sessions: any SessionStoring = NoSessionStore()
    public let notifier: any Notifying = SilentNotifier()
    public let inboxCursor: any InboxCursorStoring = InMemoryInboxCursor()
    public let setupProgress: any SetupProgressStoring = InMemorySetupProgress()
}

private final class UnavailableServer: ServerSupervising {
    func state() async -> ServerState { .notStarted }
    func start() async -> ServerState { .notStarted }
}

private final class UnavailableHelper: HelperSupervising {
    func state() async -> HelperState { .notStarted }
    func start(apiBaseURL: URL, issuer: any HelperTokenIssuing) async -> HelperState { .notStarted }
    func tryAgain() async -> HelperState { .notStarted }
    func send(_ message: LocalHelperMessage) async throws { throw HelperSendError.notRunning }
    func stop() async {}
}

private final class NoSessionStore: SessionStoring {
    func load() throws -> String? { nil }
    func save(_ token: String) throws {}
    func clear() throws {}
}
