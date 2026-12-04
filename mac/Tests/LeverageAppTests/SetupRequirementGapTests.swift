import AppKit
import Foundation
import LeverageKit
import LeverageTestSupport
import SwiftUI
import Testing

@testable import LeverageApp

private typealias Fixtures = AgentFixtures

/// Requirements of docs/onboarding/PRD.md that the other Setup suites assert
/// only in part: what the screens say and which controls they offer, read
/// through the accessibility tree, and the review criterion of a task of the
/// owner's own. Each test uses the existing fixtures and changes none.
@MainActor
@Suite("Setup requirement gaps")
struct SetupRequirementGapTests {
    /// Lets the hosted view settle, then runs `check` until it holds or time is up.
    private func settle(_ host: NSView, _ check: @MainActor () -> Bool) async -> Bool {
        await ShellFixtures.eventually(timeout: .seconds(3)) {
            host.layoutSubtreeIfNeeded()
            return check()
        }
    }

    // MARK: OB-10

    @Test("OB-10 Welcome says what Leverage does, shows the three pictures and the five minutes and two subscriptions")
    func welcomeScreen() async throws {
        let rig = await AssistantRig.make()
        #expect(rig.model.screen == .welcome)
        let (window, host) = ProbeWindow.host(SetupAssistantScenes.view(rig.model, dark: false))
        defer { window.close() }
        #expect(await settle(host) { AXProbe.contains(SetupAssistantCopy.welcomeBody.text, in: host) })
        for line in [
            SetupAssistantCopy.snapAddTitle, .snapAddBody, .snapPairTitle, .snapPairBody, .snapAskTitle, .snapAskBody,
        ] {
            #expect(AXProbe.contains(line.text, in: host), "\(line.text)")
        }
        #expect(AXProbe.contains("Setup takes about five minutes. You need two AI subscriptions you already pay for.", in: host))
        #expect(AXProbe.control(SetupAssistantCopy.getStarted.text, in: host) != nil)
    }

    // MARK: OB-12

