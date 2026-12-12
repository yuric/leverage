import Foundation
import Observation

/// One selection for both scenes. The saved ID is a request to restore at
/// launch, never proof that an appearance has loaded successfully (FR-005).
@MainActor
@Observable
final class ThemeSelection {
    private static let preferenceKey = "appThemeID"

    private(set) var appearance: AppAppearance
    private(set) var activeTheme: LoadedTheme?
    private(set) var activeFolder: ThemeEntry?
    private(set) var entries: [ThemeEntry] = []
    private(set) var problems: [URL: String] = [:]
    private(set) var notice: String?
    private(set) var scan = 0
    private(set) var pending: URL?

    private let defaults: UserDefaults
    private let discover: @MainActor () async -> [ThemeEntry]
    private let load: @MainActor (ThemeEntry) async throws -> LoadedTheme
    @ObservationIgnored private var restoreID: String?
    @ObservationIgnored private var latestScan = 0
    @ObservationIgnored private var loading: Task<Void, Never>?

    init(defaults: UserDefaults = .standard,
         discover: @escaping @MainActor () async -> [ThemeEntry] = {
             await ThemeLoader.discover(bundled: ThemeEntry.bundledRoot, local: ThemeEntry.localRoot)
         },
         load: @escaping @MainActor (ThemeEntry) async throws -> LoadedTheme = { try await ThemeLoader.load($0) }) {
        self.defaults = defaults
        self.discover = discover
        self.load = load
        let savedID = defaults.string(forKey: Self.preferenceKey)
        restoreID = savedID
        let base = defaults.string(forKey: AppAppearance.preferenceKey).flatMap(AppAppearance.init(rawValue:))
        appearance = savedID == nil ? base ?? .system : .system
    }

    /// Scan at startup and whenever the native Settings window opens. A
    /// rescan never swaps the artwork underneath someone who is working.
    func refresh() async {
        latestScan += 1
        let request = latestScan
        let folders = await discover()
        guard request == latestScan else { return }
        entries = folders
        problems = [:]
        scan = request
        if let activeFolder {
            notice = isCurrent(activeFolder) ? activeTheme?.warning : AppearanceSettingsCopy.changed.text
        }
        guard let restoreID else { return }
        self.restoreID = nil
        guard let entry = folders.first(where: { $0.problem == nil && $0.manifest?.id == restoreID }) else {
            notice = AppearanceSettingsCopy.unavailable.text
            return
        }
        await choose(entry, restoring: true)?.value
    }

    private func isCurrent(_ folder: ThemeEntry) -> Bool {
        entries.contains {
            $0.id == folder.id && $0.problem == nil && $0.manifest == folder.manifest && $0.revision == folder.revision
        }
    }

    func choose(_ standard: AppAppearance) {
        restoreID = nil
        loading?.cancel()
        pending = nil
        activeTheme = nil
        activeFolder = nil
        appearance = standard
        notice = nil
        defaults.set(standard.rawValue, forKey: AppAppearance.preferenceKey)
        defaults.removeObject(forKey: Self.preferenceKey)
    }

    /// Record the intent synchronously. Only the latest successful load may
    /// update either preference, even when an earlier decoder ignores cancellation.
    @discardableResult
    func choose(_ entry: ThemeEntry, restoring: Bool = false) -> Task<Void, Never>? {
        guard entry.problem == nil, let manifest = entry.manifest,
              let base = AppAppearance(rawValue: manifest.base), isCurrent(entry) else { return nil }
        restoreID = nil
        loading?.cancel()
        pending = entry.id
        problems[entry.id] = nil
        loading = Task {
            defer { if !Task.isCancelled { pending = nil } }
            do {
                let theme = try await load(entry)
                guard !Task.isCancelled else { return }
                guard isCurrent(entry) else {
                    notice = AppearanceSettingsCopy.retry.text
                    return
                }
                activeTheme = theme
                activeFolder = entry
                appearance = base
                notice = theme.warning
                defaults.set(base.rawValue, forKey: AppAppearance.preferenceKey)
                defaults.set(manifest.id, forKey: Self.preferenceKey)
            } catch {
                guard !Task.isCancelled else { return }
                problems[entry.id] = error.localizedDescription
                if restoring { notice = AppearanceSettingsCopy.unavailable.text }
            }
        }
        return loading
    }
}
