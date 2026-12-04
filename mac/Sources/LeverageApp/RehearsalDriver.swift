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
              environment["LEVERAGE_PRIVATE_AX_REQUIRED"] == "1" else {
            FileHandle.standardError.write(Data("Private workspace requires its explicit observer and inputs.\n".utf8))
            exit(EXIT_FAILURE)
        }
        await model.launch()
        let files = URL(fileURLWithPath: folder, isDirectory: true)
        var phase = "hosted sign-in screen"
        func require(_ condition: Bool) throws { if !condition { throw CocoaError(.fileReadCorruptFile) } }
        func input(_ name: String) throws -> String {
            try String(contentsOf: files.appendingPathComponent(name), encoding: .utf8).trimmingCharacters(in: .newlines)
        }
        var outcome = EXIT_FAILURE
        var accountSession: String?
        do {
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
            let task = try await screens.owner.addTask(AddTaskRequest(title: title, state: .ideas), key: IdempotencyKey())
            guard let id = try task.completedResult()?.taskID else { throw CocoaError(.fileReadCorruptFile) }
            let board = try await screens.owner.board()
            try require(board.tasks.contains { $0.task.id == id && $0.task.title == title })
            FileHandle.standardError.write(Data("PRIVATE_GUEST_BOARD_READ decoded=yes fixture_task=yes sequence=\(board.asOfSeq)\n".utf8))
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
            for _ in 0..<90 where !quitRequested && !FileManager.default.fileExists(atPath: files.appendingPathComponent("observed").path) {
                try await Task.sleep(for: .seconds(1))
            }
            try require(!quitRequested && FileManager.default.fileExists(atPath: files.appendingPathComponent("observed").path))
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
        print("PRIVATE_GUEST_SIGNOUT hosted_session_revoked=" + (verified ? "yes" : "unknown"))
        await Task { @MainActor in await model.prepareToQuit() }.value
        let stopped = await model.stoppedPrivateGuestCleanly()
        print("PRIVATE_GUEST_GUEST clean_shutdown=" + (stopped ? "yes" : "no"))
        exit(verified && stopped ? outcome : EXIT_FAILURE)
    }
}
#endif
