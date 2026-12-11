import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageHelper

@Suite("Credential cleanup", .timeLimit(.minutes(Patience.minutes(1))))
struct CredentialCleanupTests {
    @Test("forget deletes the token and a folder the helper made only")
    func deletesOnlyOwnedLocalState() async throws {
        let rig = try HelperRig()
        let vault = MemoryTokenVault()
        let credential = UUID()
        let other = UUID()
        let log = CapturedLog()
        let cleanup = CredentialCleanup(folders: rig.folders, pending: PendingTokens(), vault: vault,
                                        requests: RunningRequests(), log: log.log)
        try vault.store(ProviderToken(provider: .openrouter, value: "LVRG-TOKEN-000000000706"), credentialID: credential)
        let owned = try cleanup.createFolder(for: credential)
        let external = try rig.folders.createFresh(for: other)

        // The folder was made by an earlier helper instance.
        let restarted = CredentialCleanup(folders: rig.folders, pending: PendingTokens(), vault: vault,
                                          requests: RunningRequests(), log: log.log)
        await restarted.forget(UUID())
        await restarted.forget(other)
        await restarted.forget(credential)

        let erased = try vault.read(credentialID: credential) == nil
        #expect(erased)
        #expect(!FileManager.default.fileExists(atPath: owned.path))
        #expect(FileManager.default.fileExists(atPath: external.path))
    }

    // What an Add saved is undone when the server never took its result:
    // the token and the account folder, and nothing of a later add.

    private func add(_ credential: UUID) -> HelperRequest {
        helperRequest(.runAddChecks, credential: credential, params: .init(provider: .claude, credentialKind: .login))
    }

    @Test("rolling back an add deletes its token and its folder, and the id is not forgotten")
    func rollsBackAnAdd() async throws {
        let rig = try HelperRig()
        let vault = MemoryTokenVault()
        let cleanup = CredentialCleanup(folders: rig.folders, pending: PendingTokens(), vault: vault,
                                        requests: RunningRequests(), log: quietLog)
        let credential = UUID(), other = UUID()
        let request = add(credential)
        cleanup.addBegan(request)
        try vault.store(ProviderToken(provider: .openrouter, value: "LVRG-TOKEN-000000000731"), credentialID: credential)
        try vault.store(ProviderToken(provider: .openrouter, value: "LVRG-TOKEN-000000000732"), credentialID: other)
        let folder = try cleanup.createFolder(for: credential)
        let kept = try cleanup.createFolder(for: other)

        #expect(cleanup.rollBackAdd(request))

        #expect(try vault.read(credentialID: credential) == nil)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(try vault.read(credentialID: other) != nil)
        #expect(FileManager.default.fileExists(atPath: kept.path))
        #expect(!cleanup.requests.isForgotten(credential))
    }

