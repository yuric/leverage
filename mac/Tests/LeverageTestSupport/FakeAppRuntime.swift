import Foundation
import LeverageKit

/// An in-memory `AppRuntime` for the app's view model tests: the test sets
/// the states the services answer with and reads back what was asked of
/// them. It starts no process and touches no Keychain. Tests only:
/// LeverageApp may not import LeverageTestSupport.
public final class FakeAppRuntime: AppRuntime, @unchecked Sendable {
    public let fakeServer = FakeServer()
    public let fakeHelper = FakeHelper()
    public let fakeSessions = FakeSessionStore()
    public let fakeNotifier = FakeNotifier()
    public let fakeInboxCursor = FakeInboxCursorStore()
    public let fakeSetupProgress = FakeSetupProgressStore()
    public let fakeSubscriptionStore = FakeSubscriptionStore()
    public let fakeSubscriptionPlansStore = FakeSubscriptionPlansStore()
    public let fakeSubscriptionService = FakeSubscriptionService()

    public let hostedAccount: HostedAccountAccess?
    public let releaseGate: ReleaseGate?
    /// What the Live app card reads a task's app through; nil, as in a build
    /// with no hosted session, unless a test sets it.
    public var fakeHosting: (any HostingAPI)?
    public init(hostedAccount: HostedAccountAccess? = nil, releaseGate: ReleaseGate? = nil) {
        self.hostedAccount = hostedAccount
        self.releaseGate = releaseGate
    }

    public var server: any ServerSupervising { fakeServer }
    public var helper: any HelperSupervising { fakeHelper }
    public var sessions: any SessionStoring { fakeSessions }
    public var notifier: any Notifying { fakeNotifier }
    public var inboxCursor: any InboxCursorStoring { fakeInboxCursor }
    public var setupProgress: any SetupProgressStoring { fakeSetupProgress }
    public var subscriptionStore: any SubscriptionStoring { fakeSubscriptionStore }
    public var subscriptionPlansStore: any SubscriptionPlansStoring { fakeSubscriptionPlansStore }
    public var subscriptionService: any SubscriptionServiceClient { realSubscriptionService ?? fakeSubscriptionService }
    /// When set, the subscription service the app is given instead of the fake.
    public var realSubscriptionService: (any SubscriptionServiceClient)?
    public var hosting: (any HostingAPI)? { fakeHosting }
}

/// A value shared between the test and the code under test, behind a lock.
public final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    public init(_ value: Value) { stored = value }

    public var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }

    public func update<Result>(_ change: (inout Value) -> Result) -> Result {
        lock.withLock { change(&stored) }
    }
}

public final class FakeServer: ServerSupervising, @unchecked Sendable {
    /// What `state()` answers.
    public let current = Locked(ServerState.notStarted)
    /// What `start()` moves to and answers.
    public let afterStart = Locked(ServerState.running(apiBaseURL: URL(string: "http://127.0.0.1:47130")!))
    public let startCount = Locked(0)
    /// How many times a release decision stopped the API and sweep.
    public let releasePauses = Locked(0)

    public init() {}

    public func state() async -> ServerState { current.value }

    public func pauseForRelease() async {
        releasePauses.update { $0 += 1 }
        current.value = .notStarted
    }

    public func start() async -> ServerState {
        startCount.update { $0 += 1 }
        current.value = afterStart.value
        return current.value
    }
}

public final class FakeHelper: HelperSupervising, @unchecked Sendable {
    public let current = Locked(HelperState.notStarted)
    public let afterStart = Locked(HelperState.running)
    /// The addresses `start` was called with, in order.
    public let starts = Locked<[URL]>([])
    public let tryAgainCount = Locked(0)
    public let stopCount = Locked(0)
    /// The next stop waits for this stream to finish.
    public let nextStopGate = Locked<AsyncStream<Void>?>(nil)
    /// The helper messages sent so far, including any whose send failed.
    public let messages = Locked<[LocalHelperMessage]>([])
    /// When set, every send throws this error.
    public let sendFailure = Locked<(any Error)?>(nil)

    public init() {}

    public func state() async -> HelperState { current.value }

    public func start(apiBaseURL: URL, issuer: any HelperTokenIssuing) async -> HelperState {
        starts.update { $0.append(apiBaseURL) }
        current.value = afterStart.value
        return current.value
    }

    public func tryAgain() async -> HelperState {
        tryAgainCount.update { $0 += 1 }
        current.value = afterStart.value
        return current.value
    }

    public func stop() async {
        stopCount.update { $0 += 1 }
        let gate = nextStopGate.update { gate in
            defer { gate = nil }
            return gate
        }
        if let gate { for await _ in gate {} }
        current.value = .stopped
    }

    public func send(_ message: LocalHelperMessage) async throws {
        messages.update { $0.append(message) }
        if let error = sendFailure.value { throw error }
    }
}

/// `SessionStoring` in memory, for tests.
public final class FakeSessionStore: SessionWriteDating, @unchecked Sendable {
    public let token = Locked<String?>(nil)
    /// When the Keychain would say the item was last written; a test sets
    /// it, as nothing here keeps time. Nil is a store that cannot say.
    public let written = Locked<Date?>(nil)
    /// Runs before every call, with its name: `load`, `save` or `clear`.
    public let onAccess = Locked<(@Sendable (String) -> Void)?>(nil)
    /// When set, every call throws it.
    public let failure = Locked<(any Error)?>(nil)
    /// How many of the next reads throw, as a Keychain that fails a moment does.
    public let failLoads = Locked(0)
    /// When set, `save` alone throws it, as a Keychain whose writes fail.
    public let saveFailure = Locked<(any Error)?>(nil)
    /// When set, `clear` alone throws it, as a Keychain that keeps the item.
    public let clearFailure = Locked<(any Error)?>(nil)

    public init() {}

    public func writtenAt() throws -> Date? {
        if let error = failure.value { throw error }
        return token.value == nil ? nil : written.value
    }

    public func load() throws -> String? {
        onAccess.value?("load")
        if let error = failure.value { throw error }
        let fails = failLoads.update { count -> Bool in
            guard count > 0 else { return false }
            count -= 1
            return true
        }
        if fails { throw CocoaError(.fileReadUnknown) }
        return token.value
    }

    public func save(_ token: String) throws {
        onAccess.value?("save")
        if let error = failure.value ?? saveFailure.value { throw error }
        self.token.value = token
    }

    public func clear() throws {
        onAccess.value?("clear")
        if let error = failure.value ?? clearFailure.value { throw error }
        token.value = nil
    }
}
