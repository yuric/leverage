import Foundation
import Testing

@testable import LeverageApp

@MainActor @Suite("Optional theme layouts (FR-005)")
struct ThemeLayoutTests {
    @Test("layout is opt-in per stable theme ID, including after relaunch")
    func preference() async throws {
        let suite = "layout-test-\(UUID())"
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let model = ThemeSelection(defaults: prefs)
        await model.refresh()
        let blue = try #require(model.entries.first { $0.manifest?.id == "deep-blue" })
        await model.choose(blue)?.value
        #expect(model.layout == ThemeLayout())
        #expect(model.availableLayout.navigation == .bar)
        model.useLayout(true)
        #expect(model.layout.navigation == .bar)
        let reopened = ThemeSelection(defaults: prefs)
        await reopened.refresh()
        #expect(reopened.layout.navigation == .bar)
        reopened.choose(.dark)
        #expect(reopened.layout == ThemeLayout())
        await reopened.choose(blue)?.value
        #expect(reopened.layout.navigation == .bar)
        reopened.useLayout(false)
        #expect(reopened.activeTheme?.manifest.id == "deep-blue")
        #expect(reopened.layout == ThemeLayout())
    }

    @Test("only the installed version, valid options and unique link IDs resolve")
    func links() throws {
        func layout(_ json: String) throws -> ThemeLayout {
            try JSONDecoder().decode(ThemeLinks.self, from: Data(json.utf8)).layout
        }
        let rail = #"{"id":"floating-navigation","version":1,"style":"rail"}"#
        #expect(try layout("[null,42,\(rail),{}]").navigation == .rail)
        #expect(try layout("[\(rail),\(rail)]") == ThemeLayout())
        #expect(try layout(#"[{"id":"floating-navigation","version":2,"style":"bar"}]"#) == ThemeLayout())
        #expect(try layout(#"[{"id":"floating-navigation","version":1,"style":"invalid"}]"#) == ThemeLayout())
        #expect(try layout(#"[{"id":"floating-navigation","version":1,"style":"bar","url":"remote"}]"#) == ThemeLayout())
        #expect(try layout("{}") == ThemeLayout())
    }

    @Test("shortcut navigation preserves a task, project and saved view on return")
    func navigation() {
        let navigator = Navigator()
        let project = UUID(), task = UUID(), view = UUID()
        navigator.selectProject(project)
        navigator.selectSavedView(view)
        navigator.open(task: task)
        let original = navigator.taskPresentation
        navigator.shortcut(.needsYou)
        #expect(navigator.place == .needsYou && navigator.openTaskID == nil)
        navigator.open(inboxItem: UUID())
        navigator.closeInboxItem()
        navigator.shortcut(.board)
        #expect(navigator.taskPresentation === original)
        #expect(navigator.openTaskID == task)
        #expect(navigator.boardFilter.projectID == project)
        #expect(navigator.savedViewID == view)
        // Shrinking the window or disabling shortcuts leaves only the sidebar.
        navigator.shortcut(.chat)
        navigator.selectBoard()
        #expect(navigator.taskPresentation === original)
        #expect(navigator.savedViewID == view)
        navigator.shortcut(.chat)
        navigator.selectProject(nil)
        navigator.shortcut(.board)
        #expect(navigator.openTaskID == nil)
        #expect(FloatingNavigation.primary.map(\.place) == [.board, .agents, .chat, .needsYou])
        #expect(!FloatingNavigation.fits(.bar, in: CGSize(width: 860, height: 560)))
        #expect(FloatingNavigation.fits(.rail, in: CGSize(width: 1280, height: 800)))
    }

    @Test("Command-K can take a shortcut to Needs you and return to a task in a saved view")
    func keyboard() async throws {
        let rig = ShellRig()
        let context = rig.context(subscriptionAccount: nil)
        let navigator = context.navigator
        let task = UUID(), view = UUID()
        navigator.selectSavedView(view)
        navigator.open(task: task)
        for place in [Navigator.Place.needsYou, .needsYou, .board] {
            let menu = CommandMenuModel(context: context)
            let command = try #require(menu.entries.first { $0.destination == .screen(place) })
            await menu.perform(command, usingShortcuts: true)
            #expect(navigator.place == place)
        }
        #expect(navigator.openTaskID == task)
        #expect(navigator.savedViewID == view)
    }

