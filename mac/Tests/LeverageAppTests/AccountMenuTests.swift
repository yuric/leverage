import AppKit
import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageApp

@MainActor
@Suite("Account menu")
struct AccountMenuTests {
    @Test("a kept session reads the owner's email once and clears it at sign out")
    func readsIdentityInKeptSession() async throws {
        let rig = ShellRig()
        rig.scriptSignIn(ownerExists: true)
        let calls = Locked(0)
        rig.owner.script {
            $0.ownerIdentity = {
                calls.update { $0 += 1 }
                return OwnerSessionIdentity(emailAddress: ShellFixtures.madeUpEmail, asOfSeq: 12)
            }
        }
        try rig.runtime.sessions.save(ShellFixtures.madeUpSessionToken)
        let model = rig.makeModel()
        await model.launch()
        let context = try #require(model.screens)

        await context.loadOwnerIdentity()
        await context.loadOwnerIdentity()
        #expect(context.ownerEmail == ShellFixtures.madeUpEmail)
        #expect(calls.value == 1)

        await model.signOut()
        #expect(model.screens == nil)
        #expect(try rig.runtime.sessions.load() == nil)
    }

    @Test("opening the menu can retry a failed identity read")
    func retriesIdentity() async throws {
        let rig = ShellRig()
        rig.scriptSignIn(ownerExists: true)
        let calls = Locked(0)
        rig.owner.script {
            $0.ownerIdentity = {
                calls.update { $0 += 1 }
                if calls.value == 1 { throw URLError(.notConnectedToInternet) }
                return OwnerSessionIdentity(emailAddress: ShellFixtures.madeUpEmail, asOfSeq: 12)
            }
        }
        try rig.runtime.sessions.save(ShellFixtures.madeUpSessionToken)
        let model = rig.makeModel()
        await model.launch()
        let context = try #require(model.screens)

        await context.loadOwnerIdentity()
        #expect(context.ownerEmail == nil)
        #expect(model.isSignedIn)
        await context.loadOwnerIdentity()
        #expect(context.ownerEmail == ShellFixtures.madeUpEmail)
    }

    @Test("a delayed 401 from an old identity read leaves the new session signed in")
    func oldIdentityReadCannotEndNewSession() async throws {
        let rig = ShellRig()
        rig.scriptSignIn(ownerExists: true)
        let started = Locked(false)
        let (release, request) = AsyncStream<Void>.makeStream()
        rig.owner.script {
            $0.ownerIdentity = {
                started.update { $0 = true }
                for await _ in release {}
                throw ShellFixtures.unauthenticated()
            }
        }
        try rig.runtime.sessions.save(ShellFixtures.madeUpSessionToken)
        let model = rig.makeModel()
        await model.launch()
        let previous = try #require(model.screens)
        let read = Task { await previous.loadOwnerIdentity() }
        defer { request.finish() }
        try #require(await ShellFixtures.eventually { started.value })

        await model.signOut()
        let signIn = try #require(model.signIn)
        signIn.email = ShellFixtures.madeUpEmail
        signIn.password = ShellFixtures.madeUpPassword
        await signIn.submit()
        let current = try #require(model.screens)

        request.finish()
        await read.value
        #expect(model.screens === current)
        #expect(model.isSignedIn)
    }

    @Test("the identity read observes a server-ended session")
    func respectsSessionExpiry() async throws {
        let rig = ShellRig()
        rig.scriptSignIn(ownerExists: true)
        rig.owner.script {
            $0.ownerIdentity = { throw ShellFixtures.unauthenticated() }
        }
        try rig.runtime.sessions.save(ShellFixtures.madeUpSessionToken)
        let model = rig.makeModel()
        await model.launch()
        let context = try #require(model.screens)

        await context.loadOwnerIdentity()
        #expect(model.phase == .signIn)
        #expect(model.screens == nil)
        #expect(try rig.runtime.sessions.load() == nil)
    }
}

