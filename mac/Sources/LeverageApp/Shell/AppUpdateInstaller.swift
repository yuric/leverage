import AppKit
import LeverageKit
#if LEVERAGE_PUBLIC_RELEASE && canImport(Sparkle)
import Security
import Sparkle
#endif

@MainActor
final class AppUpdateInstaller {
    enum Outcome: Equatable {
        case started, downloadedInBrowser, unavailable, failed, busy
    }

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
            signedFeed && self.version == version && self.displayVersion == displayVersion && self.assetURL == assetURL
        }
    }

    typealias Authorization = @MainActor () async -> Bool
    typealias Start = @MainActor (Target, @escaping Authorization) -> Outcome

    private let installation: @MainActor () -> Installation?
    private let original: Installation?
    private let openDownload: @MainActor (URL) -> Bool
    private let startInPlace: Start?
    private var activating = false
    #if LEVERAGE_PUBLIC_RELEASE && canImport(Sparkle)
    private var session: SparkleSession?
    #endif

    convenience init() {
        #if LEVERAGE_PUBLIC_RELEASE && canImport(Sparkle)
        self.init(installation: Self.signedInstallation, openDownload: { NSWorkspace.shared.open($0) })
        #else
        self.init(installation: { nil }, openDownload: { NSWorkspace.shared.open($0) })
        #endif
    }

    init(installation: @escaping @MainActor () -> Installation?,
         openDownload: @escaping @MainActor (URL) -> Bool, startInPlace: Start? = nil) {
        self.installation = installation
        self.original = installation()
        self.openDownload = openDownload
        self.startInPlace = startInPlace
    }

    func activate(_ update: ReleaseUpdate, currentOffer: @escaping @MainActor () async -> ReleaseUpdate?) async -> Outcome {
        guard !activating else { return .busy }
        activating = true
        defer { activating = false }
        guard await currentOffer() == update, !Task.isCancelled else { return .unavailable }
        guard let original else { return openDownload(ReleaseGate.downloadURL) ? .downloadedInBrowser : .failed }
        guard installation() == original else { return .failed }
        guard let revision = update.sourceRevision, revision > original.sourceRevision, let target = Target(update) else {
            return openDownload(ReleaseGate.downloadURL) ? .downloadedInBrowser : .failed
        }
        let authorize: Authorization = { [weak self] in
            guard let self, self.installation() == original, await currentOffer() == update, !Task.isCancelled else {
                return false
            }
            return self.installation() == original
        }
        if let startInPlace { return startInPlace(target, authorize) }
        #if LEVERAGE_PUBLIC_RELEASE && canImport(Sparkle)
        if session?.isActive == true { return .busy }
        let newSession = SparkleSession(bundle: .main, target: target, authorize: authorize)
        do {
            try newSession.start()
            session = newSession
            return .started
        } catch {
            return .failed
        }
        #else
        return .failed
        #endif
    }

    #if LEVERAGE_PUBLIC_RELEASE && canImport(Sparkle)
    private static func signedInstallation() -> Installation? {
        let bundleURL = Bundle.main.bundleURL.standardizedFileURL
        let expectedPaths = ["/Applications/Leverage.app",
                             FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Leverage.app").path]
        guard expectedPaths.contains(bundleURL.path), bundleURL.resolvingSymlinksInPath() == bundleURL else { return nil }

        // Check the code and secured Info.plist without hashing the bundled API archive.
        let noFlags = SecCSFlags()
        let identityFlags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSDoNotValidateResources)
        var requirement: SecRequirement?
        let developerID = "anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
        var running: SecCode?
        var runningStatic: SecStaticCode?
        var onDisk: SecStaticCode?
        guard SecRequirementCreateWithString(developerID as CFString, noFlags, &requirement) == errSecSuccess,
              let requirement,
              SecCodeCopySelf(noFlags, &running) == errSecSuccess, let running,
              SecCodeCheckValidity(running, noFlags, requirement) == errSecSuccess,
              SecCodeCopyStaticCode(running, noFlags, &runningStatic) == errSecSuccess, let runningStatic,
              SecStaticCodeCreateWithPath(bundleURL as CFURL, noFlags, &onDisk) == errSecSuccess, let onDisk,
              SecStaticCodeCheckValidity(onDisk, identityFlags, requirement) == errSecSuccess,
              let runningInfo = signingInformation(runningStatic), let diskInfo = signingInformation(onDisk),
              let codeHash = runningInfo[kSecCodeInfoUnique as String] as? Data,
              codeHash == diskInfo[kSecCodeInfoUnique as String] as? Data,
              let info = diskInfo[kSecCodeInfoPList as String] as? [String: Any],
              let buildID = info["LeverageBuildID"] as? String,
              UUID(uuidString: buildID)?.uuidString.lowercased() == buildID,
              let revision = info["LeverageSourceRevision"] as? Int, revision > 0,
              info["CFBundleVersion"] as? String == String(revision),
              let sparkleKey = info["SUPublicEDKey"] as? String, Data(base64Encoded: sparkleKey)?.count == 32,
              info["SURequireSignedFeed"] as? Bool == true,
              info["SUVerifyUpdateBeforeExtraction"] as? Bool == true else { return nil }
        return Installation(bundleURL: bundleURL, buildID: buildID, sourceRevision: revision, codeHash: codeHash)
    }

    private static func signingInformation(_ code: SecStaticCode) -> [String: Any]? {
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information)
                == errSecSuccess else { return nil }
        return information as? [String: Any]
    }
    #endif
}

