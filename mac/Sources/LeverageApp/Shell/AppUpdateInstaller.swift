import AppKit
import LeverageKit
#if LEVERAGE_PUBLIC_RELEASE && canImport(Sparkle)
import Security
import Sparkle
#endif

@MainActor
final class AppUpdateInstaller {
    enum Outcome: Equatable {
        case started, openedInBrowser(BrowserReason), unavailable, couldNotCheck, failed, busy, bundleChangedOnDisk
    }

    /// What a fresh check of the release record says about the offered update: offered,
    /// not offered (withdrawn or superseded), or unknown because the check failed.
    enum OfferStatus: Equatable {
        case offered(ReleaseUpdate), notOffered, unknown
    }

    /// Why an update that has started may or may not go on. It is checked again before
    /// each step: installing, and opening the download from a failure alert.
    enum Recheck: Equatable {
        case confirmed, withdrawn, installationChanged, couldNotCheck, stopped

        /// A replaced app comes first: the owner reopens Leverage whatever the offer says.
        init(stopped: Bool, installationUnchanged: Bool, offer: OfferStatus, expected: ReleaseUpdate) {
            if stopped {
                self = .stopped
            } else if !installationUnchanged {
                self = .installationChanged
            } else {
                switch offer {
                case .offered(let current): self = current == expected ? .confirmed : .withdrawn
                case .notOffered: self = .withdrawn
                case .unknown: self = .couldNotCheck
                }
            }
        }

        /// What the owner is told when the update cannot go on. Nil when it can, and when
        /// Leverage is quitting.
        var failure: UpdateFailure? {
            switch self {
            case .confirmed, .stopped: nil
            case .withdrawn: .noLongerAvailable
            case .installationChanged: .bundleChanged
            case .couldNotCheck: .offerUnconfirmed
            }
        }
    }

    /// Why Update App cannot install in place and offers the verified download instead.
    enum BrowserReason: Error, Equatable {
        case sourceBuild, notInApplications, changedSinceLaunch, releaseNeedsDownload

        var notice: ShellCopy {
            switch self {
            case .sourceBuild: .updateWhySourceBuild
            case .notInApplications: .updateWhyNotInApplications
            case .changedSinceLaunch: .updateWhyChangedSinceLaunch
            case .releaseNeedsDownload: .updateWhyNeedsDownload
            }
        }
    }

    typealias Inspection = Result<Installation, BrowserReason>

    struct Installation: Equatable {
        let bundleURL: URL
        let buildID: String
        let sourceRevision: Int
        let codeHash: Data
    }

    struct Target {
        let feedURL: URL
        let assetURL: URL
        let version: String
        let displayVersion: String

        init?(_ update: ReleaseUpdate) {
            guard let revision = update.sourceRevision, revision > 0,
                  update.tag.utf8.count <= 80,
                  update.tag.range(of: #"\Av[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z]+(?:[.-][0-9A-Za-z]+)*)?\z"#,
                                   options: .regularExpression) != nil else { return nil }
            let release = URL(string: "https://github.com/yuric/leverage/releases/download")!
                .appendingPathComponent(update.tag, isDirectory: true)
            feedURL = release.appendingPathComponent("Leverage-appcast.xml")
            assetURL = release.appendingPathComponent("Leverage-macOS-arm64.dmg")
            version = String(revision)
            displayVersion = update.version
        }

        func matches(version: String, displayVersion: String, assetURL: URL?, signedFeed: Bool) -> Bool {
            signedFeed && self.version == version && self.displayVersion == displayVersion && self.assetURL == assetURL?.absoluteURL
        }
    }

    typealias Authorization = @MainActor () async -> Recheck
    typealias Start = @MainActor (Target, @escaping Authorization) -> Outcome

    private let installation: @MainActor () -> Inspection
    private let original: Inspection
    private let openDownload: @MainActor (URL) -> Bool
    private let startInPlace: Start?
    private var activating = false
    private var quitting = false
    #if LEVERAGE_PUBLIC_RELEASE && canImport(Sparkle)
    private var session: SparkleSession?
    #endif
    /// The signed-in session's setup, if any, which the updater's failure alert
    /// reports to so the spotlight steps aside while it shows (OB-34).
    var setup: @MainActor () -> SetupModel? = { nil }

