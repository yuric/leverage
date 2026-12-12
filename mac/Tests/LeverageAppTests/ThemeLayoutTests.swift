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
        navigator.shortcut(.board)
        #expect(navigator.taskPresentation === original)
        #expect(navigator.openTaskID == task)
        #expect(navigator.boardFilter.projectID == project)
        #expect(navigator.savedViewID == view)
        navigator.shortcut(.chat)
        navigator.selectProject(nil)
        navigator.shortcut(.board)
        #expect(navigator.openTaskID == nil)
        #expect(FloatingNavigation.primary.map(\.place) == [.board, .agents, .chat, .needsYou])
        #expect(!FloatingNavigation.fits(.bar, in: CGSize(width: 860, height: 560)))
        #expect(FloatingNavigation.fits(.rail, in: CGSize(width: 1280, height: 800)))
    }
}
