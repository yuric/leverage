import AppKit
import Foundation
import LeverageKit
import LeverageTestSupport
import SwiftUI
import Testing

@testable import LeverageApp

/// OB-31 of docs/onboarding/PRD.md: when the first task is Done, its card on
/// the task board is scrolled into view.
@MainActor
@Suite("Setup spotlight scroll")
struct SetupSpotlightScrollTests {
    private func context(choice: SetupChoice) -> (ScreenContext, UUID) {
        let rig = ShellRig()
        rig.runtime.fakeSetupProgress.stored.value = choice
        let done = TaskSummary(id: UUID(), title: "Pocket to-do", state: .done)
        let tasks = [TaskSummary(id: UUID(), title: "A ready task", state: .ready),
                     TaskSummary(id: UUID(), title: "A working task", state: .working), done]
        rig.owner.script {
            $0.board = { Board(tasks: tasks.map { BoardTask(task: $0) }, asOfSeq: 5, reviewerSeatExists: true) }
            $0.seats = { SeatsList(seats: [], asOfSeq: 5) }
            $0.credentials = { CredentialsList(credentials: [], asOfSeq: 5) }
        }
        let context = ScreenContext(
            owner: rig.owner, feed: EventFeed(owner: rig.owner),
            health: HealthLineModel(owner: rig.owner, helper: rig.runtime.helper), runtime: rig.runtime)
        return (context, done.id)
    }

    private func scrollViews(in view: NSView) -> [NSScrollView] {
        (view as? NSScrollView).map { [$0] } ?? [] + view.subviews.flatMap { scrollViews(in: $0) }
    }

    /// The horizontal position of the board's scroll view in a window too narrow for every lane.
    private func lanesOffset(_ context: ScreenContext, wait: Duration) async -> CGFloat {
        let host = NSHostingView(rootView: BoardView().environment(context).frame(width: 520, height: 420))
        let window = NSWindow(
            contentRect: NSRect(x: -9000, y: -9000, width: 520, height: 420), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        await context.setup.load()
        await context.board.load()
        host.layoutSubtreeIfNeeded()
        _ = await ShellFixtures.eventually(timeout: wait) {
            host.layoutSubtreeIfNeeded()
            return scrollViews(in: host).contains { $0.contentView.bounds.origin.x > 0 }
        }
        return scrollViews(in: host).map { $0.contentView.bounds.origin.x }.max() ?? 0
    }

    @Test("OB-31 the finished first task's card is scrolled into view on the checklist, and nothing scrolls without it")
    func doneCardIsScrolledIntoView() async {
        let (checklist, _) = context(choice: .skipped)
        #expect(await lanesOffset(checklist, wait: .seconds(3)) > 0, "the Done lane is past the right edge of a narrow window")
        #expect(checklist.setup.presentation == .checklist)

        let (over, _) = context(choice: .finished)
        #expect(await lanesOffset(over, wait: .milliseconds(300)) == 0)
        #expect(over.setup.presentation == .none)
    }
}
