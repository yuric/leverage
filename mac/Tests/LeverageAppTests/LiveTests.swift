import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageApp

/// What `Live` reads from the app bundle, and the runtime it builds from it
/// (plan PK-1, PK-8). Nothing here starts Docker, the helper or a Keychain
/// call: the session store is always the memory one, and the support folder
/// is a temporary one.
@Suite("Live runtime")
struct LiveTests {
    private let bundle = URL(fileURLWithPath: "/Applications/Made Up/Leverage.app", isDirectory: true)
    private let releaseID = "f53ee094-b71d-4216-9dd8-d365d1dc83e5"
    #if LEVERAGE_MANAGED_CANDIDATE
    private static let candidateFolder = "Library/Application Support/Leverage Managed Candidate"
    #endif

    private var resources: URL { bundle.appendingPathComponent("Contents/Resources", isDirectory: true) }
    private var executable: URL { bundle.appendingPathComponent("Contents/MacOS/LeverageApp") }
    private var releaseInfo: [String: String] {
        ["LeverageBuildID": releaseID, LiveSettings.imageTagKey: "release-\(releaseID)-arm64"]
    }

    @Test("the compiled release selects hosted accounts independently of its launch environment")
    func compiledAccountMode() throws {
        guard Live.servicesAreBuilt else { return }
        let folder = try TemporaryFolder(prefix: "leverage-live")
        defer { folder.remove() }
        let settings = LiveSettings(info: releaseInfo, resources: resources, executable: executable)
        let environment = [EnvironmentKeys.supportDir: folder.url.path, EnvironmentKeys.sessionStore: "memory"]
        let runtime = try Live.make(settings: settings, environment: environment, home: folder.url)
        #if LEVERAGE_PUBLIC_RELEASE || LEVERAGE_GUEST_REHEARSAL || LEVERAGE_MANAGED_CANDIDATE
        #expect(runtime.hostedAccount != nil)
        #expect(runtime.releaseGate != nil)
        #else
        #expect(runtime.hostedAccount == nil)
        #expect(runtime.releaseGate == nil)
        #endif
    }