    @Test("without a shortcut return, the Task board command leaves the saved view")
    func standardBoard() async throws {
        let rig = ShellRig()
        let context = rig.context(subscriptionAccount: nil)
        context.navigator.selectSavedView(UUID())
        context.navigator.show(.agents)
        let menu = CommandMenuModel(context: context)
        let command = try #require(menu.entries.first { $0.destination == .screen(.board) })
        await menu.perform(command, usingShortcuts: true)
        #expect(context.navigator.savedViewID == nil)
    }

    @Test("Orbit and local folders compose links independently of each other and of navigation")
    func linkedOrbit() async throws {
        let catalog = await ThemeLoader.discover(bundled: ThemeEntry.bundledRoot, local: ThemeEntry.localRoot)
        let entry = try #require(catalog.first { $0.manifest?.id == "orbit" })
        let orbit = try await ThemeLoader.load(entry)
        let links = try #require(orbit.manifest.capabilities)
        #expect(!links.skipped)
        #expect(links.layout == ThemeLayout(navigation: .rail, agentGlobe: true, floatingChat: true))

        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let local = folder.appending(path: "Dusk")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        let json = try String(contentsOf: entry.folder.appending(path: "theme.json"), encoding: .utf8)
            .replacingOccurrences(of: #""orbit""#, with: #""dusk""#)
            .replacingOccurrences(of: #""Orbit""#, with: #""Dusk""#)
            .replacingOccurrences(of: #""style": "rail""#, with: #""style": "invalid""#)
        try Data(json.utf8).write(to: local.appending(path: "theme.json"))
        for asset in [orbit.manifest.preview, orbit.manifest.artwork] {
            try FileManager.default.copyItem(at: entry.folder.appending(path: asset), to: local.appending(path: asset))
        }
        let suite = "layout-test-\(UUID())"
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let model = ThemeSelection(defaults: prefs, discover: {
            await ThemeLoader.discover(bundled: folder.appending(path: "Absent"), local: folder)
        })
        await model.refresh()
        let dusk = try #require(model.entries.first { $0.manifest?.id == "dusk" })
        await model.choose(dusk)?.value
        #expect(model.activeTheme?.manifest.capabilities?.skipped == true)
        #expect(model.layout == ThemeLayout())
        model.useLayout(true)
        #expect(model.layout == ThemeLayout(agentGlobe: true, floatingChat: true))
        let mixed = #"[{"id":"agent-globe","version":1},{"id":"floating-chat","version":1,"send":true}]"#
        let parsed = try JSONDecoder().decode(ThemeLinks.self, from: Data(mixed.utf8))
        #expect(parsed.skipped && parsed.layout == ThemeLayout(agentGlobe: true))
    }

    @Test("Watercolor and alternate row styles require valid density and surface")
    func linkedRows() async throws {
        let catalog = await ThemeLoader.discover(bundled: ThemeEntry.bundledRoot, local: ThemeEntry.localRoot)
        let entry = try #require(catalog.first { $0.manifest?.id == "watercolor" })
        let theme = try await ThemeLoader.load(entry)
        #expect(theme.manifest.capabilities?.layout == ThemeLayout(expandableRows: true, solidRows: true))
        func rows(_ density: String, _ surface: String) throws -> ThemeLayout {
            let json = #"[{"id":"expandable-task-rows","version":1,"density":"\#(density)","surface":"\#(surface)"}]"#
            return try JSONDecoder().decode(ThemeLinks.self, from: Data(json.utf8)).layout
        }
        #expect(try rows("compact", "glass") == ThemeLayout(expandableRows: true, compactRows: true))
        #expect(try rows("small", "glass") == ThemeLayout())
        #expect(try rows("regular", "web") == ThemeLayout())
    }
}
