import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageHelper

/// Rename app and Read the app's name (FR-205) against the stand-in
/// hosting service.
@Suite("Hosted apps: rename and read the app's name (FR-205, HA-28)")
struct HostedRenameTests {
    /// A live app on the stand-in hosting service.
    func liveApp() async throws -> HostedRig {
        let hosted = try HostedRig()
        let (_, digest) = try await hosted.snapshotAndBuild()
        #expect(await hosted.hosted.perform(hosted.request(.deployApp, digest: digest)))
        return hosted
    }

    @Test("rename_app sends the prefix and sequence after its step is accepted, and answers the new name and address")
    func renames() async throws {
        let hosted = try await liveApp()
        let before = try #require(hosted.service.app(task: hosted.task))
        // What the stand-in had been asked for when each progress report arrived.
        let askedAtReport = Locked<[Int]>([])
        let service = hosted.service
        hosted.rig.api.script {
            $0.reportHostedProgress = { _, progress, key in
                if progress.step == .rename { _ = askedAtReport.update { $0.append(service.renameCalls.count) } }
                return .completed(.object([:]), key: key.value, command: .reportRequestProgress)
            }
        }
        let request = hosted.request(.renameApp, prefix: "birthday-sam", renameSequence: 1_764_583_200_000_000)
        let result = try #require(await hosted.hosted.handle(request))
        #expect(result.outcome == .finished)
        let now = try #require(hosted.service.app(task: hosted.task))
        #expect(now.name != before.name && now.name.hasPrefix("birthday-sam-") && now.name.count == "birthday-sam-".count + 4)
        #expect(result.appName == now.name)
        #expect(result.appAddress == now.address)
        #expect(result.renameNotMade == nil)
        let calls = hosted.service.renameCalls
        #expect(calls.count == 1)
        #expect(calls.first?["prefix"] == .string("birthday-sam"))
        #expect(calls.first?["rename_sequence"] == .number(1_764_583_200_000_000))
        #expect(calls.first?["action_id"] == .string(hosted.action.contractString))
        #expect(askedAtReport.value.first == 0, "the step is reported and accepted before the first call")
        #expect(Set(hosted.steps(of: request.id)) == [.rename])
    }