    #if canImport(LeverageAppServices)
    @Test("the compiled runtime decides whether private inputs can open a second support folder")
    @MainActor func privateGuestComposition() async throws {
        let folder = try TemporaryFolder(prefix: "leverage-private-guest")
        defer { folder.remove() }
        let settings = LiveSettings(info: releaseInfo, resources: resources, executable: executable)
        let environment = [EnvironmentKeys.supportDir: folder.url.path, EnvironmentKeys.sessionStore: "memory",
                           "LEVERAGE_PRIVATE_REHEARSAL_INPUTS": folder.url.path, "LEVERAGE_PRIVATE_AX_REQUIRED": "1"]
        #if LEVERAGE_MANAGED_CANDIDATE
        let runtime = try Live.make(settings: settings, environment: environment, home: folder.url)
        #expect(String(reflecting: type(of: runtime.server)) == "LeverageAppServices.ManagedGuestServer")
        #expect(!FileManager.default.fileExists(atPath: folder.path("app.lock").path))
        #elseif LEVERAGE_GUEST_REHEARSAL
        let ordinaryLock = folder.path("app.lock")
        let original = Data("existing ordinary workspace lock".utf8)
        try original.write(to: ordinaryLock)
        let runtime = try Live.make(settings: settings, environment: environment, home: folder.url)
        #expect(try Data(contentsOf: ordinaryLock) == original)
        #expect(FileManager.default.fileExists(atPath: folder.path("private-workspace-rehearsal/app.lock").path))
        let gate = try #require(runtime.releaseGate)
        #expect(await gate.check(offlineDeadline: { nil }) == .allowed)
        let record = try Data(contentsOf: folder.url.appendingPathComponent("private-workspace-rehearsal/fixture-release-status/status.json"))
        let decoded = try #require(JSONSerialization.jsonObject(with: record) as? [String: Any])
        #expect(decoded["build_id"] as? String == RehearsalServer.syntheticBuild)
        #expect(runtime.server is RehearsalServer)
        #expect(await runtime.server.state() == .notStarted)
        #expect(!FileManager.default.fileExists(atPath: folder.url.appendingPathComponent("server/release-status/status.json").path))
        #expect(throws: LiveError.self) { try Live.make(settings: settings, environment: [:], home: folder.url) }
        #else
        let ordinaryEnvironment = [EnvironmentKeys.supportDir: folder.url.path, EnvironmentKeys.sessionStore: "memory"]
        var ordinary: (any AppRuntime)? = try Live.make(settings: settings, environment: ordinaryEnvironment, home: folder.url)
        withExtendedLifetime(ordinary) {
            #expect(throws: LiveError.heldByAnotherCopy(processID: getpid())) {
                _ = try Live.make(settings: settings, environment: environment, home: folder.url)
            }
        }
        #expect(!FileManager.default.fileExists(atPath: folder.path("private-workspace-rehearsal").path))
        ordinary = nil
        let runtime = try Live.make(settings: settings, environment: environment, home: folder.url)
        #if LEVERAGE_PUBLIC_RELEASE
        // The public build runs the signed native workspace, never Docker,
        // in the ordinary support folder.
        #expect(String(reflecting: type(of: runtime.server)) == "LeverageAppServices.ManagedGuestServer")
        #expect(FileManager.default.fileExists(atPath: folder.path("app.lock").path))
        #else
        #expect(String(reflecting: type(of: runtime.server)) == "LeverageAppServices.ServerSupervisor")
        #endif
        #if LEVERAGE_PUBLIC_RELEASE
        #expect(runtime.releaseGate != nil)
        // The Docker beta in this support folder reads server/release-status
        // and refuses every request under another build's record.
        #expect(runtime.releaseGate?.recordFolder.path == folder.url.appendingPathComponent("native-release-status").path)
        #expect(runtime.hostedAccount != nil)
        #else
        #expect(runtime.releaseGate == nil)
        #expect(runtime.hostedAccount == nil)
        #endif
        #expect(await runtime.server.state() == .notStarted)
        #endif
    }
    #endif

    #if LEVERAGE_MANAGED_CANDIDATE && canImport(LeverageAppServices)
    @Test("an installed candidate refuses a support-folder link to a beta workspace")
    func candidateRejectsBetaLink() throws {
        let folder = try TemporaryFolder(prefix: "managed candidate")
        defer { folder.remove() }
        let ordinary = folder.path("Library/Application Support/leverage")
        try FileManager.default.createDirectory(at: ordinary, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let link = folder.path(Self.candidateFolder)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: ordinary)
        let settings = LiveSettings(info: releaseInfo, resources: resources, executable: executable)
        #expect(throws: (any Error).self) { try Live.make(settings: settings, environment: [:], home: folder.url) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: ordinary.path).isEmpty)
    }

    @Test("the staging permit belongs to this build and expires in the guest as well as the Mac")
    @MainActor func installedPermit() async throws {
        let folder = try TemporaryFolder(prefix: "managed permit")
        defer { folder.remove() }
        let manifest = folder.path("manifest")
        let cache = folder.path("cache")
        let expiry = Int(Date().timeIntervalSince1970) + 600
        func write(_ end: Int, build: String) throws {
            let record: [String: Any] = ["format": 1, "revision": 1, "minimum_safe_sequence": 1,
                "staging_expires_at": end, "builds": [["id":build,"version":"candidate","sequence":1,"status":"candidate"]]]
            try JSONSerialization.data(withJSONObject: record).write(to: manifest)
        }
        let gate = ReleaseGate(stagedBuildID: releaseID, folder: cache, manifest: manifest)
        try write(expiry, build: UUID().uuidString.lowercased())
        #expect(await gate.check(offlineDeadline: { nil }) == .unavailable)
        try FileManager.default.removeItem(at: cache)
        try write(expiry, build: releaseID)
        #expect(await gate.check(offlineDeadline: { nil }) == .allowed)
        #expect(gate.deadline == Date(timeIntervalSince1970: Double(expiry)))
        try write(0, build: releaseID)
        #expect(await gate.check(offlineDeadline: { .distantFuture }) == .unavailable)
        let data = try Data(contentsOf: cache.appendingPathComponent("status.json"))
        let record = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(record["permit_until"] as? Double == 0)
    }

    @Test("a Finder launch always uses the candidate workspace and hosted access")
    @MainActor func installedCandidate() async throws {
        let folder = try TemporaryFolder(prefix: "managed candidate")
        defer { folder.remove() }
        let settings = LiveSettings(info: releaseInfo, resources: resources, executable: executable)
        let ordinary = folder.path("Library/Application Support/leverage")
        let runtime = try Live.make(settings: settings, environment: [EnvironmentKeys.supportDir: ordinary.path], home: folder.url)
        #expect(runtime.hostedAccount != nil)
        #expect(runtime.releaseGate != nil)
        #expect(String(reflecting: type(of: runtime.server)) == "LeverageAppServices.ManagedGuestServer")
        #expect(!FileManager.default.fileExists(atPath: ordinary.path))
        #expect(throws: LiveError.heldByAnotherCopy(processID: getpid())) {
            try Live.make(settings: settings, environment: [:], home: folder.url)
        }
    }
    #endif

    /// A subscription file as a public build leaves it: a failed payment and
    /// an owner's note, which stay on this Mac (FR-023).
    @MainActor private func savedSubscription(in folder: URL) throws -> (file: URL, snapshot: SubscriptionSnapshot) {
        var snapshot = SubscriptionSnapshot(.paymentDue(SubscriptionModelTests.declined))
        snapshot.localNotes = [InboxNote(
            id: UUID(), inboxItemID: SubscriptionModel.itemID, text: "Check the company card.",
            createdAt: Date(timeIntervalSince1970: 1_800_000_000))]
        let file = folder.appendingPathComponent("subscription-accounts-v3.json")
        try DiskSnapshotStore.encode(snapshot).write(to: file)
        return (file, snapshot)
    }

    /// A plan list file as a public build leaves it.
    private func savedPlans(in folder: URL) throws -> (file: URL, list: SubscriptionPlanList) {
        let list = SubscriptionPlanList(plans: FakeSubscriptionService.samplePlans)
        let file = folder.appendingPathComponent("subscription-plans.json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(list).write(to: file)
        return (file, list)
    }

    #if !LEVERAGE_PUBLIC_RELEASE && !LEVERAGE_MANAGED_CANDIDATE
    @Test("a build with no subscription service shows no subscription, whatever file a public build left")
    @MainActor func noServiceShowsNoSubscription() throws {
        guard Live.servicesAreBuilt else { return }
        let folder = try TemporaryFolder(prefix: "leverage-live")
        defer { folder.remove() }
        _ = try savedSubscription(in: folder.url)
        let settings = LiveSettings(info: releaseInfo, resources: resources, executable: executable)
        let environment = [EnvironmentKeys.supportDir: folder.url.path, EnvironmentKeys.sessionStore: "memory"]
        let runtime = try Live.make(settings: settings, environment: environment, home: folder.url)
        let model = SubscriptionModel(
            store: runtime.subscriptionStore, plansStore: runtime.subscriptionPlansStore,
            service: runtime.subscriptionService, notifier: FakeNotifier(), account: FakeSubscriptionStore.account)
        #expect(model.state == .none)
        #expect(model.needsYouRow == nil)
        #expect(model.snapshot.localNotes.isEmpty)
    }

    @Test("a build with no subscription service leaves the saved subscription file as it was")
    @MainActor func noServiceLeavesTheFileAlone() async throws {
        guard Live.servicesAreBuilt else { return }
        let folder = try TemporaryFolder(prefix: "leverage-live")
        defer { folder.remove() }
        let (file, _) = try savedSubscription(in: folder.url)
        let before = try Data(contentsOf: file)
        let settings = LiveSettings(info: releaseInfo, resources: resources, executable: executable)
        let environment = [EnvironmentKeys.supportDir: folder.url.path, EnvironmentKeys.sessionStore: "memory"]
        let runtime = try Live.make(settings: settings, environment: environment, home: folder.url)
        let model = SubscriptionModel(
            store: runtime.subscriptionStore, plansStore: runtime.subscriptionPlansStore,
            service: runtime.subscriptionService, notifier: FakeNotifier(), account: FakeSubscriptionStore.account)
        await model.refresh()
        try runtime.subscriptionStore.save(
            SubscriptionSnapshot(.paymentDue(SubscriptionModelTests.declined)), account: FakeSubscriptionStore.account)
        #expect(try Data(contentsOf: file) == before)
    }

    @Test("a build with no subscription service shows no plans and leaves the saved plan list as it was")
    @MainActor func noServiceLeavesThePlanListAlone() async throws {
        guard Live.servicesAreBuilt else { return }
        let folder = try TemporaryFolder(prefix: "leverage-live")
        defer { folder.remove() }
        let (file, _) = try savedPlans(in: folder.url)
        let before = try Data(contentsOf: file)
        let settings = LiveSettings(info: releaseInfo, resources: resources, executable: executable)
        let environment = [EnvironmentKeys.supportDir: folder.url.path, EnvironmentKeys.sessionStore: "memory"]
        let runtime = try Live.make(settings: settings, environment: environment, home: folder.url)
        let model = SubscriptionModel(
            store: runtime.subscriptionStore, plansStore: runtime.subscriptionPlansStore,
            service: runtime.subscriptionService, notifier: FakeNotifier(), account: FakeSubscriptionStore.account)
        #expect(model.planList == nil)
        #expect(model.plans.isEmpty)
        await model.refreshPlans()
        #expect(try Data(contentsOf: file) == before)
    }
    #else
    @Test("a build with the subscription service still reads the saved subscription file")
    @MainActor func serviceReadsTheFile() throws {
        guard Live.servicesAreBuilt else { return }
        let folder = try TemporaryFolder(prefix: "leverage-live")
        defer { folder.remove() }
        let support = stateFile(folder, "")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let (_, saved) = try savedSubscription(in: support)
        let settings = LiveSettings(info: releaseInfo, resources: resources, executable: executable)
        let environment = [EnvironmentKeys.supportDir: folder.url.path, EnvironmentKeys.sessionStore: "memory"]
        let runtime = try Live.make(settings: settings, environment: environment, home: folder.url)
        #expect(runtime.subscriptionStore.load(account: FakeSubscriptionStore.account) == saved)
        let (_, plans) = try savedPlans(in: support)
        #expect(runtime.subscriptionPlansStore.load() == plans)
    }
    #endif

    @Test("a model with a service reads the saved file at first load and writes the service's answer back")
    @MainActor func serviceReadsAndWrites() async throws {
        let folder = try TemporaryFolder(prefix: "leverage-live")
        defer { folder.remove() }
        let (file, saved) = try savedSubscription(in: folder.url)
        let store = DiskSnapshotStore(file: file)
        let service = FakeSubscriptionService()
        service.answer(.active(plan: .plus, renewsOn: SubscriptionModelTests.day("2027-02-15")))
        let model = SubscriptionModel(
            store: store, service: service, notifier: FakeNotifier(), account: FakeSubscriptionStore.account)
        #expect(model.snapshot == saved)
        await model.refresh()
        let after = try DiskSnapshotStore.decode(Data(contentsOf: file))
        #expect(after.state == .active(plan: .plus, renewsOn: SubscriptionModelTests.day("2027-02-15")))
    }

    #if LEVERAGE_PUBLIC_RELEASE || LEVERAGE_MANAGED_CANDIDATE
    @Test("the compiled release refuses missing or mismatched bundle identity")
    func compiledBundleIdentity() throws {
        guard Live.servicesAreBuilt else { return }
        let folder = try TemporaryFolder(prefix: "leverage-live")
        defer { folder.remove() }
        let environment = [EnvironmentKeys.supportDir: folder.url.path]
        for info: [String: String] in [[:], ["LeverageBuildID": releaseID, LiveSettings.imageTagKey: "local"]] {
            let settings = LiveSettings(info: info, resources: resources, executable: executable)
            #expect(throws: LiveError.unavailable("The release build identifier and bundled image do not agree.")) {
                try Live.make(settings: settings, environment: environment, home: folder.url)
            }
        }
    }
    #endif

    @Test("the bundle's compose file, image tag and helper are where build_app.sh puts them")
    func settingsFromTheBundle() {
        let settings = LiveSettings(
            info: [LiveSettings.imageTagKey: "0.1.0"], resources: resources, executable: executable)
        #expect(settings.composeSource.path == "/Applications/Made Up/Leverage.app/Contents/Resources/compose.yaml")
        #expect(settings.imageTag == "0.1.0")
        #expect(settings.helperProgram.path == "/Applications/Made Up/Leverage.app/Contents/MacOS/LeverageHelper")
        #expect(settings.apiImageArchive == nil)
    }

    @Test("the running app finds the optional release image in its own resources")
    func bundledAPIImage() throws {
        let folder = try TemporaryFolder(prefix: "leverage-live")
        defer { folder.remove() }
        let app = folder.path("Release.app")
        let resources = app.appendingPathComponent("Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let archive = resources.appendingPathComponent("leverage-api.tar.gz")
        try Data("made-up image".utf8).write(to: archive)
        let bundle = try #require(Bundle(url: app))
        #expect(LiveSettings.bundled(bundle).apiImageArchive?.standardizedFileURL.path
            == archive.standardizedFileURL.path)
    }

    @Test("the bundled MCP program is next to the app executable")
    func bundledMCPProgram() {
        let settings = LiveSettings(info: [:], resources: resources, executable: executable)
        #expect(settings.mcpProgram.path == "/Applications/Made Up/Leverage.app/Contents/MacOS/LeverageMCP")
    }

    @Test("outside a bundle, or with a tag Docker would refuse, the tag is compose.yaml's own default")
    func imageTagFallsBack() {
        for info: [String: Any] in [
            [:], [LiveSettings.imageTagKey: ""], [LiveSettings.imageTagKey: "has space"],
            [LiveSettings.imageTagKey: "-leading-dash"], [LiveSettings.imageTagKey: 7],
            [LiveSettings.imageTagKey: String(repeating: "a", count: 129)],
        ] {
            let settings = LiveSettings(info: info, resources: resources, executable: executable)
            #expect(settings.imageTag == "local")
        }
        #expect(LiveSettings.fallbackImageTag == "local")
    }

    @Test("a tag of letters, digits, dots, dashes and underscores is kept")
    func imageTagKept() {
        for tag in ["m2-rc", "0.1.0", "v1_2", "A"] {
            #expect(LiveSettings(info: [LiveSettings.imageTagKey: tag], resources: resources, executable: executable)
                .imageTag == tag)
        }
    }

    private func stateFile(_ folder: TemporaryFolder, _ name: String) -> URL {
        #if LEVERAGE_MANAGED_CANDIDATE
        return folder.path(Self.candidateFolder).appendingPathComponent(name)
        #elseif LEVERAGE_GUEST_REHEARSAL
        return folder.path("private-workspace-rehearsal").appendingPathComponent(name)
        #else
        return folder.path(name)
        #endif
    }

    @Test("the runtime starts nothing when it is made, and keeps the session in memory when asked")
    func runtimeStartsNothing() async throws {
        let folder = try TemporaryFolder(prefix: "leverage-live")
        defer { folder.remove() }
        let environment = [
            EnvironmentKeys.supportDir: folder.url.path, EnvironmentKeys.sessionStore: "memory",
        ]
        let settings = LiveSettings(info: releaseInfo, resources: resources, executable: executable)
        let runtime = try Live.make(settings: settings, environment: environment, home: folder.url)

        #expect(await runtime.server.state() == .notStarted)
        #expect(await runtime.helper.state() == .notStarted)
        if Live.servicesAreBuilt {
            try runtime.sessions.save("made-up-session-token")
            #expect(try runtime.sessions.load() == "made-up-session-token")
            try runtime.sessions.clear()
            #expect(try runtime.sessions.load() == nil)
            // The support folder now holds the lock and nothing else of the server's.
            #expect(FileManager.default.fileExists(atPath: stateFile(folder, "app.lock").path))
            #expect(!FileManager.default.fileExists(atPath: stateFile(folder, "server").path))
        }
    }

    @Test("the settings name the bundle the app runs from, which the notifier is decided on (HM-27)")
    func settingsNameTheBundle() {
        let settings = LiveSettings(
            info: [:], resources: resources, executable: executable, bundleURL: bundle)
        #expect(settings.bundleURL == bundle)
        // Outside a bundle (swift run, a test) the folder of the program is not an app.
        let loose = URL(fileURLWithPath: "/tmp/made-up/.build/debug/LeverageApp")
        let unbundled = LiveSettings(
            info: [:], resources: loose.deletingLastPathComponent(), executable: loose)
        #expect(unbundled.bundleURL.pathExtension != "app")
    }

    @Test("the running bundle's own folder is the bundle the settings name")
    func bundledNamesItsFolder() throws {
        let folder = try TemporaryFolder(prefix: "leverage-live")
        defer { folder.remove() }
        let app = folder.path("Made Up.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let bundle = try #require(Bundle(url: app))
        #expect(LiveSettings.bundled(bundle).bundleURL.standardizedFileURL.path == app.standardizedFileURL.path)
    }

    @Test("the runtime notifies only from an app bundle with notifications not turned off (HM-27)")
    func notifierFollowsTheBundle() throws {
        guard Live.servicesAreBuilt else { return }
        func notifier(bundleURL: URL, notifications: String?) throws -> any Notifying {
            let folder = try TemporaryFolder(prefix: "leverage-live")
            defer { folder.remove() }
            var environment = [EnvironmentKeys.supportDir: folder.url.path, EnvironmentKeys.sessionStore: "memory"]
            environment[EnvironmentKeys.notifications] = notifications
            let settings = LiveSettings(
                info: releaseInfo, resources: resources, executable: executable, bundleURL: bundleURL)
            // Making the real notifier touches no notification center (HM-27).
            return try Live.make(settings: settings, environment: environment, home: folder.url).notifier
        }
        #expect(!(try notifier(bundleURL: bundle, notifications: nil) is SilentNotifier))
        #expect(try notifier(bundleURL: bundle, notifications: "off") is SilentNotifier)
        let loose = URL(fileURLWithPath: "/tmp/made-up/.build/debug", isDirectory: true)
        #expect(try notifier(bundleURL: loose, notifications: nil) is SilentNotifier)
    }

    @Test("the inbox cursor is kept in the support folder and outlives the runtime (HM-29)")
    func cursorOutlivesTheRuntime() throws {
        guard Live.servicesAreBuilt else { return }
        let folder = try TemporaryFolder(prefix: "leverage-live")
        defer { folder.remove() }
        let environment = [
            EnvironmentKeys.supportDir: folder.url.path, EnvironmentKeys.sessionStore: "memory",
        ]
        let settings = LiveSettings(info: releaseInfo, resources: resources, executable: executable)

        var first: (any AppRuntime)? = try Live.make(settings: settings, environment: environment, home: folder.url)
        #expect(first?.inboxCursor !== InMemoryInboxCursor.shared)
        #expect(first?.inboxCursor.load() == 0)
        try first?.inboxCursor.save(42)
        first = nil
        #expect(first == nil)

        let file = stateFile(folder, "inbox-cursor")
        #expect(FileManager.default.fileExists(atPath: file.path))
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)

        let second = try Live.make(settings: settings, environment: environment, home: folder.url)
        #expect(second.inboxCursor.load() == 42)
    }

    @Test("a second copy on the same support folder is told which copy holds it, until that one is gone")
    func oneCopyPerSupportFolder() throws {
        guard Live.servicesAreBuilt else { return }
        let folder = try TemporaryFolder(prefix: "leverage-live")
        defer { folder.remove() }
        let environment = [
            EnvironmentKeys.supportDir: folder.url.path, EnvironmentKeys.sessionStore: "memory",
        ]
        let settings = LiveSettings(info: releaseInfo, resources: resources, executable: executable)

        var first: (any AppRuntime)? = try Live.make(settings: settings, environment: environment, home: folder.url)
        _ = withExtendedLifetime(first) {
            #expect(throws: LiveError.heldByAnotherCopy(processID: getpid())) {
                _ = try Live.make(settings: settings, environment: environment, home: folder.url)
            }
        }
        first = nil
        #expect(first == nil)
        let third = try Live.make(settings: settings, environment: environment, home: folder.url)
        _ = third
    }

    @Test("each support folder has its own lock")
    func separateFoldersDoNotClash() throws {
        guard Live.servicesAreBuilt else { return }
        let one = try TemporaryFolder(prefix: "leverage-live")
        let two = try TemporaryFolder(prefix: "leverage-live")
        defer { one.remove(); two.remove() }
        let settings = LiveSettings(info: releaseInfo, resources: resources, executable: executable)
        let first = try Live.make(
            settings: settings,
            environment: [EnvironmentKeys.supportDir: one.url.path, EnvironmentKeys.sessionStore: "memory"],
            home: one.url)
        let second = try Live.make(
            settings: settings,
            environment: [EnvironmentKeys.supportDir: two.url.path, EnvironmentKeys.sessionStore: "memory"],
            home: two.url)
        withExtendedLifetime((first, second)) {}
    }
}