    @Test("an add is not rolled back once a later add of the same credential began")
    func laterAddKeepsWhatItSaved() async throws {
        let rig = try HelperRig()
        let vault = MemoryTokenVault()
        let cleanup = CredentialCleanup(folders: rig.folders, pending: PendingTokens(), vault: vault,
                                        requests: RunningRequests(), log: quietLog)
        let credential = UUID()
        let first = add(credential), retry = add(credential)
        cleanup.addBegan(first)
        cleanup.addBegan(retry)
        try vault.store(ProviderToken(provider: .openrouter, value: "LVRG-TOKEN-000000000733"), credentialID: credential)
        let folder = try cleanup.createFolder(for: credential)

        // The first add's result is refused late, after Retry saved its own.
        #expect(!cleanup.rollBackAdd(first))
        #expect(try vault.read(credentialID: credential) != nil)
        #expect(FileManager.default.fileExists(atPath: folder.path))

        #expect(cleanup.rollBackAdd(retry))
        #expect(try vault.read(credentialID: credential) == nil)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    @Test("only a finished add is rolled back: a Verify, a failed add and a request with no credential are left alone")
    func onlyFinishedAdds() async throws {
        let rig = try HelperRig()
        let vault = MemoryTokenVault()
        let runtime = HelperRuntime(api: rig.api, settings: rig.settings, timings: fastTimings, log: quietLog, vault: vault)
        let credential = UUID()
        try vault.store(ProviderToken(provider: .openrouter, value: "LVRG-TOKEN-000000000734"), credentialID: credential)
        let folder = try runtime.cleanup.createFolder(for: credential)
        let finished = HelperRequestResult(outcome: .finished, checks: [], toolVersion: nil)
        let failed = HelperRequestResult(outcome: .failed, checks: [], toolVersion: nil)
        let request = add(credential)
        runtime.cleanup.addBegan(request)

        let verify = helperRequest(.verify, credential: credential, params: .init(provider: .claude, credentialKind: .login))
        await runtime.resultNotAccepted(verify, finished)
        await runtime.resultNotAccepted(request, failed)
        await runtime.resultNotAccepted(helperRequest(.runAddChecks), finished)
        #expect(try vault.read(credentialID: credential) != nil)
        #expect(FileManager.default.fileExists(atPath: folder.path))

        await runtime.resultNotAccepted(request, finished)
        #expect(try vault.read(credentialID: credential) == nil)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    @Test("a login add whose result the server refuses leaves no account folder")
    func refusedLoginAddIsRolledBack() async throws {
        let rig = try HelperRig()
        let runtime = HelperRuntime(
            api: rig.api, settings: rig.settings, timings: fastTimings, log: quietLog, prober: StandInPrompt())
        let credential = UUID()
        let queue = RequestLoopTests.Queue([.success(add(credential))])
        let signedInAtReport = Locked<[Bool]>([])
        rig.api.script {
            $0.next = { _ in try await queue.next() }
            $0.reportRequestResult = { _, result, _ in
                let folder = rig.folders.existing(for: credential)
                signedInAtReport.update {
                    $0.append(result.outcome == .finished && folder.map { rig.tools.isSignedIn("claude", accountFolder: $0) } == true)
                }
                throw TransportError(code: .notFound, message: "made up")
            }
        }
        let loop = Task { await runtime.run() }

        #expect(await eventually { signedInAtReport.value == [true] && rig.folders.existing(for: credential) == nil })
        await runtime.shutdown()
        _ = await loop.value
        #expect(rig.folders.existing(for: credential) == nil)
    }

    @Test("a signed-in account remains usable when every Add result reply is lost")
    func lostLoginAddReplies() async throws {
        let rig = try HelperRig()
        var timings = fastTimings
        timings.pauseAfterError = .zero
        let runtime = HelperRuntime(api: rig.api, settings: rig.settings, timings: timings, log: quietLog,
                                    prober: StandInPrompt())
        let id = UUID()
        let queue = RequestLoopTests.Queue([.success(add(id))])
        let sends = Locked(0)
        rig.api.script {
            $0.next = { _ in try await queue.next() }
            $0.reportRequestResult = { _, _, _ in
                sends.update { $0 += 1 }
                throw URLError(.networkConnectionLost)
            }
        }
        let loop = Task { await runtime.run() }
        #expect(await eventually { sends.value == RequestLoop.reportAttempts })
        await runtime.shutdown()
        _ = await loop.value
        let verify = helperRequest(.verify, credential: id, params: .init(provider: .claude, credentialKind: .login))
        #expect(await runtime.handle(verify)?.outcome == .finished)
        #expect(Set(rig.calls(.reportRequestResult).compactMap(\.key)).count == 1)
    }

    @Test("Forget before pickup or during sign-in preserves a verified sibling and the replacement",
          arguments: [false, true])
    func forgetDuringLoginWait(beforePickup: Bool) async throws {
        let rig = try HelperRig()
        let tool = rig.tools.tool("claude")
        let standIn = try String(contentsOf: tool, encoding: .utf8)
        // Hold the stand-in sign-in window open until the owner signs in or the helper cancels it.
        let held = """
            #!/bin/sh
            if [ "$1" = auth ] && [ "$2" = login ]; then
                echo "$$" > "$CLAUDE_CONFIG_DIR/window-pid"
                exec /bin/sleep 120
            fi
            \(standIn)
            """
        try held.write(to: tool, atomically: false, encoding: .utf8)
        let runtime = HelperRuntime(api: rig.api, settings: rig.settings, timings: fastTimings, log: quietLog,
                                    prober: StandInPrompt())
        let sibling = UUID(), retired = UUID(), replacement = UUID()
        let siblingFolder = try runtime.cleanup.createFolder(for: sibling)
        try rig.tools.signIn("claude", accountFolder: siblingFolder)
        let verify = helperRequest(.verify, credential: sibling, params: .init(provider: .claude, credentialKind: .login))
        #expect(await runtime.handle(verify)?.outcome == .finished)
        let old = add(retired), fresh = add(replacement)
        let queue = RequestLoopTests.Queue([.success(beforePickup ? fresh : old)])
        let outcomes = Locked([UUID: HelperRequestOutcome]())
        rig.api.script {
            $0.next = { _ in try await queue.next() }
            $0.reportRequestResult = { id, result, key in
                outcomes.update { $0[id] = result.outcome }
                return .completed(.object([:]), key: key.value, command: .reportRequestResult)
            }
        }
        let loop = Task { await runtime.run() }
        defer { loop.cancel() }
        func windowPID(_ id: UUID) -> Int32? {
            guard let folder = rig.folders.existing(for: id),
                  let text = try? String(contentsOf: folder.appendingPathComponent("window-pid"), encoding: .utf8)
            else { return nil }
            return Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if beforePickup {
            #expect(await eventually { windowPID(replacement) != nil })
        } else {
            // Wait until `old` opens its sign-in window first so `old` deterministically
            // holds Claude's sign-in gate before `fresh` arrives.
            #expect(await eventually { windowPID(retired) != nil })
            let replacementQueue = RequestLoopTests.Queue([.success(fresh)])
            rig.api.script { $0.next = { _ in try await replacementQueue.next() } }
            // Same-provider sign-ins serialize so two interactive OAuth flows
            // never collide on a localhost callback port: `fresh` queues behind
            // `old` (staying in `.running` without claiming a window opened)
            // until `forget(retired)` cancels `old`.
            #expect(await eventually { runtime.checks.signInGate.waitingCount(for: .claude) == 1 })
            #expect(windowPID(replacement) == nil)
            #expect(!rig.progress(of: fresh.id).contains { $0.state == .waitingForSignIn })
        }
        let oldPID = windowPID(retired)
        let freshFolder = try #require(rig.folders.existing(for: replacement))

        // The app journals before sending a line. EOF here waits for the actual local-channel handler.
        let removals = PendingCredentialRemovals(supportFolder: rig.support)
        try removals.insert(retired)
        let pipe = Pipe()
        var line = try LocalHelperMessage.forget(credentialID: retired).encodeLine()
        line.append(0x0A)
        try pipe.fileHandleForWriting.write(contentsOf: line)
        try pipe.fileHandleForWriting.close()
        await LocalChannel(cleanup: runtime.cleanup, log: quietLog).run(input: pipe.fileHandleForReading)
        #expect(try !removals.contains(retired))
        #expect(rig.folders.existing(for: retired) == nil)
        if let oldPID { #expect(!isAlive(oldPID)) }
        #expect(await eventually { windowPID(replacement) != nil })
        let freshPID = try #require(windowPID(replacement))
        #expect(isAlive(freshPID))

        if beforePickup {
            let late = RequestLoopTests.Queue([.success(old)])
            rig.api.script { $0.next = { _ in try await late.next() } }
            #expect(await eventually { outcomes.value[old.id] == .failed })
            #expect(!rig.progress(of: old.id).contains { $0.check == .toolInstalled })
        } else {
            #expect(rig.progress(of: old.id).contains { $0.state == .waitingForSignIn })
            #expect(outcomes.value[old.id] == nil)
        }
        try rig.tools.signIn("claude", accountFolder: freshFolder)
        #expect(await eventually { outcomes.value[fresh.id] == .finished })
        #expect(await runtime.handle(verify)?.outcome == .finished)
        #expect(rig.tools.isSignedIn("claude", accountFolder: freshFolder))
        #expect(rig.folders.existing(for: retired) == nil)
        await runtime.shutdown()
        #expect(await loop.value == HelperExitCode.stopped)
    }

    @Test("confirmed removal cleans the earlier private account folder and acknowledges completion")
    func removesLegacyFolder() async throws {
        let rig = try HelperRig()
        let id = UUID()
        let other = UUID()
        let files = FileManager.default
        let account = try rig.folders.createFresh(for: id)
        let sibling = try rig.folders.createFresh(for: other)
        try files.createSymbolicLink(at: account.appendingPathComponent("linked"), withDestinationURL: sibling)
        let queue = rig.support.appendingPathComponent("pending-removals")
        try files.createDirectory(at: queue, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let receipt = queue.appendingPathComponent(id.contractString)
        try Data().write(to: receipt)
        let cleanup = CredentialCleanup(folders: rig.folders, pending: PendingTokens(), vault: MemoryTokenVault(),
                                        requests: RunningRequests(), log: quietLog)
        await cleanup.forget(id)
        await cleanup.forget(id)
        #expect(!files.fileExists(atPath: account.path))
        #expect(!files.fileExists(atPath: receipt.path))
        #expect(files.fileExists(atPath: sibling.path))
    }

    @Test("an unavailable vault keeps the removal queued until a later helper completes it")
    func retriesFailedVaultDeletion() async throws {
        let rig = try HelperRig()
        let id = UUID()
        let queue = PendingCredentialRemovals(supportFolder: rig.support)
        try queue.insert(id)
        let folder = try rig.folders.createFresh(for: id)
        func helper(_ vault: any TokenVault) -> CredentialCleanup {
            CredentialCleanup(folders: rig.folders, pending: PendingTokens(), vault: vault,
                              requests: RunningRequests(), log: quietLog)
        }
        await helper(LockedTestVault()).forget(id)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(try queue.pending() == [id])
        await helper(MemoryTokenVault()).forget(id)
        #expect(try queue.pending().isEmpty)
    }

    @Test("confirmed removal preserves unowned directories and acknowledges cleanup after deleting the token")
    func preservesUnownedDirectories() async throws {
        for kind in ["account link", "root link", "wrong marker", "shared folder", "shared root"] {
            let rig = try HelperRig()
            let id = UUID()
            let files = FileManager.default
            let account = try rig.folders.createFresh(for: id)
            let queue = rig.support.appendingPathComponent("pending-removals")
            try files.createDirectory(at: queue, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try Data().write(to: queue.appendingPathComponent(id.contractString))
            var target = account
            switch kind {
            case "account link":
                target = rig.folder.url.appendingPathComponent("outside")
                try files.moveItem(at: account, to: target)
                try files.createSymbolicLink(at: account, withDestinationURL: target)
            case "root link":
                let outside = rig.folder.url.appendingPathComponent("outside")
                target = outside.appendingPathComponent(id.contractString)
                try files.moveItem(at: rig.folders.root, to: outside)
                try files.createSymbolicLink(at: rig.folders.root, withDestinationURL: outside)
            case "wrong marker":
                try Data("another folder".utf8).write(to: target.appendingPathComponent(".leverage-owned"))
            case "shared folder":
                try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: account.path)
            default:
                try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: rig.folders.root.path)
            }
            let vault = MemoryTokenVault()
            try vault.store(ProviderToken(provider: .openrouter, value: "LVRG-TOKEN-000000000707"), credentialID: id)
            let cleanup = CredentialCleanup(folders: rig.folders, pending: PendingTokens(), vault: vault,
                                            requests: RunningRequests(), log: quietLog)
            await cleanup.forget(id)
            #expect(files.fileExists(atPath: target.path), "\(kind)")
            #expect(try vault.read(credentialID: id) == nil, "\(kind)")
            #expect(!files.fileExists(atPath: queue.appendingPathComponent(id.contractString).path), "\(kind)")
        }
    }

    @Test("an unowned folder does not acknowledge a failed vault deletion")
    func retriesFailedVaultDeletionWithUnownedFolder() async throws {
        let rig = try HelperRig()
        let id = UUID()
        let files = FileManager.default
        let queue = PendingCredentialRemovals(supportFolder: rig.support)
        try queue.insert(id)
        let account = try rig.folders.createFresh(for: id)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: account.path)
        func helper(_ vault: any TokenVault) -> CredentialCleanup {
            CredentialCleanup(folders: rig.folders, pending: PendingTokens(), vault: vault,
                              requests: RunningRequests(), log: quietLog)
        }

        await helper(LockedTestVault()).forget(id)
        #expect(try queue.pending() == [id])
        #expect(files.fileExists(atPath: account.path))

        await helper(MemoryTokenVault()).forget(id)
        #expect(try queue.pending().isEmpty)
        #expect(files.fileExists(atPath: account.path))
    }

    @Test("forget lets an active sign-in child finish with its account folder still present")
    func waitsForSignInChild() async throws {
        let rig = try HelperRig()
        let entry = try #require(ProviderCatalog.entry(for: "claude"))
        let credential = UUID()
        let running = RunningRequests()
        let cleanup = CredentialCleanup(folders: rig.folders, pending: PendingTokens(), vault: MemoryTokenVault(),
                                        requests: running, log: quietLog)
        let account = try cleanup.createFolder(for: credential)
        let ready = rig.folder.url.appendingPathComponent("sign-in-ready")
        let finished = rig.folder.url.appendingPathComponent("sign-in-finished")
        let program = rig.tools.file("sign-in-cleanup")
        try Data("""
        #!/usr/bin/env python3
        import os
        from pathlib import Path
        import signal
        import time

        root = Path(os.environ["TMPDIR"])
        account = Path(os.environ["CLAUDE_CONFIG_DIR"])
        parent = os.getppid()
        stopped = False

        def stop(*_):
            global stopped
            stopped = True

        signal.signal(signal.SIGTERM, stop)
        ready = root / "sign-in-ready"
        pending = ready.with_suffix(".tmp")
        pending.write_text(str(os.getpid()))
        pending.replace(ready)
        deadline = time.monotonic() + \(Patience.seconds(45))
        while not stopped and os.getppid() == parent and time.monotonic() < deadline:
            time.sleep(0.01)

        if stopped:
            # A provider may finish cleanup during its grace period. A
            # removed folder ends the wait early so the race is observable.
            deadline = time.monotonic() + 0.5
            while account.is_dir() and time.monotonic() < deadline:
                time.sleep(0.01)
            (root / "sign-in-finished").write_text("present" if account.is_dir() else "removed")
        """.utf8).write(to: program)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: program.path)

        let window = SignInWindow(locator: ToolLocator(settings: rig.settings, timings: fastTimings),
                                  timings: fastTimings)
        let request = loginRequest(credential, kind: .openSignIn)
        running.start(request) {
            _ = await window.waitForSignIn(entry, tool: LocatedTool(path: program.path, version: "stand-in"),
                                          accountFolder: account) { false }
        }
        let started = await eventually { FileManager.default.fileExists(atPath: ready.path) }
        await cleanup.forget(credential)
        try #require(started)
        let pid = try #require(Int32(String(contentsOf: ready, encoding: .utf8)))
        #expect(!isAlive(pid), "forget waits for the sign-in child to be reaped")
        #expect(await eventually { !isAlive(pid) })
        #expect(try String(contentsOf: finished, encoding: .utf8) == "present")
        #expect(rig.folders.existing(for: credential) == nil)
    }

    @Test("forget stops an active request and later requests cannot start tools or recreate folders")
    func cancelsActiveAndRejectsLaterRequests() async throws {
        let rig = try HelperRig()
        _ = UsageReadTests.recordReadings(rig)
        let credential = UUID()
        let child = Locked<ReadProcess?>(nil)
        let entry = try #require(ProviderCatalog.entry(for: "claude"))
        let version = try #require(await ToolLocator(settings: rig.settings, timings: fastTimings).locate(entry)).version
        var timings = fastTimings
        timings.readLimit = Patience.scaled(.seconds(45))
        let runtime = HelperRuntime(api: rig.api, settings: rig.settings, timings: timings, log: quietLog,
                                    usageReaders: { _ in HungUsageReader(child: child) }, testedVersions: { _ in [version] })
        let folder = try runtime.cleanup.createFolder(for: credential)
        try rig.tools.signIn("claude", accountFolder: folder)
        let active = loginRequest(credential)
        let queue = RequestLoopTests.Queue([.success(active)])
        rig.api.script { $0.next = { _ in try await queue.next() } }
        let loop = Task { await runtime.run() }
        defer { loop.cancel() }
        // A baseline that reports a result without starting a child exits this wait early.
        let settled = await eventually {
            child.value != nil || !rig.calls(.reportRequestResult).isEmpty
        }
        try #require(settled)
        let started = try #require(child.value)
        defer { started.process.stop() }
        await runtime.cleanup.forget(credential)
        #expect(!isAlive(started.process.processID))
        #expect(await eventually { !isAlive(started.descendant) })
        #expect(rig.calls(.reportRequestResult).isEmpty)

        let toolCalls = try rig.tools.calls().count
        let verify = loginRequest(credential, kind: .verify)
        let signIn = loginRequest(credential, kind: .openSignIn)
        let read = loginRequest(credential)
        let later = RequestLoopTests.Queue([.success(verify), .success(signIn), .success(read)])
        let reports = Locked<[UUID: HelperRequestResult]>([:])
        rig.api.script {
            $0.next = { _ in try await later.next() }
            $0.reportRequestResult = { id, result, key in
                reports.update { $0[id] = result }
                return .completed(.object([:]), key: key.value, command: .reportRequestResult)
            }
        }
        #expect(await eventually { reports.value.count == 3 })
        for (request, check) in [(verify, HelperCheck.signedIn), (signIn, .signedIn), (read, .readingTaken)] {
            let result = reports.value[request.id]
            #expect(result?.checks == [HelperCheckResult(check: check, passed: false, failure: .notSignedIn)])
        }
        #expect(try rig.tools.calls().count == toolCalls)
        #expect(rig.folders.existing(for: credential) == nil)
        await runtime.shutdown()
        _ = await loop.value
    }

    @Test("cancelRequest terminates active login work and removes temp add state without forgetting credential")
    func cancelRequestStopsWorkWithoutForgettingCredential() async throws {
        let rig = try HelperRig()
        let tool = rig.tools.tool("claude")
        let standIn = try String(contentsOf: tool, encoding: .utf8)
        let credential = UUID()
        let held = """
            #!/bin/sh
            if [ "$1" = auth ] && [ "$2" = login ]; then
                echo "$$" > "$CLAUDE_CONFIG_DIR/window-pid"
                exec /bin/sleep 120
            fi
            \(standIn)
            """
        try held.write(to: tool, atomically: false, encoding: .utf8)
        let runtime = HelperRuntime(api: rig.api, settings: rig.settings, timings: fastTimings, log: quietLog,
                                    prober: StandInPrompt())
        let first = helperRequest(.runAddChecks, credential: credential, params: .init(provider: .claude, credentialKind: .login))
        let reported = Locked<[UUID: HelperRequestResult]>([:])
        let queue = RequestLoopTests.Queue([.success(first)])
        rig.api.script {
            $0.next = { _ in try await queue.next() }
            $0.reportRequestResult = { id, result, key in
                reported.update { $0[id] = result }
                return .completed(.object([:]), key: key.value, command: .reportRequestResult)
            }
        }
        let loop = Task { await runtime.run() }
        defer { loop.cancel() }

        func windowPID() -> Int32? {
            guard let folder = rig.folders.existing(for: credential),
                  let text = try? String(contentsOf: folder.appendingPathComponent("window-pid"), encoding: .utf8)
            else { return nil }
            return Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        #expect(await eventually { windowPID() != nil })
        let pid = try #require(windowPID())

        // Deliver .cancel_request over LocalChannel just like App Cancel does.
        let pipe = Pipe()
        var line = try LocalHelperMessage.cancelRequest(requestID: first.id).encodeLine()
        line.append(0x0A)
        try pipe.fileHandleForWriting.write(contentsOf: line)
        try pipe.fileHandleForWriting.close()
        await LocalChannel(cleanup: runtime.cleanup, log: quietLog).run(input: pipe.fileHandleForReading)

        #expect(!isAlive(pid))
        #expect(await eventually { reported.value[first.id] != nil })
        #expect(reported.value[first.id]?.outcome == .failed)
        #expect(rig.folders.existing(for: credential) == nil, "cancelled Add cleans up its fresh folder")
        #expect(!runtime.cleanup.requests.isForgotten(credential), "Cancel must leave credential eligible for Retry/Resume")

        // Restoring normal claude stand-in: a subsequent Add for the same credential succeeds cleanly!
        try standIn.write(to: tool, atomically: false, encoding: .utf8)
        let second = helperRequest(.runAddChecks, credential: credential, params: .init(provider: .claude, credentialKind: .login))
        let retryQueue = RequestLoopTests.Queue([.success(second)])
        rig.api.script { $0.next = { _ in try await retryQueue.next() } }
        #expect(await eventually { reported.value[second.id] != nil })
        #expect(reported.value[second.id]?.outcome == .finished)

        await runtime.shutdown()
        _ = await loop.value
    }
}