    @Test("OB-12 each login tile names the tool it runs in, and only Gemini's says it does not review yet")
    func tilesNameTheirTool() async throws {
        let rig = await AssistantRig.make()
        rig.model.next()
        #expect(rig.model.screen == .firstLogin)
        let (window, host) = ProbeWindow.host(SetupAssistantScenes.view(rig.model, dark: false))
        defer { window.close() }
        #expect(await settle(host) { AXProbe.contains(SetupAssistantCopy.firstLoginTitle.text, in: host) })
        let notReviewing = "Builds, but does not review yet"
        var gemini = 0
        for provider in [Provider.claude, .codex, .gemini, .grok] {
            let runsIn = SetupAssistantCopy.runsIn.filled(["tool": ProviderNames.tool(provider)])
            let tile = try #require(
                AXProbe.all(in: host).first {
                    AXProbe.role($0) == NSAccessibility.Role.button.rawValue && AXProbe.text(of: $0).contains(runsIn)
                }, "the \(provider) tile names \(runsIn)")
            let text = AXProbe.text(of: tile)
            #expect(text.contains(notReviewing) == (provider == .gemini), "\(provider): \(text)")
            gemini += text.contains(notReviewing) ? 1 : 0
        }
        #expect(gemini == 1)
    }

    // MARK: OB-16

    @Test("OB-16 with one provider the Agents screen says again that finished work will wait for a review")
    func agentsScreenWithOneProvider() async throws {
        let one = await AssistantRig.make(credentials: SetupFixtures.oneLogin, choice: .started)
        one.model.continueWithOne()
        #expect(one.model.screen == .agents)
        let (window, host) = ProbeWindow.host(SetupAssistantScenes.view(one.model, dark: false))
        defer { window.close() }
        #expect(await settle(host) { AXProbe.contains(SetupAssistantCopy.agentsTitle.text, in: host) })
        #expect(AXProbe.contains(SetupAssistantCopy.oneProviderNote.text, in: host))
        #expect(SetupAssistantCopy.oneProviderNote.text.contains("finished work will wait in Needs you"))

        let two = await AssistantRig.twoLogins()
        #expect(two.model.screen == .agents)
        let (otherWindow, other) = ProbeWindow.host(SetupAssistantScenes.view(two.model, dark: false))
        defer { otherWindow.close() }
        #expect(await settle(other) { AXProbe.contains(SetupAssistantCopy.agentsTitle.text, in: other) })
        #expect(!AXProbe.contains(SetupAssistantCopy.oneProviderNote.text, in: other), "two providers need no such line")
    }

    // MARK: OB-17

    @Test("OB-17 a task of the owner's own goes with one criterion for each line and the review as the last")
    func ownTaskEndsWithTheReview() async throws {
        let rig = await AssistantRig.make(
            credentials: SetupFixtures.twoLogins, seats: SetupFixtures.twoAgents, choice: .started)
        rig.owner.script {
            $0.addTask = { _, key in .completed(TaskCreatedResult(taskID: UUID()), key: key.value, command: .addTask) }
            $0.completeContract = { _, _, key in Fixtures.plain(.completeContract, key: key) }
        }
        rig.model.toggleWriteOwn()
        rig.model.ownTitle = "Fix the totals"
        rig.model.ownCriteria = "Totals match\nThe export opens"
        await rig.model.send()
        let sent = try #require(Fixtures.calls(rig.owner, .completeContract).first)
        #expect(sent.body?["criteria"]?.arrayValue?.compactMap { $0["text"]?.stringValue } == [
            "Totals match", "The export opens", AddTaskCopy.reviewCriterion.text,
        ])
    }

    // MARK: OB-19

    @Test("OB-19 Set up later is on every screen and closes the assistant onto the task board with the checklist")
    func setUpLaterOnEveryScreen() async throws {
        let makers: [(SetupAssistantModel.Screen, () async -> AssistantRig)] = [
            (.welcome, { await AssistantRig.make() }),
            (.firstLogin, {
                let rig = await AssistantRig.make()
                rig.model.next()
                return rig
            }),
            (.secondLogin, { await AssistantRig.make(credentials: SetupFixtures.oneLogin, choice: .started) }),
            (.agents, { await AssistantRig.twoLogins() }),
            (.firstTask, {
                await AssistantRig.make(
                    credentials: SetupFixtures.twoLogins, seats: SetupFixtures.twoAgents, choice: .started)
            }),
        ]
        for (screen, make) in makers {
            let rig = await make()
            rig.navigator.show(.needsYou)
            #expect(rig.model.screen == screen)
            let (window, host) = ProbeWindow.host(SetupAssistantScenes.view(rig.model, dark: false))
            defer { window.close() }
            #expect(await settle(host) { AXProbe.control(SetupAssistantCopy.setUpLater.text, in: host) != nil }, "\(screen)")
            let later = try #require(AXProbe.control(SetupAssistantCopy.setUpLater.text, in: host))
            #expect(AXProbe.press(later), "\(screen)")
            #expect(await settle(host) { rig.setup.presentation == .checklist }, "\(screen)")
            #expect(rig.navigator.place == .board, "\(screen)")
            #expect(rig.store.stored.value == .skipped, "\(screen)")
        }
    }

    @Test("OB-19 Skip, take me to the task board is on the last screen and does the same")
    func skipOnTheLastScreen() async throws {
        let rig = await AssistantRig.make(
            credentials: SetupFixtures.twoLogins, seats: SetupFixtures.twoAgents, choice: .started)
        rig.navigator.show(.agents)
        #expect(rig.model.screen == .firstTask)
        let (window, host) = ProbeWindow.host(SetupAssistantScenes.view(rig.model, dark: false))
        defer { window.close() }
        #expect(await settle(host) { AXProbe.control(SetupAssistantCopy.skipToBoard.text, in: host) != nil })
        let skip = try #require(AXProbe.control(SetupAssistantCopy.skipToBoard.text, in: host))
        #expect(AXProbe.press(skip))
        #expect(await settle(host) { rig.setup.presentation == .checklist })
        #expect(rig.navigator.place == .board)
        #expect(rig.store.stored.value == .skipped)
        #expect(Fixtures.calls(rig.owner, .addTask).isEmpty, "nothing was sent")
    }

    // MARK: OB-20, OB-21 and OB-22

    private final class Presses: @unchecked Sendable {
        var showMe = 0, hide = 0, finish = 0
    }

    private func hostCard(_ facts: SetupModel.Facts, cards: [BoardCard] = [], _ presses: Presses) -> (ProbeWindow, NSView) {
        ProbeWindow.host(
            SetupChecklistCard(
                content: SetupChecklistContent(facts: facts, cards: cards), showMe: { presses.showMe += 1 },
                hide: { presses.hide += 1 }, finish: { presses.finish += 1 }),
            width: 1000, height: 360)
    }

    @Test("OB-20 OB-22 the card offers Show me on the one current step, and Hide this ends setup at any point")
    func cardControls() async throws {
        for (name, facts) in [
            ("fresh", SetupPoints.fresh), ("two logins", SetupPoints.twoLogins), ("agents", SetupPoints.agents),
        ] {
            let presses = Presses()
            let (window, host) = hostCard(facts, presses)
            defer { window.close() }
            #expect(await settle(host) { AXProbe.control(SetupChecklistCopy.hide.text, in: host) != nil }, Comment(rawValue: name))
            let buttons = AXProbe.all(in: host).filter {
                AXProbe.role($0) == NSAccessibility.Role.button.rawValue
                    && (AXProbe.label($0) == SetupChecklistCopy.showMe.text || AXProbe.title($0) == SetupChecklistCopy.showMe.text)
            }
            #expect(buttons.count == 1, "\(name): Show me is on the current step only")
            #expect(AXProbe.press(try #require(buttons.first)), Comment(rawValue: name))
            #expect(presses.showMe == 1, Comment(rawValue: name))
            #expect(AXProbe.press(try #require(AXProbe.control(SetupChecklistCopy.hide.text, in: host))), Comment(rawValue: name))
            #expect(presses.hide == 1, Comment(rawValue: name))
        }
    }

    @Test("OB-21 while the last step is current the card has no Show me, and shows what the task is doing")
    func lastStepHasNoButton() async throws {
        let presses = Presses()
        let card = BoardCard(
            task: SetupPoints.task(.working), seatNames: [Fixtures.builderID: "Claude, Personal"], reviewerSeatExists: true)
        let (window, host) = hostCard(SetupPoints.running, cards: [card], presses)
        defer { window.close() }
        #expect(await settle(host) { AXProbe.contains("Claude, Personal is building", in: host) })
        #expect(AXProbe.control(SetupChecklistCopy.showMe.text, in: host) == nil)
        #expect(AXProbe.control(SetupChecklistCopy.hide.text, in: host) != nil, "Hide this is still there")
    }

    @Test("OB-22 with all four steps done the card is one line with Finish setup, which ends setup")
    func finishedStrip() async throws {
        let presses = Presses()
        let (window, host) = hostCard(SetupPoints.done, presses)
        defer { window.close() }
        #expect(await settle(host) { AXProbe.control(SetupChecklistCopy.finishSetup.text, in: host) != nil })
        #expect(AXProbe.contains("Setup is finished.", in: host))
        #expect(!AXProbe.contains(SetupChecklistCopy.title.text, in: host), "the card's four steps are gone")
        #expect(AXProbe.control(SetupChecklistCopy.hide.text, in: host) == nil)
        #expect(AXProbe.press(try #require(AXProbe.control(SetupChecklistCopy.finishSetup.text, in: host))))
        #expect(presses.finish == 1)
        #expect(presses.hide == 0)
    }

    // MARK: OB-40

    private func addCredentialHost(logins: [CredentialWithReading], choice: SetupChoice) async -> (ScreenContext, NSWindow, NSView) {
        let rig = ShellRig()
        rig.runtime.fakeSetupProgress.stored.value = choice
        rig.owner.script {
            $0.credentials = { CredentialsList(credentials: logins, asOfSeq: 5) }
            $0.seats = { SeatsList(seats: [], asOfSeq: 5) }
            $0.board = { SetupFixtures.board(asOfSeq: 5) }
        }
        let context = ScreenContext(
            owner: rig.owner, feed: EventFeed(owner: rig.owner),
            health: HealthLineModel(owner: rig.owner, helper: rig.runtime.helper), runtime: rig.runtime)
        await context.setup.load()
        let (window, host) = ProbeWindow.host(
            AddCredentialSheet(finish: {}).environment(context), width: 480, height: 640)
        return (context, window, host)
    }

    @Test("OB-40 on the checklist with one provider added, Add credential's first step asks for a different provider")
    func addCredentialSheetAsksForAnotherProvider() async {
        let hint = "Pick a different provider from Claude, so one agent can review the other’s work."
        let cases: [(String, [CredentialWithReading], SetupChoice, Bool)] = [
            ("one provider on the checklist", [SetupPoints.claude], .skipped, true),
            ("two logins of one provider", [SetupPoints.claude, SetupPoints.claudeWork], .skipped, true),
            ("two providers", [SetupPoints.claude, SetupPoints.codex], .skipped, false),
            ("no login", [], .skipped, false),
            ("setup is over", [SetupPoints.claude], .finished, false),
        ]
        for (name, logins, choice, shown) in cases {
            let (context, window, host) = await addCredentialHost(logins: logins, choice: choice)
            defer {
                window.contentView = nil
                window.close()
                context.feed.stop()
            }
            if shown {
                #expect(await settle(host) { AXProbe.contains(hint, in: host) }, "\(name): the hint is drawn")
            } else {
                #expect(await settle(host) { AXProbe.contains(CredentialsCopy.sheetTitle.text, in: host) }, "\(name): the sheet opens")
                #expect(!AXProbe.contains("Pick a different provider", in: host), "\(name): no hint")
            }
        }
    }
}
