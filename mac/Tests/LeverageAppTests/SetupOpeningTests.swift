import AppKit
import Foundation
import LeverageKit
import LeverageTestSupport
import SwiftUI
import Testing

@testable import LeverageApp

private typealias Fixtures = AgentFixtures

/// OB-7 and OB-8 of docs/onboarding/PRD.md, on the cases the model tests next
/// to them leave out: the checklist, and what the signed-in window draws.
@MainActor
@Suite("Setup opening")
struct SetupOpeningTests {
    // MARK: OB-7

    @Test("OB-7 on the checklist, steps turning true move no screen and keep the checklist until the owner ends it")
    func checklistStepsDoNotMoveTheOwner() async {
        let owner = SetupFixtures.emptyOwner()
        let store = FakeSetupProgressStore(stored: .skipped)
        let setup = SetupModel(api: owner, store: store)
        await setup.load()
        #expect(setup.presentation == .checklist)
        let navigator = Navigator()
        navigator.show(.credentials)
        let saved = store.saves.value

        owner.script {
            $0.credentials = { SetupFixtures.twoLogins }
            $0.seats = { SetupFixtures.twoAgents }
            $0.board = { SetupFixtures.board([SetupFixtures.task("Pocket to-do", .done)]) }
        }
        await setup.load()
        #expect(setup.facts.allDone)
        #expect(setup.presentation == .checklist)
        #expect(navigator.place == .credentials)
        #expect(navigator.openTaskID == nil)
        #expect(!navigator.isAddTaskPresented)
        #expect(store.saves.value == saved, "nothing is kept until the owner hides the card or finishes setup")
    }

    @Test("OB-7 in the assistant, steps turning true leave its screen and the window's tab where they were")
    func assistantStaysOnItsScreen() async {
        let rig = await AssistantRig.make()
        #expect(rig.model.screen == .welcome)
        rig.owner.script {
            $0.credentials = { SetupFixtures.twoLogins }
            $0.seats = { SetupFixtures.twoAgents }
        }
        await rig.setup.load()
        #expect(rig.setup.facts.isDone(.logins) && rig.setup.facts.isDone(.agents))
        #expect(rig.model.screen == .welcome)
        #expect(rig.navigator.place == .agents)
        #expect(rig.setup.presentation == .assistant)
    }

    // MARK: OB-8

    private func context(_ owner: FakeOwnerAPI, choice: SetupChoice = .notChosen) -> ScreenContext {
        let rig = ShellRig()
        rig.runtime.fakeSetupProgress.stored.value = choice
        return ScreenContext(
            owner: owner, feed: EventFeed(owner: owner),
            health: HealthLineModel(owner: owner, helper: rig.runtime.helper), runtime: rig.runtime)
    }

    /// True when the window draws more than one flat colour.
    private func windowDraws(_ context: ScreenContext) -> Bool {
        let host = NSHostingView(rootView: AppShell(context: context, settingsAreOpen: false, signOut: {})
            .frame(width: 1000, height: 700).background(Color.white))
        let window = NSWindow(
            contentRect: NSRect(x: -9000, y: -9000, width: 1000, height: 700), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return false }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        guard let data = bitmap.bitmapData else { return false }
        let pixel = max(1, bitmap.bitsPerPixel / 8)
        for row in 0..<bitmap.pixelsHigh {
            let line = data + row * bitmap.bytesPerRow
            for column in 0..<bitmap.pixelsWide {
                let at = line + column * pixel
                for byte in 0..<pixel where at[byte] != data[byte] { return true }
            }
        }
        return false
    }

    @Test("OB-8 the signed-in window draws nothing before the first read answers, then the app or the assistant")
    func nothingBeforeTheFirstRead() async {
        let answering = SetupFixtures.emptyOwner()
        let first = context(answering)
        #expect(first.setup.presentation == .undecided)
        #expect(!windowDraws(first), "no app and no assistant while the first read has not answered")

        await first.setup.load()
        #expect(first.setup.presentation == .assistant)
        #expect(windowDraws(first))

        let kept = context(SetupFixtures.emptyOwner(), choice: .skipped)
        #expect(!windowDraws(kept))
        await kept.setup.load()
        #expect(kept.setup.presentation == .checklist)
        #expect(windowDraws(kept))
    }

    @Test("OB-8 when the first read fails the app shows as it is, and a later read brings the checklist, never the assistant")
    func failedFirstReadShowsTheApp() async {
        let owner = FakeOwnerAPI()
        let failed = context(owner)
        #expect(!windowDraws(failed))
        await failed.setup.load()
        #expect(failed.setup.presentation == .none)
        #expect(windowDraws(failed), "the app shows as it is")

        owner.script {
            $0.credentials = { CredentialsList(credentials: [], asOfSeq: 3) }
            $0.seats = { SeatsList(seats: [], asOfSeq: 3) }
            $0.board = { SetupFixtures.board(asOfSeq: 3) }
        }
        await failed.setup.load()
        #expect(failed.setup.presentation == .checklist)
        #expect(failed.setup.presentation != .assistant)
    }
}
