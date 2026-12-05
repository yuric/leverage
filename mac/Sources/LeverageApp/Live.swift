import AppKit
import Foundation
import LeverageKit
#if canImport(LeverageAppServices)
import LeverageAppServices
#endif

/// What the app reads from its own bundle, as `scripts/build_app.sh`
/// assembles it (plan PK-1): the compose file in `Contents/Resources`, the
/// tag of the API image it built (a key of `Info.plist`), the release image
/// archive if present, and the helper and MCP programs in `Contents/MacOS`.
struct LiveSettings: Equatable, Sendable {
    /// The `Info.plist` key build_app.sh writes the image tag under.
    static let imageTagKey = "LeverageAPIImageTag"
    /// compose.yaml's own default tag (`API_IMAGE_TAG:-local`), used outside
    /// a bundle or when the key holds something Docker would refuse.
    static let fallbackImageTag = "local"

    var composeSource: URL
    var buildID: String
    var imageTag: String
    var apiImageArchive: URL?
    var helperProgram: URL
    var mcpProgram: URL
    /// The bundle the app runs from; `UserNotifier.make` decides on it
    /// (HM-27). Outside a bundle it is the program's own folder.
    var bundleURL: URL

    init(
        info: [String: Any], resources: URL, executable: URL, bundleURL: URL? = nil, apiImageArchive: URL? = nil
    ) {
        buildID = info["LeverageBuildID"] as? String ?? ""
        self.bundleURL = bundleURL ?? executable.deletingLastPathComponent()
        composeSource = resources.appendingPathComponent("compose.yaml")
        self.apiImageArchive = apiImageArchive
        if let tag = info[Self.imageTagKey] as? String, Self.isImageTag(tag) {
            imageTag = tag
        } else {
            imageTag = Self.fallbackImageTag
        }
        let programs = executable.deletingLastPathComponent()
        helperProgram = programs.appendingPathComponent("LeverageHelper")
        mcpProgram = programs.appendingPathComponent("LeverageMCP")
    }

    /// The running app's own bundle.
    static func bundled(_ bundle: Bundle = .main) -> LiveSettings {
        let executable = bundle.executableURL
            ?? URL(fileURLWithPath: CommandLine.arguments.first ?? "LeverageApp").absoluteURL
        return LiveSettings(
            info: bundle.infoDictionary ?? [:],
            resources: bundle.resourceURL ?? executable.deletingLastPathComponent(),
            executable: executable,
            bundleURL: bundle.bundleURL,
            apiImageArchive: bundle.url(forResource: "leverage-api", withExtension: "tar.gz"))
    }

    /// A Docker image tag: a letter, digit or underscore, then up to 127
    /// letters, digits, underscores, dots and dashes.
    static func isImageTag(_ tag: String) -> Bool {
        guard let first = tag.unicodeScalars.first, tag.unicodeScalars.count <= 128 else { return false }
        func allowed(_ scalar: Unicode.Scalar, extra: String) -> Bool {
            scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || extra.unicodeScalars.contains(scalar))
        }
        return allowed(first, extra: "_") && tag.unicodeScalars.dropFirst().allSatisfy { allowed($0, extra: "_.-") }
    }
}

enum LiveError: Error, Equatable {
    /// Another copy of the app runs on the same support folder (PK-8); its
    /// process id, when the lock file names one.
    case heldByAnotherCopy(processID: Int32?)
    /// The support folder's lock could not be taken; a line for the log.
    case unavailable(String)
}

/// Builds the services the app runs with: the real ones where
/// LeverageAppServices is built, `UnavailableRuntime` in the `app` build
/// lane, where it is not.
enum Live {
    #if canImport(LeverageAppServices)
    static let servicesAreBuilt = true
    #else
    static let servicesAreBuilt = false
    #endif