    convenience init() {
        #if LEVERAGE_PUBLIC_RELEASE && canImport(Sparkle)
        self.init(installation: Self.signedInstallation, openDownload: { NSWorkspace.shared.open($0) })
        #else
        self.init(installation: { .failure(.sourceBuild) }, openDownload: { NSWorkspace.shared.open($0) })
        #endif
    }

    init(installation: @escaping @MainActor () -> Inspection,
         openDownload: @escaping @MainActor (URL) -> Bool, startInPlace: Start? = nil) {
        self.installation = installation
        self.original = installation()
        self.openDownload = openDownload
        self.startInPlace = startInPlace
    }

    func activate(_ update: ReleaseUpdate, currentOffer: @escaping @MainActor () async -> OfferStatus) async -> Outcome {
        guard !quitting else { return .unavailable }
        guard !activating else { return .busy }
        activating = true
        defer { activating = false }
        let offer = await currentOffer()
        guard !quitting, !Task.isCancelled else { return .unavailable }
        switch offer {
        case .offered(let current) where current == update: break
        case .unknown: return .couldNotCheck
        case .offered, .notOffered: return .unavailable
        }
        let original: Installation
        switch self.original {
        case .failure(let reason): return openInBrowser(reason)
        case .success(let installed): original = installed
        }
        guard installation() == self.original else { return .bundleChangedOnDisk }
        guard let revision = update.sourceRevision, revision > original.sourceRevision, let target = Target(update) else {
            return openInBrowser(.releaseNeedsDownload)
        }
        let authorize: Authorization = { [weak self] in
            guard let self, !self.quitting else { return .stopped }
            guard self.installation() == .success(original) else { return .installationChanged }
            let offer = await currentOffer()
            // The app can be replaced, or Leverage quit, while the offer is fetched.
            return Recheck(stopped: self.quitting || Task.isCancelled,
                           installationUnchanged: self.installation() == .success(original),
                           offer: offer, expected: update)
        }
        if let startInPlace { return startInPlace(target, authorize) }
        #if LEVERAGE_PUBLIC_RELEASE && canImport(Sparkle)
        if session?.isActive == true { return .busy }
        let updater = session ?? SparkleSession(bundle: .main, openDownload: openDownload, setup: { [weak self] in self?.setup() })
        session = updater
        do {
            try updater.check(target: target, authorize: authorize)
            return .started
        } catch {
            return .failed
        }
        #else
        return .failed
        #endif
    }

    /// FR-001: a copy that cannot install in place opens the verified Mac download at once;
    /// the outcome carries the reason, which the side pane then tells.
    private func openInBrowser(_ reason: BrowserReason) -> Outcome {
        openDownload(ReleaseGate.downloadURL) ? .openedInBrowser(reason) : .failed
    }

    func prepareToQuit() async {
        quitting = true
        #if LEVERAGE_PUBLIC_RELEASE && canImport(Sparkle)
        await session?.prepareToQuit()
        #endif
    }