/// LeverageTestSupport's runtime fakes can be made on their own, outside
/// FakeAppRuntime (WP14's request).
@Suite("Runtime fakes")
struct RuntimeFakesTests {
    @Test("FakeServer, FakeHelper and FakeSessionStore have public initialisers")
    func fakesAreConstructible() async throws {
        let server = FakeServer()
        let helper = FakeHelper()
        let sessions = FakeSessionStore()
        #expect(await server.state() == .notStarted)
        #expect(await helper.state() == .notStarted)
        try sessions.save("made-up-session-token")
        #expect(try sessions.load() == "made-up-session-token")
    }
}

/// The stored subscription as `SubscriptionStore` keeps it, for a test that
/// does not link the services lane.
/// The subscription file in its current shape, version 3, holding one
/// snapshot for `FakeSubscriptionStore.account`.
private final class DiskSnapshotStore: SubscriptionStoring, @unchecked Sendable {
    private struct File: Codable {
        var version = 3
        var accounts: [String: SubscriptionSnapshot]
    }

    static func encode(_ snapshot: SubscriptionSnapshot) throws -> Data {
        try JSONEncoder.subscription.encode(File(accounts: [FakeSubscriptionStore.account.uuidString.lowercased(): snapshot]))
    }

    static func decode(_ data: Data) throws -> SubscriptionSnapshot {
        try JSONDecoder.subscription.decode(File.self, from: data)
            .accounts[FakeSubscriptionStore.account.uuidString.lowercased()] ?? .none
    }

    let file: URL
    init(file: URL) { self.file = file }
    func kept(account: UUID) -> SubscriptionSnapshot? {
        guard account == FakeSubscriptionStore.account else { return nil }
        return try? Self.decode(Data(contentsOf: file))
    }
    func keep(_ snapshot: SubscriptionSnapshot, account: UUID) throws -> SubscriptionKept {
        try Self.encode(snapshot).write(to: file, options: .atomic)
        return SubscriptionKept(snapshot: snapshot, news: .new)
    }
}
