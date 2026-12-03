import AppKit
import Foundation
import LeverageKit
import LeverageTestSupport
import SwiftUI
import Testing

@testable import LeverageApp

/// OB-31 of docs/onboarding/PRD.md: when the first task is Done, its card on
/// the task board is scrolled into view and lit.
@MainActor
@Suite("Setup spotlight scroll")
struct SetupSpotlightScrollTests {
    private let taskID = SetupPoints.taskID

    private func summary(_ title: String, _ state: TaskState, id: UUID = UUID()) -> BoardTask {
        BoardTask(task: TaskSummary(id: id, title: title, state: state))
    }

    private func screenFrame(_ view: NSView) -> CGRect {
        guard let window = view.window else { return .zero }
        return window.convertToScreen(view.convert(view.bounds, to: nil))
    }

    private func frame(of element: NSObject) -> CGRect? {
        (element.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue
    }

    private func scrollViews(in view: NSView) -> [NSScrollView] {
        var found: [NSScrollView] = []
        if let scroll = view as? NSScrollView { found.append(scroll) }
        for sub in view.subviews { found += scrollViews(in: sub) }
        return found
    }

    @Test("OB-31 when the first task reaches Done its card is scrolled wholly into the board and is the lit control")
    func doneCardIsScrolledIntoViewAndLit() async throws {
        let rig = ShellRig()
        rig.runtime.fakeSetupProgress.stored.value = .skipped
        let others = (0..<4).map { summary("Other task \($0)", .ready) }
        let working = [summary("Pocket to-do", .working, id: taskID)] + others
        let finished = [summary("Pocket to-do", .done, id: taskID)] + others
        let board = Locked(working)
        rig.owner.script {
            $0.credentials = { SetupFixtures.twoLogins }
            $0.seats = { SetupFixtures.twoAgents }
            $0.board = { SetupFixtures.board(board.value, asOfSeq: 5) }
        }
        let context = ScreenContext(
            owner: rig.owner, feed: EventFeed(owner: rig.owner),
            health: HealthLineModel(owner: rig.owner, helper: rig.runtime.helper), runtime: rig.runtime)
        let (window, host) = ProbeWindow.host(
            AppShell(context: context, settingsAreOpen: false, signOut: {}).frame(width: 900, height: 560),
            width: 900, height: 560)
        defer { window.close() }
        func settle(_ condition: @MainActor () -> Bool) async -> Bool {
            await ShellFixtures.eventually(timeout: .seconds(5)) { host.layoutSubtreeIfNeeded(); return condition() }
        }

        // The checklist is at its last step: two providers, their agents, a task still running.
        #expect(await settle { context.setup.presentation == .checklist })
        #expect(context.setup.facts.current == .done)
        #expect(await settle { context.board.cards.contains { $0.id == taskID } })
        #expect(SetupGuide.visibleNote(context.setup, navigator: context.navigator)?.target != .doneTask, "while the task runs nothing is lit")
        let lanes = try #require(scrollViews(in: host).max { $0.documentView?.frame.width ?? 0 < $1.documentView?.frame.width ?? 0 })
        let before = lanes.contentView.bounds.origin.x

        // The task reaches Done.
        board.value = finished
        await context.board.load()
        await context.setup.load()
        #expect(context.setup.facts.doneTask?.id == taskID)
        let note = try #require(SetupGuide.visibleNote(context.setup, navigator: context.navigator))
        #expect(note.target == .doneTask, "the guide's next note lights the Done card")
        #expect(note.title == SetupChecklistCopy.finishedNoteTitle.text)
        #expect(await settle { lanes.contentView.bounds.origin.x > before }, "the lanes scrolled to the card: \(before) -> \(lanes.contentView.bounds) doc \(String(describing: lanes.documentView?.frame)) frame \(lanes.frame)")

        let viewport = screenFrame(lanes)
        let card = try #require(AXProbe.all(in: host).first {
            AXProbe.label($0)?.contains("Pocket to-do") == true && (frame(of: $0).map { !$0.isEmpty } ?? false)
                && AXProbe.role($0) != NSAccessibility.Role.staticText.rawValue
        }, "the Done card is on the board: \(AXProbe.texts(in: host))")
        let box = try #require(frame(of: card))
        #expect(viewport.insetBy(dx: -1, dy: -1).contains(box), "card \(box) lies wholly inside the viewport \(viewport)")
    }
}
