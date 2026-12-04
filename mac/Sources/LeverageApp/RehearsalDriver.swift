#if LEVERAGE_GUEST_REHEARSAL
import AppKit
import Foundation
import LeverageKit

/// Drives the visible private window through the production sign-in and board
/// models. The two input files belong to the designated disposable account.
@MainActor enum RehearsalDriver {
    private static var work: Task<Void, Never>?
    private static var quitRequested = false

    static func run(_ model: AppModel) async {
        guard work == nil else { return }
        let task = Task { await perform(model) }
        work = task
        await task.value
    }

    static func quit(_ model: AppModel) async {
        quitRequested = true
        // Let an in-flight sign-in finish. Its new bearer is needed to revoke
        // the session before AppKit terminates this memory-only fixture.
        if let work { await work.value }
        else { await model.prepareToQuit() }
    }

    private static func perform(_ model: AppModel) async {
        let environment = ProcessInfo.processInfo.environment
        guard let folder = environment["LEVERAGE_PRIVATE_REHEARSAL_INPUTS"], folder.hasPrefix("/"),
              let support = environment["LEVERAGE_SUPPORT_DIR"], support.hasPrefix("/"),
              let mode = try? RehearsalMode.configured(in: environment),
              environment["LEVERAGE_PRIVATE_AX_REQUIRED"] == "1" else {
            FileHandle.standardError.write(Data("Private workspace requires its explicit observer and inputs.\n".utf8))
            exit(EXIT_FAILURE)
        }
        let files = URL(fileURLWithPath: folder, isDirectory: true)
        let root = URL(fileURLWithPath: support, isDirectory: true).appendingPathComponent("private-workspace-rehearsal")
        var phase = "hosted sign-in screen"
        func require(_ condition: Bool) throws { if !condition { throw CocoaError(.fileReadCorruptFile) } }
        func input(_ name: String) throws -> String {
            try String(contentsOf: files.appendingPathComponent(name), encoding: .utf8).trimmingCharacters(in: .newlines)
        }
        var outcome = EXIT_FAILURE
        var accountSession: String?
        var fixture: RehearsalTask?
        do {
            await model.launch()
            if mode == .reopen {
                fixture = await model.claimedPrivateGuestTask()
                try require(fixture != nil)
            }
            guard let signIn = model.signIn, signIn.mode == .hosted else { throw CocoaError(.fileReadCorruptFile) }
            try Data("sign-in\n".utf8).write(to: files.appendingPathComponent("form-ready"), options: .atomic)
            for _ in 0..<120 where !quitRequested && !FileManager.default.fileExists(atPath: files.appendingPathComponent("form-observed").path) {
                try await Task.sleep(for: .seconds(1))
            }
            try require(FileManager.default.fileExists(atPath: files.appendingPathComponent("form-observed").path))
            try require(!quitRequested)
            signIn.email = try input("email")
            signIn.password = try input("password")
            phase = "hosted sign-in and exchange"
            await signIn.submit()
            accountSession = model.privateAccountSession
            try require(!quitRequested)
            for _ in 0..<100 where model.phase != .ready { try await Task.sleep(for: .milliseconds(100)) }
            guard let screens = model.screens, model.phase == .ready, screens.runtime.hostedAccount != nil else {
                throw CocoaError(.fileReadCorruptFile)
            }
            try require(accountSession != nil)
            phase = "authenticated board read"
            let title = "Private workspace verification task"
            let id: UUID
            if mode == .reopen {
                guard let fixture, fixture.title == title else { throw CocoaError(.fileReadCorruptFile) }
                id = fixture.id
                let page = try await screens.owner.task(id: id)
                try require(page.task.id == id && page.task.title == fixture.title && page.events == fixture.events)
            } else {
                let task = try await screens.owner.addTask(AddTaskRequest(title: title, state: .ideas), key: IdempotencyKey())
                guard let created = try task.completedResult()?.taskID else { throw CocoaError(.fileReadCorruptFile) }
                id = created
                if mode == .seed {
                    let page = try await screens.owner.task(id: id)
                    fixture = RehearsalTask(id: id, title: page.task.title, events: page.events)
                    try require(page.task.id == id && page.task.title == title && fixture?.isComplete == true)
                }
            }
            let board = try await screens.owner.board()
            try require(board.tasks.contains { $0.task.id == id && $0.task.title == title })
            if let fixture {
                print("PRIVATE_GUEST_FIXTURE mode=\(mode.rawValue) task=\(id) events=\(fixture.events.count)")
            }
            FileHandle.standardError.write(Data("PRIVATE_GUEST_BOARD_READ decoded=yes fixture_task=yes sequence=\(board.asOfSeq) tasks=\(board.tasks.count)\n".utf8))
            phase = "setup assistant"
            for _ in 0..<100 where screens.setup.presentation == .undecided {
                try await Task.sleep(for: .milliseconds(100))
            }
            if screens.setup.presentation == .assistant { screens.setup.skipAssistant() }
            screens.navigator.selectBoard()
            phase = "Task board navigation"
            try require(screens.navigator.place == .board)
            phase = "Task board model refresh"
            await screens.board.load()
            // A production observer can start a later refresh while this one
            // awaits the supplementary seat/account reads.
            for _ in 0..<240 where screens.board.state != .loaded { try await Task.sleep(for: .milliseconds(250)) }
            try require(screens.board.state == .loaded)
            phase = "native row count"
            try require(screens.board.cards.contains { $0.id == id && $0.title == title })
            print("PRIVATE_GUEST_BOARD hosted_auth=ok board=loaded fixture_task=yes tasks=\(screens.board.cards.count)")
            try Data("board-loaded\n".utf8).write(to: files.appendingPathComponent("ready"), options: .atomic)
            // Permit an external observer to inspect this window before sign-out.
            let observed = files.appendingPathComponent("observed")
            for _ in 0..<90 where !quitRequested {
                if mode == .fresh && FileManager.default.fileExists(atPath: observed.path) { break }
                try await Task.sleep(for: .seconds(1))
            }
            try require(FileManager.default.fileExists(atPath: observed.path) && (mode == .fresh ? !quitRequested : quitRequested))
            if mode != .fresh {
                phase = "final Task board read before sign-out"
                let finalBoard = try await screens.owner.board()
                try require(finalBoard.asOfSeq == board.asOfSeq && finalBoard.tasks.map(\.task.id) == board.tasks.map(\.task.id))
                print("PRIVATE_GUEST_FINAL sequence=\(finalBoard.asOfSeq) tasks=\(finalBoard.tasks.count)")
            }
            outcome = EXIT_SUCCESS
        } catch {
            let reason: String
            if let network = error as? URLError { reason = "URL error " + String(network.code.rawValue) }
            else if let transport = error as? TransportError { reason = String(describing: transport.code) }
            else { reason = String(describing: type(of: error)) }
            FileHandle.standardError.write(Data("Private app check failed at \(phase) (\(reason)).\n".utf8))
        }
        accountSession = accountSession ?? model.privateAccountSession
        let verified = await Task { @MainActor in
            await model.signOut()
            guard let accountSession else { return false }
            let client = HostedSessionClient()
            do {
                _ = try await client.validate(accountSession)
            } catch HostedSessionError.rejected {
                return true
            } catch {
                try? await client.revoke(accountSession)
                return false
            }
            // If validation succeeded, sign-out was not confirmed. Revoke
            // this run's session and keep the negative result.
            try? await client.revoke(accountSession)
            return false
        }.value
        FileHandle.standardError.write(Data("PRIVATE_GUEST_SIGNOUT hosted_session_revoked=\(verified ? "yes" : "unknown")\n".utf8))
        await Task { @MainActor in await model.prepareToQuit() }.value
        let stopped = await model.stoppedPrivateGuestCleanly()
        FileHandle.standardError.write(Data("PRIVATE_GUEST_GUEST clean_shutdown=\(stopped ? "yes" : "no")\n".utf8))
        guard verified, stopped, outcome == EXIT_SUCCESS else { exit(EXIT_FAILURE) }
        if mode == .fresh { exit(EXIT_SUCCESS) }
        do {
            guard let fixture else { throw CocoaError(.fileReadCorruptFile) }
            try RehearsalCheckpoint.save(fixture, to: root, source: RehearsalCheckpoint.signedSource())
        } catch {
            FileHandle.standardError.write(Data("Private rehearsal checkpoint could not be saved.\n".utf8))
            exit(EXIT_FAILURE)
        }
        FileHandle.standardError.write(Data("PRIVATE_GUEST_QUIT mode=\(mode.rawValue) ordinary=yes\n".utf8))
    }
}
#endif