    /// The runtime for this launch. A second copy of the app on the same
    /// support folder brings the first one to the front and quits, before
    /// any window opens (PK-8).
    @MainActor
    static func runtime() -> any AppRuntime {
        // Before any call: what an earlier version's URL cache kept of the
        // app's calls, the owner's session included.
        #if !LEVERAGE_GUEST_REHEARSAL && !LEVERAGE_MANAGED_CANDIDATE
        LeftoverURLCache.remove()
        #endif
        do {
            return try make(settings: .bundled(), environment: ProcessInfo.processInfo.environment)
        } catch LiveError.heldByAnotherCopy(let processID) {
            Log(component: "app").info("another copy of the app runs on this support folder; quitting")
            if let processID, let other = NSRunningApplication(processIdentifier: processID) {
                other.activate()
            }
            exit(0)
        } catch {
            // The window says the app could not start; the log says why, in
            // the support folder's log when that folder can be written.
            #if LEVERAGE_MANAGED_CANDIDATE
            Log(component: "app").error("The candidate workspace could not be opened: \(error)")
            #elseif LEVERAGE_GUEST_REHEARSAL
            FileHandle.standardError.write(Data("Private rehearsal configuration unavailable.\n".utf8))
            #else
            appLog(environment: ProcessInfo.processInfo.environment)
                .error("the app's services could not be made: \(error)")
            #endif
            return UnavailableRuntime()
        }
    }