    #if LEVERAGE_PUBLIC_RELEASE && canImport(Sparkle)
    /// The checks that make this an eligible signed installation, each failing with its reason.
    private static func signedInstallation() -> Inspection {
        let bundleURL = Bundle.main.bundleURL.standardizedFileURL
        let expectedPaths = ["/Applications/Leverage.app",
                             FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Leverage.app").path]

        let noFlags = SecCSFlags()
        let identityFlags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSDoNotValidateResources)
        var requirement: SecRequirement?
        let developerID = "anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
        var running: SecCode?
        var runningStatic: SecStaticCode?
        var runningRequirement: SecRequirement?
        // A copy without a valid Developer ID signature is a source build wherever it sits.
        guard SecRequirementCreateWithString(developerID as CFString, noFlags, &requirement) == errSecSuccess,
              let requirement,
              SecCodeCopySelf(noFlags, &running) == errSecSuccess, let running,
              SecCodeCheckValidity(running, noFlags, requirement) == errSecSuccess,
              SecCodeCopyStaticCode(running, noFlags, &runningStatic) == errSecSuccess, let runningStatic,
              SecCodeCopyDesignatedRequirement(runningStatic, noFlags, &runningRequirement) == errSecSuccess,
              let runningRequirement else { return .failure(.sourceBuild) }
        guard expectedPaths.contains(bundleURL.path), bundleURL.resolvingSymlinksInPath() == bundleURL else {
            return .failure(.notInApplications)
        }

        // Check the code and secured Info.plist without hashing the bundled API archive.
        var onDisk: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundleURL as CFURL, noFlags, &onDisk) == errSecSuccess, let onDisk,
              SecStaticCodeCheckValidity(onDisk, identityFlags, runningRequirement) == errSecSuccess,
              let runningInfo = signingInformation(runningStatic), let diskInfo = signingInformation(onDisk),
              let codeHash = runningInfo[kSecCodeInfoUnique as String] as? Data,
              codeHash == diskInfo[kSecCodeInfoUnique as String] as? Data else { return .failure(.changedSinceLaunch) }
        guard let info = diskInfo[kSecCodeInfoPList as String] as? [String: Any],
              let buildID = info["LeverageBuildID"] as? String,
              UUID(uuidString: buildID)?.uuidString.lowercased() == buildID,
              let revision = info["LeverageSourceRevision"] as? Int, revision > 0,
              info["CFBundleVersion"] as? String == String(revision),
              let sparkleKey = info["SUPublicEDKey"] as? String, Data(base64Encoded: sparkleKey)?.count == 32,
              info["SURequireSignedFeed"] as? Bool == true,
              info["SUVerifyUpdateBeforeExtraction"] as? Bool == true else { return .failure(.sourceBuild) }
        return .success(Installation(bundleURL: bundleURL, buildID: buildID, sourceRevision: revision, codeHash: codeHash))
    }

    private static func signingInformation(_ code: SecStaticCode) -> [String: Any]? {
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information)
                == errSecSuccess else { return nil }
        return information as? [String: Any]
    }
    #endif
}

extension AppUpdateInstaller.Outcome {
    /// The notice the side pane shows for this outcome, if any.
    var notice: ShellCopy? {
        switch self {
        case .started: nil
        case .openedInBrowser(let reason): reason.notice
        case .failed: .updateOpenFailed
        case .bundleChangedOnDisk: .updateBundleChanged
        case .unavailable: .updateNoLongerAvailable
        case .couldNotCheck: .updateFeedUnreachable
        case .busy: .updateBusy
        }
    }
}

#if LEVERAGE_PUBLIC_RELEASE && canImport(Sparkle)
@MainActor
private final class SparkleSession: NSObject, SPUUpdaterDelegate {
    private let driver: FreshUpdateDriver
    private var updater: SPUUpdater!
    private var started = false
    var isActive: Bool { updater.sessionInProgress }

    init(bundle: Bundle, openDownload: @escaping @MainActor (URL) -> Bool, setup: @escaping @MainActor () -> SetupModel?) {
        driver = FreshUpdateDriver(hostBundle: bundle, delegate: nil)
        driver.openDownload = openDownload
        driver.setup = setup
        super.init()
        updater = SPUUpdater(hostBundle: bundle, applicationBundle: bundle, userDriver: driver, delegate: self)
    }

    func check(target: AppUpdateInstaller.Target, authorize: @escaping AppUpdateInstaller.Authorization) throws {
        driver.configure(target: target, authorize: authorize)
        if !started {
            try updater.start()
            started = true
            updater.automaticallyChecksForUpdates = false
            updater.automaticallyDownloadsUpdates = false
        }
        updater.checkForUpdates()
    }

    func prepareToQuit() async {
        await driver.prepareToQuit(sessionInProgress: isActive)
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        driver.updateCycleFinished()
    }

    func feedURLString(for updater: SPUUpdater) -> String? { driver.target?.feedURL.absoluteString }

    func updater(_ updater: SPUUpdater, shouldProceedWithUpdate item: SUAppcastItem, updateCheck: SPUUpdateCheck) throws {
        guard driver.matches(item) else { throw FreshUpdateDriver.invalidRelease }
    }

    func updaterShouldRelaunchApplication(_ updater: SPUUpdater) -> Bool { driver.authorizedToInstall }
}

