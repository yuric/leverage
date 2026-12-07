import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageApp

private typealias Fixtures = LiveAppFixtures

/// Rename on the Live app card (FR-205, HA-28, FR-181): when it is offered,
/// the prefix check, the dialog, the change being made, and the address read
/// from the hosting service.
@MainActor
@Suite("Live app card Rename")
struct LiveAppRenameTests {
    private func loaded(
        _ page: TaskPage, app: Result<HostedApp, HostingError>? = nil,
        readAppName: (@Sendable (UUID, IdempotencyKey) async throws -> PlainOutcome)? = nil
    ) async -> (LiveAppCardModel, FakeOwnerAPI, Locked<Int>) {
        let owner = FakeOwnerAPI()
        owner.script {
            $0.renameApp = { _, _, key in TaskScreenFixtures.plain(.renameApp, key: key) }
            $0.readAppName = readAppName ?? { _, key in TaskScreenFixtures.plain(.readAppName, key: key) }
        }
        let changed = Locked(0)
        let model = LiveAppCardModel(
            api: owner, hosting: app.map { FakeHosting($0) }, onChanged: { changed.update { $0 += 1 } })
        await model.update(page: page)
        return (model, owner, changed)
    }

    private func calls(_ owner: FakeOwnerAPI, _ operation: ContractOperation) -> [FakeCall] {
        owner.calls.filter { $0.operation == operation }
    }

    // MARK: offered exactly when the server says so

    @Test("no Rename button unless the server offers it, and none from a server that sends no field")
    func offeredOnlyByServer() throws {
        let off = LiveAppCard.make(page: Fixtures.live(), app: nil)
        #expect(off?.buttons == [.open, .copyLink, .shareOn, .removeApp])
        #expect(off?.buttons.contains(.rename) == false)

        let on = LiveAppCard.make(page: Fixtures.live(renameOffered: true), app: nil)
        #expect(on?.buttons == [.open, .copyLink, .shareOn, .rename, .removeApp])
        #expect(LiveAppWords.label(.rename, shared: false) == "Rename")

        // An older server's live_app has no rename_offered at all.
        let json = """
        {"action_id": "\(Fixtures.actionID.uuidString)", "workspace_id": "\(Fixtures.workspaceID.uuidString)",
         "step": "live", "address": "\(Fixtures.address)", "share_offered": true, "remove_offered": true,
         "revision": 7}
        """
        let older = try JSONDecoder().decode(LiveApp.self, from: Data(json.utf8))
        #expect(older.renameOffered == false)
        let page = Fixtures.page(older, action: Fixtures.action(.done), state: .done)
        #expect(LiveAppCard.make(page: page, app: nil)?.buttons.contains(.rename) == false)
        #expect(LiveAppCard.make(page: page, app: nil)?.buttons == [.open, .copyLink, .shareOn, .removeApp])
    }

    @Test("Rename is never offered in a state the server does not offer it in")
    func notOffered() async {
        let (model, owner, _) = await loaded(Fixtures.live())
        await model.perform(.rename)
        #expect(model.renaming == nil)
        #expect(owner.calls.isEmpty)
    }

    // MARK: the prefix

    @Test("the prefix is checked as HA-28 says")
    func prefixCheck() {
        for good in ["a", "birthday-sam", "sam2", "a-b-c", "0", String(repeating: "a", count: 42), "my-shop"] {
            #expect(AppNamePrefix.problem(good) == nil, "\(good)")
        }
        let bad: [(String, AppNamePrefix.Problem)] = [
            ("", .empty),
            ("-sam", .badEnds), ("sam-", .badEnds),
            ("a--b", .doubleHyphen),
            (String(repeating: "a", count: 43), .tooLong),
            ("Sam", .badCharacters), ("sam_x", .badCharacters), ("sam.x", .badCharacters), ("sam x", .badCharacters),
            ("paypa1-shop", .blockedWord), ("my-bank", .blockedWord),
            ("my-l0gin", .blockedWord), ("lever-age", .blockedWord), ("apple-pie-recipes", .blockedWord),
        ]
        for (prefix, problem) in bad {
            #expect(AppNamePrefix.problem(prefix) == problem, "\(prefix)")
        }
        // Read as the hosting service reads a name: lower case, lookalike digits and letters, other digits dropped.
        #expect(AppNamePrefix.isBlocked("PayPal"))
        #expect(AppNamePrefix.isBlocked("my-pay9pal"))
        #expect(!AppNamePrefix.isBlocked("pay-pa-2"))
    }