    /// Makes the runtime without starting anything: the server is started by
    /// the app model, the helper once the owner is signed in. It holds the
    /// support folder's lock for as long as it lives.
    static func make(
        settings: LiveSettings,
        environment: [String: String],
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) throws -> any AppRuntime {
        #if canImport(LeverageAppServices)
        #if LEVERAGE_MANAGED_CANDIDATE
        let privateSupport = candidateSupport(home: home)
        try FileManager.default.createDirectory(at: privateSupport, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let metadata = try FileManager.default.attributesOfItem(atPath: privateSupport.path)
        guard metadata[.type] as? FileAttributeType == .typeDirectory,
              (metadata[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              (metadata[.posixPermissions] as? NSNumber)?.intValue == 0o700 else {
            throw LiveError.unavailable("The candidate needs its own private support folder.")
        }
        var environment = environment
        environment[EnvironmentKeys.supportDir] = privateSupport.path
        #elseif LEVERAGE_GUEST_REHEARSAL
        guard let explicit = environment[EnvironmentKeys.supportDir], explicit.hasPrefix("/") else {
            throw LiveError.unavailable("A private support directory is required.")
        }
        var environment = environment
        environment[EnvironmentKeys.supportDir] = URL(fileURLWithPath: explicit)
            .appendingPathComponent("private-workspace-rehearsal", isDirectory: true).path
        #endif
        let support = SupportFolder(environment: environment, home: home).url
        let lock: AppLock
        do {
            lock = try AppLock(supportFolder: support)
        } catch AppLockError.heldByAnotherCopy(let processID) {
            throw LiveError.heldByAnotherCopy(processID: processID)
        } catch {
            throw LiveError.unavailable("\(error)")
        }
        #if LEVERAGE_PUBLIC_RELEASE || LEVERAGE_MANAGED_CANDIDATE
        guard UUID(uuidString: settings.buildID)?.uuidString.lowercased() == settings.buildID,
              settings.imageTag == "release-\(settings.buildID)-arm64" else {
            throw LiveError.unavailable("The release build identifier and bundled image do not agree.")
        }
        #endif
        let log = appLog(environment: environment, home: home)
        #if LEVERAGE_NATIVE_CANDIDATE
        // The signed native runtime records its own build and lets a newer
        // build migrate the workspace only after a verified backup.
        // Before a new workspace starts, it offers to import the Docker beta's.
        let server = ManagedGuestServer(support: support, executable: settings.bundleURL.appendingPathComponent(
            "Contents/Helpers/Leverage Native Workspace.app/Contents/MacOS/NativeWorkspace"), buildID: settings.buildID,
            log: log, betaImport: BetaImportPrompts(
                legacySupport: SupportFolder(environment: [:], home: home).url, home: home,
                choose: BetaImportFlow.choose, resume: BetaImportFlow.resume, report: BetaImportFlow.report))
        #elseif LEVERAGE_MANAGED_CANDIDATE
        let server = ManagedGuestServer(support: support, executable: settings.bundleURL.appendingPathComponent(
            "Contents/Helpers/Leverage Workspace.app/Contents/MacOS/WorkspaceGuest"), buildID: settings.buildID, log: log)
        #elseif LEVERAGE_GUEST_REHEARSAL
        let resources = settings.bundleURL.appendingPathComponent("Contents/Helpers")
        let server = RehearsalServer(support: support, executable: resources.appendingPathComponent("Leverage Workspace Probe.app/Contents/MacOS/WorkspaceProbe"))
        #else
        let server = ServerSupervisor(configuration: .init(
            supportFolder: support,
            dockerFolders: DockerLocator.applicationFolders(home: home),
            home: home,
            composeSource: settings.composeSource,
            imageTag: settings.imageTag,
            composeProject: ServerSupervisor.Configuration.composeProject(environment: environment, home: home),
            mcpProgram: settings.mcpProgram,
            apiImageArchive: settings.apiImageArchive), log: log)
        #endif
        var helperConfiguration = HelperSupervisor.Configuration(
            helperProgram: settings.helperProgram, supportFolder: support, environment: environment)
        #if LEVERAGE_GUEST_REHEARSAL
        let releaseGate: ReleaseGate? = RehearsalServer.gate(support: support)
        let hostedSessions = MemorySessionStore()
        helperConfiguration.hostedSession = { nil }
        let hostedAccount: HostedAccountAccess? = HostedAccountAccess(sessions: hostedSessions, leases: MemorySessionStore())
        let sessions: any SessionStoring = MemorySessionStore()
        let subscriptionService: any SubscriptionServiceClient = NoSubscriptionService()
        let subscriptionStore: any SubscriptionStoring = InMemorySubscriptionStore()
        let subscriptionPlansStore: any SubscriptionPlansStoring = InMemorySubscriptionPlansStore()
        let hosting: (any HostingAPI)? = nil
        #elseif LEVERAGE_PUBLIC_RELEASE || LEVERAGE_MANAGED_CANDIDATE
        #if LEVERAGE_MANAGED_CANDIDATE
        let releaseGate: ReleaseGate? = ReleaseGate(stagedBuildID: settings.buildID,
            folder: support.appendingPathComponent("server/release-status"),
            manifest: settings.bundleURL.appendingPathComponent("Contents/Resources/staging-manifest.json"))
        #else
        let releaseGate: ReleaseGate? = ReleaseGate(buildID: settings.buildID, folder: support.appendingPathComponent("server/release-status"))
        #endif
        let accountKey = SupportFolder(environment: environment, home: home).isolationSuffix ?? "owner"
        // The hosted session's item: the app alone reads it, and gives the
        // session to the helper it launches on its standard input (FR-188).
        let hostedSessions = KeychainSessionStore(
            service: "com.ageoflever.accounts", account: accountKey, appOnly: true)
        let hostedAccess = HostedAccountAccess(
            sessions: hostedSessions,
            leases: KeychainSessionStore(service: "com.ageoflever.workspaces", account: accountKey),
            // A sign-out is also recorded here, outside the Keychain, so a
            // failed Keychain write cannot reopen the lease offline.
            revocationMarkers: support.appendingPathComponent("revoked-leases"))
        let hostedAccount: HostedAccountAccess? = hostedAccess
        // Whatever sends with the hosted session takes it from here: the
        // stored one, only while it is the open workspace's.
        let openSession = hostedAccess.openSession
        helperConfiguration.hostedSession = { try? openSession.load() }
        let sessions: any SessionStoring = MemorySessionStore()
        // The subscription service, with the hosted session's bearer (ADR 0023).
        let subscriptionService: any SubscriptionServiceClient = HostedSubscriptionClient(sessions: openSession)
        // Its state is kept in the support folder (FR-023).
        let subscriptionStore: any SubscriptionStoring = SubscriptionStore(folder: support)
        let subscriptionPlansStore: any SubscriptionPlansStoring = SubscriptionPlansStore(folder: support)
        // The hosting service's control API, with the same hosted session,
        // read for each call (FR-181, FR-188), at the compiled-in control host.
        let hosting: (any HostingAPI)? = HostedEndpoints.hostingURL(environment: environment)
            .map { url in HostingClient(baseURL: url, session: { try? openSession.load() }) }
        #else
        let releaseGate: ReleaseGate? = nil
        let hostedAccount: HostedAccountAccess? = nil
        let sessions = SessionStores.make(environment: environment, home: home)
        // No hosted session, so no subscription service: no subscription,
        // and the page says subscriptions are not available.
        let subscriptionService: any SubscriptionServiceClient = NoSubscriptionService()
        // Nor does it read or write the public build's saved subscription or
        // plan list: both are kept in memory, so the files are left as they were.
        let subscriptionStore: any SubscriptionStoring = InMemorySubscriptionStore()
        let subscriptionPlansStore: any SubscriptionPlansStoring = InMemorySubscriptionPlansStore()
        // No hosted session, so no live app is read: the Live app card shows
        // every state but the app's address, Share and the QR code.
        let hosting: (any HostingAPI)? = nil
        #endif
        let helper = HelperSupervisor(configuration: helperConfiguration, log: log)
        return LiveRuntime(
            releaseGate: releaseGate, hostedAccount: hostedAccount, server: server, helper: helper, sessions: sessions,
            notifier: UserNotifier.make(bundleURL: settings.bundleURL, environment: environment),
            inboxCursor: InboxCursorStore(folder: support), setupProgress: SetupProgressStore(folder: support),
            subscriptionStore: subscriptionStore,
            subscriptionPlansStore: subscriptionPlansStore, subscriptionService: subscriptionService,
            hosting: hosting, lock: lock)
        #else
        return UnavailableRuntime()
        #endif
    }

    #if LEVERAGE_MANAGED_CANDIDATE
    private static func candidateSupport(home: URL) -> URL {
        #if LEVERAGE_NATIVE_CANDIDATE
        home.appendingPathComponent("Library/Application Support/Leverage Native Candidate", isDirectory: true)
        #else
        home.appendingPathComponent("Library/Application Support/Leverage Managed Candidate", isDirectory: true)
        #endif
    }
    #endif

    /// The app's log: standard error, and `<support folder>/logs/app.log`
    /// where the services are built.
    static func appLog(
        environment: [String: String],
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Log {
        #if canImport(LeverageAppServices)
        #if LEVERAGE_MANAGED_CANDIDATE
        let file = AppLogFile(supportFolder: candidateSupport(home: home))
        #else
        let file = AppLogFile(supportFolder: SupportFolder(environment: environment, home: home).url)
        #endif
        return Log(component: "app", write: file.write)
        #else
        return Log(component: "app")
        #endif
    }
}

#if canImport(LeverageAppServices)
/// The real services, and the support folder's lock, which is released when
/// the runtime is gone (the app keeps it for its whole life). The notifier
/// is the real one only in an app bundle (HM-27); the inbox cursor is a file
/// in the support folder, so it outlives the app (HM-29), and so is the
/// owner's setup choice.
private struct LiveRuntime: AppRuntime {
    let releaseGate: ReleaseGate?
    let hostedAccount: HostedAccountAccess?
    let server: any ServerSupervising
    let helper: any HelperSupervising
    let sessions: any SessionStoring
    let notifier: any Notifying
    let inboxCursor: any InboxCursorStoring
    let setupProgress: any SetupProgressStoring
    /// The subscription's state, kept in the support folder (FR-023), and the
    /// subscription service at the account host in the public build, where
    /// the hosted session is (ADR 0023).
    let subscriptionStore: any SubscriptionStoring
    let subscriptionPlansStore: any SubscriptionPlansStoring
    let subscriptionService: any SubscriptionServiceClient
    /// The hosting service, in the public build only (FR-181).
    let hosting: (any HostingAPI)?
    let lock: AppLock
}
#endif
