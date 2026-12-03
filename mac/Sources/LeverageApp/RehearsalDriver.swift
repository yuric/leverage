#if LEVERAGE_GUEST_REHEARSAL
import AppKit
import Foundation
import LeverageKit

/// Drives the visible private window through the production sign-in and board
/// models. The two input files belong to the designated disposable account.
@MainActor enum RehearsalDriver {
    static func run(_ model: AppModel) async {
        let environment = ProcessInfo.processInfo.environment
        guard let folder = environment["LEVERAGE_PRIVATE_REHEARSAL_INPUTS"] else { return }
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
            signIn.email = try input("email")
            signIn.password = try input("password")
            phase = "hosted sign-in and exchange"
            await signIn.submit()
            for _ in 0..<100 where model.phase != .ready { try await Task.sleep(for: .milliseconds(100)) }
            guard let screens = model.screens, model.phase == .ready, let account = screens.runtime.hostedAccount else {
                throw CocoaError(.fileReadCorruptFile)
            }
            accountSession = try account.sessions.load()
            try require(accountSession != nil)
            phase = "authenticated board read"
            let board = try await screens.owner.board()
            FileHandle.standardError.write(Data("PRIVATE_NATIVE_BOARD_READ http=200 tasks=\(board.tasks.count) sequence=\(board.asOfSeq)\n".utf8))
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
            try require(board.tasks.count == screens.board.cards.count)
            print("PRIVATE_NATIVE_BOARD hosted_auth=ok native_board=loaded tasks=\(board.tasks.count) sequence=\(board.asOfSeq)")
            try Data("board-loaded\n".utf8).write(to: files.appendingPathComponent("ready"), options: .atomic)
            // Permit an external observer to inspect this window before sign-out.
            for _ in 0..<90 where !FileManager.default.fileExists(atPath: files.appendingPathComponent("observed").path) {
                try await Task.sleep(for: .seconds(1))
            }
            outcome = EXIT_SUCCESS
        } catch {
            let reason: String
            if let network = error as? URLError { reason = "URL error " + String(network.code.rawValue) }
            else if let transport = error as? TransportError { reason = String(describing: transport.code) }
            else { reason = String(describing: type(of: error)) }
            FileHandle.standardError.write(Data("Private app check failed at \(phase) (\(reason)).\n".utf8))
        }
        await model.signOut()
        if let accountSession {
            let client = HostedSessionClient()
            do {
                _ = try await client.validate(accountSession)
                try await client.revoke(accountSession)
                outcome = EXIT_FAILURE
            } catch HostedSessionError.rejected {
                print("PRIVATE_NATIVE_SIGNOUT hosted_session_revoked=yes")
            } catch {
                try? await client.revoke(accountSession)
                outcome = EXIT_FAILURE
            }
        }
        await model.prepareToQuit()
        await model.stopPrivateGuest()
        exit(outcome)
    }
}
#endif