@MainActor
class FreshUpdateDriver: SPUStandardUserDriver {
    typealias Reply = (SPUUserUpdateChoice) -> Void
    private(set) var target: AppUpdateInstaller.Target?
    private var authorize: AppUpdateInstaller.Authorization?
    private var matchedItem = false
    private var quitting = false
    private var promptID: UUID?
    private var pendingReply: Reply?
    private var confirmation: Task<Void, Never>?
    private var cancelDownload: (() -> Void)?
    private var quitWaiters: [CheckedContinuation<Void, Never>] = []
    private var mayHaveStagedUpdate = false
    private(set) var authorizedToInstall = false
    /// Where the update is: looking in the feed until an update is found, then downloading it.
    private(set) var phase: UpdatePhase = .feed
    /// Opens the download a failure alert offers.
    var openDownload: @MainActor (URL) -> Bool = { NSWorkspace.shared.open($0) }
    /// The signed-in session's setup, told while a failure alert shows.
    var setup: @MainActor () -> SetupModel? = { nil }

    static var invalidRelease: NSError {
        NSError(domain: "Leverage.AppUpdate", code: 1, userInfo: [
            NSLocalizedDescriptionKey: ShellCopy.updateNoLongerAvailable.text
        ])
    }

    func configure(target: AppUpdateInstaller.Target, authorize: @escaping AppUpdateInstaller.Authorization) {
        self.target = target
        self.authorize = authorize
        // Sparkle probes for an already staged installation before starting a fresh feed request.
        mayHaveStagedUpdate = true
        matchedItem = false
        authorizedToInstall = false
        phase = .feed
    }

    func enterDownloadPhase() { phase = .download }

    func matches(_ item: SUAppcastItem) -> Bool {
        item.installationType == "application" && !item.isInformationOnlyUpdate && target?.matches(version: item.versionString,
            displayVersion: item.displayVersionString, assetURL: item.fileURL,
            signedFeed: item.signingValidationStatus == .succeeded) == true
    }