#if LEVERAGE_PUBLIC_RELEASE && canImport(Sparkle)
@MainActor
private final class SparkleSession: NSObject, SPUUpdaterDelegate {
    private let target: AppUpdateInstaller.Target
    private let driver: FreshUpdateDriver
    private var updater: SPUUpdater!
    var isActive: Bool { updater.sessionInProgress }

    init(bundle: Bundle, target: AppUpdateInstaller.Target, authorize: @escaping AppUpdateInstaller.Authorization) {
        self.target = target
        driver = FreshUpdateDriver(bundle: bundle, target: target, authorize: authorize)
        super.init()
        updater = SPUUpdater(hostBundle: bundle, applicationBundle: bundle, userDriver: driver, delegate: self)
    }

    func start() throws {
        try updater.start()
        updater.automaticallyChecksForUpdates = false
        updater.automaticallyDownloadsUpdates = false
        updater.checkForUpdates()
    }

    func feedURLString(for updater: SPUUpdater) -> String? { target.feedURL.absoluteString }

    func updater(_ updater: SPUUpdater, shouldProceedWithUpdate item: SUAppcastItem, updateCheck: SPUUpdateCheck) throws {
        guard driver.matches(item) else { throw FreshUpdateDriver.invalidRelease }
    }

    func updaterShouldRelaunchApplication(_ updater: SPUUpdater) -> Bool { driver.authorizedToInstall }
}

@MainActor
private final class FreshUpdateDriver: SPUStandardUserDriver {
    private let target: AppUpdateInstaller.Target
    private let authorize: AppUpdateInstaller.Authorization
    private var matchedItem = false
    private(set) var authorizedToInstall = false

    static var invalidRelease: NSError {
        NSError(domain: "Leverage.AppUpdate", code: 1, userInfo: [
            NSLocalizedDescriptionKey: ShellCopy.updateNoLongerAvailable.text
        ])
    }

    init(bundle: Bundle, target: AppUpdateInstaller.Target, authorize: @escaping AppUpdateInstaller.Authorization) {
        self.target = target
        self.authorize = authorize
        super.init(hostBundle: bundle, delegate: nil)
    }

    func matches(_ item: SUAppcastItem) -> Bool {
        item.installationType == "application" && !item.isInformationOnlyUpdate && target.matches(version: item.versionString,
            displayVersion: item.displayVersionString, assetURL: item.fileURL,
            signedFeed: item.signingValidationStatus == .succeeded)
    }

    override func showUpdateFound(with item: SUAppcastItem, state: SPUUserUpdateState,
                                  reply: @escaping (SPUUserUpdateChoice) -> Void) {
        matchedItem = matches(item)
        guard matchedItem, state.stage != .installing else {
            reject(reply)
            return
        }
        super.showUpdateFound(with: item, state: state) { [weak self] choice in
            guard let self, choice == .install else { reply(choice); return }
            self.confirm(readyToInstall: false, reply)
        }
    }

    override func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        super.showReady(toInstallAndRelaunch: { [weak self] choice in
            // Sparkle treats dismissal at this stage as install-on-quit.
            guard let self, choice == .install else { reply(.skip); return }
            self.confirm(readyToInstall: true, reply)
        })
    }

    private func confirm(readyToInstall: Bool, _ reply: @escaping (SPUUserUpdateChoice) -> Void) {
        Task { [weak self] in
            guard let self else { reply(.skip); return }
            if self.matchedItem, await self.authorize(), self.matchedItem {
                self.authorizedToInstall = readyToInstall
                reply(.install)
            } else {
                self.reject(reply)
            }
        }
    }

    private func reject(_ reply: @escaping (SPUUserUpdateChoice) -> Void) {
        reply(.skip)
        Task { @MainActor in NSAlert(error: Self.invalidRelease).runModal() }
    }

    override func dismissUpdateInstallation() {
        matchedItem = false
        authorizedToInstall = false
        super.dismissUpdateInstallation()
    }
}
#endif