    @Test("a rename the hosting service refuses is failed and answers no name",
          arguments: [(400, "invalid_name"), (409, "app_busy"), (409, "rename_limit_reached"), (404, "not_found"),
                      (403, "account_locked")])
    func refused(status: Int, code: String) async throws {
        let hosted = try await liveApp()
        let before = hosted.service.app(task: hosted.task)
        hosted.service.refuseRenames(status: status, code: code)
        let result = try #require(await hosted.hosted.handle(
            hosted.request(.renameApp, prefix: "birthday-sam", renameSequence: 5)))
        #expect(result.outcome == .failed)
        #expect(result.appName == nil && result.appAddress == nil)
        #expect(result.renameNotMade == true, "the first call sent was refused: the app was not renamed")
        #expect(hosted.service.app(task: hosted.task) == before)
    }

    @Test("a first rename call answered with a 5xx the helper does not send again may have been made",
          arguments: [(504, "gateway_timeout"), (501, "not_implemented")])
    func notRetriedServerError(status: Int, code: String) async throws {
        let hosted = try await liveApp()
        hosted.service.refuseRenames(status: status, code: code)
        let result = try #require(await hosted.hosted.handle(
            hosted.request(.renameApp, prefix: "birthday-sam", renameSequence: 5)))
        #expect(result.outcome == .failed)
        #expect(result.renameNotMade == nil, "a gateway's 5xx does not say the service refused the rename")
        #expect(hosted.service.renameCalls.count == 1, "not sent again")
    }

    @Test("only a 4xx other than 429, or a call never sent, proves a rename was not made")
    func refusedOutright() {
        #expect(HostedApps.refusedOutright(.refused(status: 409, code: "admin_private")))
        #expect(HostedApps.refusedOutright(.refused(status: 400, code: "invalid_request")))
        #expect(HostedApps.refusedOutright(.refused(status: 404, code: "not_found")))
        #expect(!HostedApps.refusedOutright(.refused(status: 429, code: "rate_limited")))
        #expect(!HostedApps.refusedOutright(.refused(status: 504, code: "gateway_timeout")))
        #expect(!HostedApps.refusedOutright(.refused(status: 500, code: "internal")))
        #expect(!HostedApps.refusedOutright(.unreachable))
        #expect(HostedApps.refusedOutright(.notSignedIn) && HostedApps.refusedOutright(.notConfigured))
    }

    @Test("a rename whose every answer was lost may have been made: failed, never said not made")
    func answersLost() async throws {
        let hosted = try await liveApp()
        hosted.service.loseRenameAnswers(times: 100)
        let result = try #require(await hosted.hosted.handle(
            hosted.request(.renameApp, prefix: "birthday-sam", renameSequence: 5)))
        #expect(result.outcome == .failed)
        #expect(result.appName == nil)
        #expect(result.renameNotMade == nil)
        #expect(hosted.service.renameCalls.count == fastHosted.hostingAttempts, "the retries ran out")
        #expect(hosted.service.app(task: hosted.task)?.name.hasPrefix("birthday-sam-") == true, "the first call landed")
    }

    @Test("a rename given up after a call that may have landed is never said not made",
          arguments: ["no longer wanted", "refused on retry"])
    func givenUpAfterASentCall(_ how: String) async throws {
        let hosted = try await liveApp()
        hosted.service.loseRenameAnswers(times: 1)
        let service = hosted.service
        hosted.rig.api.script {
            $0.reportHostedProgress = { _, _, key in
                // Once the first call has reached the service: renaming is
                // turned off, or an admin makes the app private.
                if !service.renameCalls.isEmpty {
                    if how == "no longer wanted" {
                        return .refused(Refusal(code: .invalidState, ruleID: nil, reason: nil), key: key.value,
                                        command: .reportRequestProgress)
                    }
                    service.refuseRenames(status: 409, code: "admin_private")
                }
                return .completed(.object([:]), key: key.value, command: .reportRequestProgress)
            }
        }
        let result = try #require(await hosted.hosted.handle(
            hosted.request(.renameApp, prefix: "birthday-sam", renameSequence: 5)))
        #expect(result.outcome == .failed)
        #expect(result.renameNotMade == nil)
        #expect(hosted.service.renameCalls.count == (how == "no longer wanted" ? 1 : 2))
        #expect(hosted.service.app(task: hosted.task)?.name.hasPrefix("birthday-sam-") == true)
    }

    @Test("the stand-in's own name check refuses a prefix that is not a name")
    func badPrefix() async throws {
        let hosted = try await liveApp()
        let result = try #require(await hosted.hosted.handle(
            hosted.request(.renameApp, prefix: "Not A Name", renameSequence: 5)))
        #expect(result.outcome == .failed && result.appName == nil)
        #expect(hosted.service.answers(status: 400, code: "invalid_name") == 1)
    }

    @Test("a rename that names too little is failed and asks the hosting service nothing")
    func namesTooLittle() async throws {
        let hosted = try await liveApp()
        #expect(await hosted.hosted.handle(hosted.request(.renameApp, renameSequence: 5))?.outcome == .failed)
        #expect(await hosted.hosted.handle(hosted.request(.renameApp, prefix: "birthday-sam"))?.outcome == .failed)
        #expect(hosted.service.renameCalls.isEmpty)
    }

    @Test("a rename the server no longer wants, or cannot be asked about, never reaches the hosting service")
    func endedRenameIsNotMade() async throws {
        let hosted = try await liveApp()
        let before = hosted.service.app(task: hosted.task)
        hosted.rig.api.script {
            $0.reportHostedProgress = { _, _, key in
                .refused(Refusal(code: .invalidState, ruleID: nil, reason: nil), key: key.value,
                         command: .reportRequestProgress)
            }
        }
        let ended = try #require(await hosted.hosted.handle(
            hosted.request(.renameApp, prefix: "birthday-sam", renameSequence: 5)))
        #expect(ended.outcome == .failed && ended.appName == nil)
        #expect(ended.renameNotMade == true, "no call was sent")
        #expect(hosted.service.renameCalls.isEmpty)
        hosted.rig.api.script { $0.reportHostedProgress = { _, _, _ in throw URLError(.notConnectedToInternet) } }
        let unasked = try #require(await hosted.hosted.handle(
            hosted.request(.renameApp, prefix: "birthday-sam", renameSequence: 6)))
        #expect(unasked.outcome == .failed && unasked.renameNotMade == true)
        #expect(hosted.service.renameCalls.isEmpty)
        #expect(hosted.service.app(task: hosted.task) == before)
    }

    @Test("a rename repeated with its sequence draws no second name")
    func repeatedRename() async throws {
        let hosted = try await liveApp()
        let first = try #require(await hosted.hosted.handle(
            hosted.request(.renameApp, prefix: "birthday-sam", renameSequence: 9)))
        let again = try #require(await hosted.hosted.handle(
            hosted.request(.renameApp, prefix: "birthday-sam", renameSequence: 9)))
        #expect(first.outcome == .finished && again.outcome == .finished)
        #expect(first.appName == again.appName)
    }

    @Test("a rename waits for the task's turn")
    func renameTakesItsTurn() async throws {
        let hosted = try await liveApp()
        await hosted.hosted.tasks.begin(hosted.task)
        let working = Task {
            await hosted.hosted.handle(hosted.request(.renameApp, prefix: "birthday-sam", renameSequence: 5))
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(hosted.service.renameCalls.isEmpty, "another request of the task has the turn")
        await hosted.hosted.tasks.end(hosted.task)
        #expect(await working.value?.outcome == .finished)
        #expect(hosted.service.renameCalls.count == 1)
    }

    @Test("rename_app's first step is rename; answersItself is unchanged")
    func firstStep() {
        #expect(HostedApps.firstStep(of: .renameApp) == .rename)
        #expect(HostedApps.answersItself(.renameApp) == false && HostedApps.answersItself(.readAppName) == false)
        #expect(HostedApps.answersItself(.deployApp) && HostedApps.answersItself(.buildImage))
    }

    @Test("read_app_name answers the app's current name and address, and reports no step")
    func readsName() async throws {
        let hosted = try await liveApp()
        let app = try #require(hosted.service.app(task: hosted.task))
        let request = hosted.request(.readAppName)
        let result = try #require(await hosted.hosted.handle(request))
        #expect(result.outcome == .finished)
        #expect(result.appName == app.name && result.appAddress == app.address)
        #expect(hosted.steps(of: request.id).isEmpty)
        #expect(hosted.service.renameCalls.isEmpty)
    }

    @Test("read_app_name fails and reports no step when the read fails")
    func readFails() async throws {
        let hosted = try await liveApp()
        hosted.service.refuseAppReads(status: 404, code: "not_found")
        let request = hosted.request(.readAppName)
        let result = try #require(await hosted.hosted.handle(request))
        #expect(result.outcome == .failed)
        #expect(result.appName == nil && result.appAddress == nil)
        #expect(hosted.steps(of: request.id).isEmpty)
    }

    @Test("with no hosting service, a rename and a read are failed")
    func noHosting() async throws {
        let hosted = try HostedRig(hasHosting: false)
        let renamed = try #require(await hosted.hosted.handle(
            hosted.request(.renameApp, prefix: "birthday-sam", renameSequence: 5)))
        #expect(renamed.outcome == .failed && renamed.renameNotMade == true)
        let read = try #require(await hosted.hosted.handle(hosted.request(.readAppName)))
        #expect(read.outcome == .failed && read.renameNotMade == nil)
    }
}