    override func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        mayHaveStagedUpdate = false
        if quitting { cancellation(); return }
        super.showUserInitiatedUpdateCheck(cancellation: cancellation)
    }

    // Choosing Update App is the owner's consent (FR-001): the update is installed without
    // Sparkle's update-found and ready-to-install prompts. Sparkle's status window still
    // shows the check, the download and the installation, and the release is checked and
    // re-authorized before each step as before.
    override func showUpdateFound(with item: SUAppcastItem, state: SPUUserUpdateState, reply: @escaping Reply) {
        offer(item, stage: state.stage, reply: reply, present: presentFound)
    }

    func presentFound(_ reply: @escaping Reply) {
        reply(.install)
    }

    func offer(_ item: SUAppcastItem, stage: SPUUserUpdateStage, reply: @escaping Reply,
               present: (@escaping Reply) -> Void) {
        enterDownloadPhase()
        matchedItem = matches(item)
        mayHaveStagedUpdate = stage == .installing
        guard matchedItem, stage != .installing, !quitting else {
            reply(.skip)
            if !quitting { report(.noLongerAvailable) }
            return
        }
        ask(ready: false, reply: reply, present: present)
    }

    override func showDownloadInitiated(cancellation: @escaping () -> Void) {
        if quitting { cancellation(); return }
        enterDownloadPhase()
        cancelDownload = cancellation
        super.showDownloadInitiated(cancellation: { [weak self] in
            self?.cancelDownload = nil
            cancellation()
        })
    }

    override func showDownloadDidStartExtractingUpdate() {
        cancelDownload = nil
        super.showDownloadDidStartExtractingUpdate()
    }

    override func showReady(toInstallAndRelaunch reply: @escaping Reply) {
        mayHaveStagedUpdate = true
        ask(ready: true, reply: reply, present: presentReady)
    }

    func presentReady(_ reply: @escaping Reply) {
        reply(.install)
    }

    private func ask(ready: Bool, reply: @escaping Reply, present: (@escaping Reply) -> Void) {
        guard !quitting else { reply(.skip); return }
        let id = UUID()
        promptID = id
        pendingReply = reply
        present { [weak self] choice in
            guard let self, self.promptID == id, !self.quitting else { return }
            self.promptID = nil
            guard choice == .install else {
                // Dismissing a ready update in Sparkle would schedule installation on quit.
                self.answer(ready ? .skip : choice)
                return
            }
            self.confirmation = Task {
                var recheck = AppUpdateInstaller.Recheck.withdrawn
                if self.matchedItem, !Task.isCancelled, let authorize = self.authorize { recheck = await authorize() }
                guard recheck == .confirmed, !Task.isCancelled, !self.quitting, self.pendingReply != nil else {
                    if !Task.isCancelled && !self.quitting {
                        self.answer(.skip)
                        // A prompt dismissed while a confirmed offer was checked is told as before.
                        if let failure = recheck == .confirmed ? .noLongerAvailable : recheck.failure {
                            self.report(failure)
                        }
                    }
                    return
                }
                self.mayHaveStagedUpdate = true
                self.authorizedToInstall = ready
                self.answer(.install)
            }
        }
    }

    private func answer(_ choice: SPUUserUpdateChoice) {
        promptID = nil
        let reply = pendingReply
        pendingReply = nil
        reply?(choice)
    }

    private func report(_ failure: UpdateFailure) {
        Task { @MainActor in
            if !quitting { presentFailure(failure, acknowledgement: {}) }
        }
    }

    /// Shows the failure and returns whether the owner chose Open Download. Tests replace this
    /// and nothing else of the alert's flow.
    var alertRunner: @MainActor (UpdateFailure) -> Bool = { failure in
        let alert = NSAlert()
        alert.messageText = ShellCopy.updateApp.text
        alert.informativeText = failure.message
        alert.alertStyle = .warning
        guard case .openDownload = failure.recovery(pinnedTo: nil) else {
            alert.runModal()
            return false
        }
        alert.addButton(withTitle: ShellCopy.updateOpenDownload.text)
        alert.addButton(withTitle: ShellCopy.updateCancel.text)
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Tells the owner which phase failed, with the recovery that failure offers.
    func presentFailure(_ failure: UpdateFailure, acknowledgement: @escaping () -> Void) {
        let recovery = failure.recovery(pinnedTo: target?.assetURL)
        let choseDownload = WorkspaceExportFlow.whileShown(setup()) { alertRunner(failure) }
        acknowledgement()
        guard choseDownload, case .openDownload = recovery else { return }
        Task { @MainActor in await openDownload(after: recovery) }
    }

    /// The alert may have stayed open while a release was withdrawn or switched, or the app
    /// was replaced. The offer that started this update is checked again first, and the
    /// recheck's reason decides what follows (`UpdateFailure.Recovery.step(after:)`).
    private func openDownload(after recovery: UpdateFailure.Recovery) async {
        guard !quitting else { return }
        let recheck = await authorize?() ?? .withdrawn
        guard !quitting else { return }
        switch recovery.step(after: recheck) {
        case .nothing: return
        case .tell(let failure): presentFailure(failure, acknowledgement: {})
        case .open(let url):
            if !openDownload(url), !quitting { presentFailure(.downloadNotOpened, acknowledgement: {}) }
        }
    }

    func prepareToQuit(sessionInProgress: Bool) async {
        quitting = true
        confirmation?.cancel()
        answer(.skip)
        let cancel = cancelDownload
        cancelDownload = nil
        cancel?()
        // Sparkle sends a ready reply to its installer asynchronously. During extraction
        // the reply hasn't arrived yet. Keep the host alive until Sparkle ends that cycle.
        if sessionInProgress && mayHaveStagedUpdate && !authorizedToInstall {
            await withCheckedContinuation { quitWaiters.append($0) }
        }
    }

    func updateCycleFinished() {
        mayHaveStagedUpdate = false
        for waiter in quitWaiters { waiter.resume() }
        quitWaiters.removeAll()
    }

    override func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) {
        mayHaveStagedUpdate = false
        if quitting { acknowledgement(); return }
        closeSparkleWindows()
        presentFailure(UpdateFailure(error: error, phase: phase), acknowledgement: acknowledgement)
    }

    override func showUpdateNotFoundWithError(_ error: Error, acknowledgement: @escaping () -> Void) {
        mayHaveStagedUpdate = false
        if quitting { acknowledgement(); return }
        closeSparkleWindows()
        presentFailure(UpdateFailure(error: error, phase: phase), acknowledgement: acknowledgement)
    }

    /// Sparkle's own showUpdaterError closes its checking and status windows before it
    /// alerts (SPUStandardUserDriver.m:587-590, both private). Its public dismissal closes
    /// the same windows, and Sparkle calls it again after the acknowledgement.
    private func closeSparkleWindows() {
        super.dismissUpdateInstallation()
    }

    override func dismissUpdateInstallation() {
        confirmation?.cancel()
        confirmation = nil
        promptID = nil
        pendingReply = nil
        cancelDownload = nil
        matchedItem = false
        super.dismissUpdateInstallation()
    }
}
#endif