/// The menu itself (FR-002 to FR-004): its items, the Subscription entry,
/// the ⌘ , shortcut, and what each choice runs. Popping it up and
/// moving through it with the keyboard need a person.
@MainActor
@Suite("Account menu items")
struct AccountMenuItemsTests {
    @Test("the menu lists the email and the plan with its price, then Subscription, Settings ⌘ , and Sign out")
    func items() {
        let menu = AccountMenuAnchor().makeMenu(title: ShellFixtures.madeUpEmail, planLine: "Plus, $20 a month")
        #expect(menu.items.map(\.title) == [
            ShellFixtures.madeUpEmail, "Plus, $20 a month", ShellCopy.subscription.text, ShellCopy.settings.text, "",
            ShellCopy.signOut.text,
        ])
        #expect(menu.items[0].isSectionHeader)
        #expect(!menu.items[1].isEnabled)
        #expect(menu.items[1].action == nil)
        #expect(menu.items[4].isSeparatorItem)
        #expect(!menu.autoenablesItems)
        #expect(menu.items[2].isEnabled)
        #expect(menu.items[2].action != nil)
        #expect(menu.items[2].keyEquivalent.isEmpty)
        #expect(menu.items[3].isEnabled)
        #expect(menu.items[3].keyEquivalent == ",")
        #expect(menu.items[3].keyEquivalentModifierMask == .command)
        #expect(menu.items[5].isEnabled)
        #expect(menu.items[5].keyEquivalent.isEmpty)
    }

    @Test("the plan line follows the subscription while the menu is open")
    func planLineUpdates() {
        let anchor = AccountMenuAnchor()
        let menu = anchor.makeMenu(title: ShellFixtures.madeUpEmail, planLine: "No subscription")
        anchor.updatePlanLine("Pro, $100 a month")
        #expect(menu.items[1].title == "Pro, $100 a month")
    }

    @Test("choosing Subscription, Settings or Sign out records that choice")
    func choosing() {
        _ = NSApplication.shared
        let anchor = AccountMenuAnchor()
        let menu = anchor.makeMenu(title: ShellFixtures.madeUpEmail, planLine: "No subscription")
        #expect(anchor.choice == nil)
        menu.performActionForItem(at: 2)
        #expect(anchor.choice == .subscription)
        menu.performActionForItem(at: 3)
        #expect(anchor.choice == .settings)
        menu.performActionForItem(at: 5)
        #expect(anchor.choice == .signOut)
    }

    @Test("a choice runs its action: Subscription opens the page, Settings opens Settings, Sign out signs out, and none runs nothing")
    func perform() async {
        let page = Locked(0)
        let opened = Locked(0)
        let signedOut = Locked(0)
        func run(_ choice: AccountMenuAnchor.Choice?) async {
            await AccountMenu.perform(
                choice, openSubscription: { page.update { $0 += 1 } }, openSettings: { opened.update { $0 += 1 } },
                signOut: { signedOut.update { $0 += 1 } })?.value
        }
        await run(nil)
        #expect(page.value == 0 && opened.value == 0 && signedOut.value == 0)
        await run(.subscription)
        #expect(page.value == 1 && opened.value == 0 && signedOut.value == 0)
        await run(.settings)
        #expect(page.value == 1 && opened.value == 1 && signedOut.value == 0)
        await run(.signOut)
        #expect(page.value == 1 && opened.value == 1 && signedOut.value == 1)
    }

    @Test("the row's VoiceOver label names what the menu holds (FR-003)")
    func voiceOverLabel() {
        #expect(ShellCopy.accountMenu.text == "Subscription, settings and sign out")
    }

    @Test("VoiceOver reads the email and the row's second line (FR-003)")
    func voiceOverValue() {
        #expect(AccountMenu.accessibilityValue(email: ShellFixtures.madeUpEmail, line: "Card declined")
            == "\(ShellFixtures.madeUpEmail), Card declined")
        #expect(AccountMenu.accessibilityValue(email: nil, line: "No subscription") == "No subscription")
    }
}