    /// Each digit in a name is read as the letter it resembles or dropped,
    /// each one either way: each blocked word, as written and with each
    /// letter a digit resembles written as that digit, with one of those
    /// digits, or all of them, before, between or after its letters, is
    /// refused.
    @Test("each digit is read as its letter or dropped")
    func eachDigitReadOrDropped() {
        let lookalike: [Character: Character] = [
            "o": "0", "i": "1", "l": "1", "e": "3", "a": "4", "s": "5", "t": "7", "b": "8",
        ]
        let digits = ["0", "1", "3", "4", "5", "7", "8"]
        for word in AppNamePrefix.leverageNames + AppNamePrefix.signInWords + AppNamePrefix.brands {
            let letters = Array(word)
            let written = [word] + letters.indices.compactMap { i in
                lookalike[letters[i]].map { digit in String(letters[..<i]) + String(digit) + String(letters[(i + 1)...]) }
            }
            for form in written {
                for extra in digits + [digits.joined()] {
                    for i in 0...form.count {
                        let name = String(form.prefix(i)) + extra + String(form.dropFirst(i))
                        #expect(AppNamePrefix.isBlocked(name), "\(name)")
                    }
                }
            }
        }
    }

    /// The shared cases of api/contract/app_names.json, which the API's and
    /// the hosting service's copies of the rule are checked against too.
    /// The owner can't allow a brand, so a case refused as `brand` is
    /// refused here.
    @Test("the prefix check refuses the contract file's cases as it says")
    func sharedCases() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let data = try Data(contentsOf: root.appending(path: "api/contract/app_names.json"))
        let names = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(names["leverage_names"] as? [String] == AppNamePrefix.leverageNames)
        #expect(names["sign_in_words"] as? [String] == AppNamePrefix.signInWords)
        #expect(names["brands"] as? [String] == AppNamePrefix.brands)
        let cases = try #require(names["cases"] as? [[String: Any]])
        #expect(cases.count > 40)
        for entry in cases {
            let prefix = try #require(entry["prefix"] as? String)
            let refused = entry["refused"] as? String
            let problem = AppNamePrefix.problem(prefix)
            switch refused {
            case nil: #expect(problem == nil, "\(prefix)")
            case "form": #expect(problem != nil && problem != .blockedWord, "\(prefix)")
            default: #expect(problem == .blockedWord, "\(prefix)")
            }
        }
    }

    @Test("the address preview is the prefix, a hyphen and four characters Leverage adds, on the current domain")
    func preview() throws {
        let current = try #require(URL(string: Fixtures.address))
        #expect(AppNamePrefix.preview(prefix: "birthday-sam", current: current)
            == "https://birthday-sam-????.apps.example")
        #expect(AppNamePrefix.preview(prefix: "x", current: URL(string: "https://app-1a2b.apps.example:8443/"))
            == "https://x-????.apps.example:8443")
        #expect(AppNamePrefix.preview(prefix: "x", current: URL(string: "https://localhost")) == nil)
        #expect(AppNamePrefix.preview(prefix: "x", current: nil) == nil)
    }

    // MARK: the dialog

    @Test("Rename asks first, says why a prefix is refused, shows the address and sends nothing until confirmed")
    func dialog() async throws {
        let (model, owner, _) = await loaded(Fixtures.live(renameOffered: true))
        await model.perform(.rename)
        #expect(model.renaming != nil)
        #expect(owner.calls.isEmpty)
        #expect(model.renameProblem == LiveAppCopy.renameEmpty.text)
        #expect(model.renamePreview == "https://name-????.apps.example")
        model.renamePrefix = "birthday-sam"
        #expect(model.renameProblem == nil)
        #expect(model.renamePreview == "https://birthday-sam-????.apps.example")
        for (prefix, line) in [
            ("-sam", LiveAppCopy.renameBadEnds), ("a--b", .renameDoubleHyphen),
            (String(repeating: "a", count: 43), .renameTooLong), ("Sam", .renameBadCharacters),
            ("paypa1-shop", .renameBlocked), ("my-bank", .renameBlocked),
        ] {
            model.renamePrefix = prefix
            #expect(model.renameProblem == line.text, "\(prefix)")
            await model.confirmRename()
            #expect(owner.calls.isEmpty, "\(prefix) sends nothing")
            #expect(model.renaming != nil)
        }
        model.dismissRename()
        #expect(model.renaming == nil)
        #expect(owner.calls.isEmpty)
        #expect(LiveAppCopy.renameWarning.text == "The old address and its QR code stop working and are never used again.")
        #expect(LiveAppCopy.renameAddressNote.text.contains("four random letters and digits"))
    }

    @Test("confirming sends Rename app once with the prefix and the card's revision")
    func confirmSends() async throws {
        let (model, owner, changed) = await loaded(Fixtures.live(renameOffered: true))
        await model.perform(.rename)
        model.renamePrefix = "birthday-sam"
        await model.confirmRename()
        #expect(model.renaming == nil)
        let sent = calls(owner, .renameApp)
        #expect(sent.count == 1)
        let call = try #require(sent.first)
        #expect(call.path == ["id": Fixtures.actionID.contractString])
        #expect(call.body == .object([
            "prefix": .string("birthday-sam"), "live_app_revision": .number(Double(Fixtures.revision)),
        ]))
        #expect(changed.value == 1)
        #expect(model.failureLine == nil)
        // Nothing left to confirm: a second confirmation sends nothing.
        await model.confirmRename()
        #expect(calls(owner, .renameApp).count == 1)
    }

    @Test("a refused Rename keeps the server's reason on the card")
    func refused() async {
        let owner = FakeOwnerAPI()
        owner.script {
            $0.renameApp = { _, _, _ in
                throw LeverageClientError.refused(Refusal(code: .invalidState, ruleID: nil, reason: "That name was taken."))
            }
        }
        let model = LiveAppCardModel(api: owner, hosting: nil)
        await model.update(page: Fixtures.live(renameOffered: true))
        await model.perform(.rename)
        model.renamePrefix = "birthday-sam"
        await model.confirmRename()
        #expect(model.failureLine == "That name was taken.")
    }

    @Test("a card that stopped offering Rename, or moved on, sends nothing and closes the dialog")
    func nothingAfterWithdrawn() async {
        // The revision moved on while the dialog was open.
        let (model, owner, _) = await loaded(Fixtures.live(renameOffered: true))
        await model.perform(.rename)
        model.renamePrefix = "birthday-sam"
        await model.update(page: Fixtures.live(renameOffered: true, liveRevision: Fixtures.revision + 1))
        #expect(model.renaming == nil)
        await model.confirmRename()
        #expect(owner.calls.isEmpty)

        // The server withdrew the offer, as when a rename is pending.
        let (later, laterOwner, _) = await loaded(Fixtures.live(renameOffered: true))
        await later.perform(.rename)
        later.renamePrefix = "birthday-sam"
        await later.update(page: Fixtures.live(pending: .rename, renameOffered: true))
        #expect(later.renaming == nil)
        await later.confirmRename()
        #expect(laterOwner.calls.isEmpty)
    }

    // MARK: being made

    @Test("a rename still being made says so and offers no change")
    func pending() {
        let made = LiveAppCard.make(page: Fixtures.live(pending: .rename, renameOffered: true), app: nil)
        #expect(made?.headline == "Renaming the app…")
        #expect(made?.buttons == [.open, .copyLink])
        #expect(made?.details?.pending == .rename)
        // The server's own offered flags, all false.
        let page = Fixtures.page(
            Fixtures.liveApp(.live, address: Fixtures.address, pending: .rename), action: Fixtures.action(.done),
            state: .done)
        #expect(LiveAppCard.make(page: page, app: nil)?.buttons == [.open, .copyLink])
    }

    // MARK: the address read from the hosting service

    private static let moved = "https://birthday-sam-9x2z.apps.example"

    @Test("an address the hosting service reads is shown, and the helper is asked once to read the name")
    func readAddress() async throws {
        let read = Fixtures.app(address: Self.moved, name: "birthday-sam-9x2z")
        let (model, owner, changed) = await loaded(Fixtures.live(renameOffered: true), app: .success(read))
        #expect(model.card?.address?.absoluteString == Self.moved)
        #expect(model.card?.qrText == Self.moved)
        let asked = calls(owner, .readAppName)
        #expect(asked.count == 1)
        #expect(asked.first?.path == ["id": Fixtures.actionID.contractString])
        #expect(asked.first?.body == .object(["live_app_revision": .number(Double(Fixtures.revision))]))
        #expect(changed.value == 1)
        #expect(model.failureLine == nil)

        // The same revision and address again, however many updates: nothing more.
        await model.update(page: Fixtures.live(renameOffered: true))
        await model.update(page: Fixtures.live(renameOffered: true))
        #expect(calls(owner, .readAppName).count == 1)

        // The server records the address read, at a newer revision: nothing more is sent.
        await model.update(page: Fixtures.live(address: Self.moved, renameOffered: true, liveRevision: Fixtures.revision + 1))
        #expect(calls(owner, .readAppName).count == 1)
        #expect(model.card?.address?.absoluteString == Self.moved)
    }

    @Test("a read of the address the page records asks for nothing")
    func sameAddress() async {
        let (model, owner, _) = await loaded(Fixtures.live(renameOffered: true), app: .success(Fixtures.app()))
        #expect(model.card?.address?.absoluteString == Fixtures.address)
        #expect(owner.calls.isEmpty)
    }

    @Test("a read made at an earlier revision does not put the old address back once the server records a rename")
    func staleReadAfterRename() async {
        let (model, owner, _) = await loaded(Fixtures.live(renameOffered: true), app: .success(Fixtures.app()))
        #expect(model.card?.address?.absoluteString == Fixtures.address)
        // The server recorded a rename at a newer revision; the hosting read cannot be made.
        let hosting = FakeHosting(.success(Fixtures.app()))
        let later = LiveAppCardModel(api: owner, hosting: hosting)
        await later.update(page: Fixtures.live(renameOffered: true))
        hosting.answer.value = .failure(.unreachable)
        await later.update(page: Fixtures.live(address: Self.moved, renameOffered: true, liveRevision: Fixtures.revision + 1))
        #expect(later.card?.address?.absoluteString == Self.moved)
        #expect(calls(owner, .readAppName).isEmpty)
    }

    @Test("a refused or failed read of the name shows no failure and is not retried for the same pair")
    func refusedRead() async {
        let tries = Locked(0)
        let refuse: @Sendable (UUID, IdempotencyKey) async throws -> PlainOutcome = { _, _ in
            tries.update { $0 += 1 }
            throw LeverageClientError.refused(Refusal(code: .invalidState, ruleID: nil, reason: "Not now."))
        }
        let read = Fixtures.app(address: Self.moved)
        let (model, owner, changed) = await loaded(
            Fixtures.live(renameOffered: true), app: .success(read), readAppName: refuse)
        #expect(model.failureLine == nil)
        #expect(model.card?.address?.absoluteString == Self.moved)
        #expect(changed.value == 0)
        await model.update(page: Fixtures.live(renameOffered: true))
        #expect(tries.value == 1)
        #expect(calls(owner, .readAppName).count == 1)
        // A new revision is a new pair.
        await model.update(page: Fixtures.live(renameOffered: true, liveRevision: Fixtures.revision + 1))
        #expect(tries.value == 2)
    }

    /// A change of the app withdraws the server's unfinished name read, and
    /// a change that fails writes nothing about the deploy, so the card's
    /// revision does not move: the card asks again for the same pair.
    @Test("a name read a change withdrew is asked for again once no change is being made")
    func askedAgainAfterAChange() async throws {
        let read = Fixtures.app(address: Self.moved)
        let (model, owner, _) = await loaded(Fixtures.live(renameOffered: true), app: .success(read))
        owner.script { $0.setAppShare = { _, _, key in TaskScreenFixtures.plain(.setAppShare, key: key) } }
        #expect(calls(owner, .readAppName).count == 1)

        // The owner's Share on, on this card: the server withdraws the read.
        // The Share failed before the card read the page again: the same
        // revision, the same address read.
        await model.perform(.shareOn)
        #expect(calls(owner, .setAppShare).count == 1)
        await model.update(page: Fixtures.live(renameOffered: true))
        #expect(calls(owner, .readAppName).count == 2)
        await model.update(page: Fixtures.live(renameOffered: true))
        #expect(calls(owner, .readAppName).count == 2, "once again, not on every read")

        // A change the card did not send, seen being made, withdrew it too.
        await model.update(page: Fixtures.live(pending: .shareOff))
        #expect(calls(owner, .readAppName).count == 2, "nothing is asked while a change is being made")
        await model.update(page: Fixtures.live(renameOffered: true))
        #expect(calls(owner, .readAppName).count == 3)
    }

    /// The timer ended a rename the helper had taken up: the server refuses
    /// a read until the helper's word arrives (CHANGE_UNACKNOWLEDGED). A
    /// late failure writes nothing about the deploy, so the revision stays.
    @Test("a name read refused while the server waits for the helper's word is asked again once it arrives")
    func askedAgainAfterAcknowledgment() async throws {
        let tries = Locked(0)
        let refuseFirst: @Sendable (UUID, IdempotencyKey) async throws -> PlainOutcome = { _, key in
            let attempt = tries.update { $0 += 1; return $0 }
            guard attempt > 1 else {
                throw LeverageClientError.refused(Refusal(
                    code: .invalidState, ruleID: nil,
                    reason: "The helper has not yet said that the earlier change stopped, so nothing was done."))
            }
            return TaskScreenFixtures.plain(.readAppName, key: key)
        }
        let read = Fixtures.app(address: Self.moved)
        // The card read the page just before the timer ended the rename.
        let (model, owner, _) = await loaded(Fixtures.live(renameOffered: true), app: .success(read), readAppName: refuseFirst)
        #expect(tries.value == 1)
        #expect(model.failureLine == nil)

        await model.update(page: Fixtures.live(awaitingChangeAcknowledgment: true))
        #expect(tries.value == 1, "nothing is asked while the server waits for the helper's word")
        // The helper's failure arrives, without rename_not_made: the same revision.
        await model.update(page: Fixtures.live(renameOffered: true))
        #expect(tries.value == 2)
        #expect(calls(owner, .readAppName).count == 2)
        await model.update(page: Fixtures.live(renameOffered: true))
        #expect(tries.value == 2, "once again, not on every read")
    }

    @Test("no name is read while a rename is still being made")
    func noReadWhilePending() async {
        let read = Fixtures.app(address: Self.moved)
        let (_, owner, _) = await loaded(Fixtures.live(pending: .rename), app: .success(read))
        #expect(owner.calls.isEmpty)
    }

    // MARK: the words

    @Test("the task log says who renamed the app, and to what")
    func logLines() {
        func sentence(_ payload: [String: JSONValue], actor: ActorKind) -> String? {
            let event = Fixtures.event(
                .appRenamed, seq: 12, actorKind: actor, payload: payload)
            return TaskLog.entries(events: [event], names: [], criteria: []).first?.text
        }
        let owner: [String: JSONValue] = [
            "address": .string(Self.moved), "previous_address": .string(Fixtures.address), "renamed_by": .string("owner"),
        ]
        var admin = owner
        admin["renamed_by"] = .string("admin")
        #expect(sentence(owner, actor: .app) == "You renamed the app to \(Self.moved).")
        #expect(sentence(admin, actor: .app) == "An admin renamed the app to \(Self.moved).")
        #expect(sentence(["renamed_by": .string("owner")], actor: .app) == "You renamed the app.")
    }

    @Test("the Rename copy holds no internal names")
    func copyWords() {
        let words = [
            LiveAppCopy.rename, .renameHint, .renameQuestion, .renameNameLabel, .renameNameHint, .renameAddressLabel,
            .renameAddressNote, .renameWarning, .renameConfirm, .renameCancel, .renaming,
        ].map(\.text).joined(separator: " ")
        #expect(BannedTerms.found(in: words).isEmpty)
    }
}
