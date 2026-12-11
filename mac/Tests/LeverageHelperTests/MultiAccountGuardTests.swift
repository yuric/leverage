import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageHelper

@Suite("Multi-account isolation and helper concurrency guards", .timeLimit(.minutes(Patience.minutes(2))))
struct MultiAccountGuardTests {
    // MARK: ConcurrencyGate & ProviderSignInGate

    @Test("ConcurrencyGate enforces its peak concurrency cap and serves all queued callers")
    func gateCapsPeakConcurrency() async {
        let gate = ConcurrencyGate(limit: 2)
        let active = Locked(0)
        let peak = Locked(0)
        let completed = Locked(0)

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    let ran: Bool? = await gate.withPermit {
                        let current = active.update { value -> Int in
                            value += 1
                            return value
                        }
                        peak.update { $0 = max($0, current) }
                        try? await Task.sleep(for: .milliseconds(40))
                        active.update { $0 -= 1 }
                        completed.update { $0 += 1 }
                        return true
                    }
                    #expect(ran == true)
                }
            }
        }

        #expect(peak.value == 2)
        #expect(completed.value == 8)
        #expect(active.value == 0)
    }

    @Test("ConcurrencyGate wakes a cancelled waiter promptly without leaking permits")
    func gateCancelsQueuedWaiterCleanly() async {
        let gate = ConcurrencyGate(limit: 1)
        let acquired = await gate.acquire()
        #expect(acquired)

        let bodyRan = Locked(false)
        let queued = Task {
            await gate.withPermit {
                bodyRan.update { $0 = true }
                return true
            }
        }
        try? await Task.sleep(for: .milliseconds(30))
        queued.cancel()
        let result = await queued.value
        #expect(result == nil)
        #expect(!bodyRan.value)

        gate.release()
        // Permit is free and uncorrupted for the next caller.
        let next = await gate.withPermit { 42 }
        #expect(next == 42)
    }

    @Test("ProviderSignInGate serializes the same provider while allowing different providers concurrently")
    func signInGatePerProvider() async {
        let gate = ProviderSignInGate()
        let activeCodex = Locked(0)
        let peakCodex = Locked(0)
        let claudeEnteredWhileCodexHeld = Locked(false)

        let firstCodexEntered = Locked(false)
        let firstCodex = Task {
            await gate.withLock(for: .codex) {
                activeCodex.update { $0 += 1 }
                peakCodex.update { $0 = max($0, activeCodex.value) }
                firstCodexEntered.update { $0 = true }
                try? await Task.sleep(for: .milliseconds(120))
                activeCodex.update { $0 -= 1 }
                return true
            }
        }

        #expect(await eventually { firstCodexEntered.value })

        let secondCodex = Task {
            await gate.withLock(for: .codex) {
                activeCodex.update { $0 += 1 }
                peakCodex.update { $0 = max($0, activeCodex.value) }
                try? await Task.sleep(for: .milliseconds(20))
                activeCodex.update { $0 -= 1 }
                return true
            }
        }
        let claude = Task {
            await gate.withLock(for: .claude) {
                if activeCodex.value > 0 {
                    claudeEnteredWhileCodexHeld.update { $0 = true }
                }
                return true
            }
        }

        #expect(await claude.value == true)
        #expect(await firstCodex.value == true)
        #expect(await secondCodex.value == true)
        #expect(peakCodex.value == 1)
        #expect(claudeEnteredWhileCodexHeld.value)
    }

    // MARK: Safeguard (a): AddChecks per-provider sign-in serialization

    @Test("two concurrent Add requests for the same provider never overlap interactive sign-in subprocesses")
    func addChecksSerializesSameProviderSignIn() async throws {
        let rig = try HelperRig()
        let activeSignIns = rig.folder.path("active-signins")
        let overlapFlag = rig.folder.path("overlap-detected")
        let tool = rig.tools.tool("grok")
        let original = rig.tools.tool("grok-original")
        try FileManager.default.moveItem(at: tool, to: original)
        let script = """
        #!/bin/sh
        if [ "$1" = login ]; then
          if ! mkdir "\(activeSignIns.path)" 2>/dev/null; then
            printf 'overlap\n' > "\(overlapFlag.path)"
          fi
          sleep 0.25
          rmdir "\(activeSignIns.path)" 2>/dev/null || true
          exec "\(original.path)" "$@"
        else
          exec "\(original.path)" "$@"
        fi
        """
        try Data(script.utf8).write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)

        let checks = rig.checks()
        let firstID = UUID()
        let secondID = UUID()
        let first = Task {
            await checks.add(helperRequest(
                .runAddChecks, credential: firstID, params: .init(provider: .grok, credentialKind: .login)))
        }
        let second = Task {
            await checks.add(helperRequest(
                .runAddChecks, credential: secondID, params: .init(provider: .grok, credentialKind: .login)))
        }

        let (firstResult, secondResult) = await (first.value, second.value)
        #expect(firstResult.outcome == .finished)
        #expect(secondResult.outcome == .finished)
        #expect(!FileManager.default.fileExists(atPath: overlapFlag.path),
                "concurrent Grok sign-in windows must not overlap")
        let folder1 = try #require(rig.folders.existing(for: firstID))
        let folder2 = try #require(rig.folders.existing(for: secondID))
        #expect(folder1 != folder2)
        #expect(rig.tools.isSignedIn("grok", accountFolder: folder1))
        #expect(rig.tools.isSignedIn("grok", accountFolder: folder2))
    }

    // MARK: Safeguard (c): UsageRead concurrency cap

    @Test("UsageRead caps concurrent reads and starts each read's timeout only after acquiring a slot")
    func usageReadCapsConcurrencyWithoutTimingOutQueuedReads() async throws {
        let rig = try HelperRig()
        let readings = UsageReadTests.recordReadings(rig)
        let active = Locked(0)
        let peak = Locked(0)
        let credentials = (0..<8).map { _ in UUID() }
        for id in credentials {
            let folder = try rig.folders.createFresh(for: id)
            try rig.tools.signIn("claude", accountFolder: folder)
        }
        let entry = try #require(ProviderCatalog.entry(for: "claude"))
        let version = try #require(await ToolLocator(settings: rig.settings, timings: fastTimings).locate(entry)).version

        // 8 reads with limit 2 -> 4 waves of 800ms = ~3.2s+ wall time.
        // readLimit is 2.5s (< 3.2s): wave 4 only succeeds because each read's
        // timeout clock starts AFTER acquiring a concurrency permit, not while queued.
        var timings = fastTimings
        timings.readLimit = Patience.scaled(.milliseconds(2500))
        let sleepDuration = Patience.scaled(.milliseconds(800))
        let read = UsageRead(
            api: rig.api, settings: rig.settings, timings: timings, http: ProviderHTTP(), vault: MemoryTokenVault(),
            log: quietLog,
            readers: { _ in SlowCountingReader(active: active, peak: peak, duration: sleepDuration) },
            testedVersions: { _ in [version] },
            readGate: ConcurrencyGate(limit: 2))

        let results = await withTaskGroup(of: HelperRequestResult.self) { group in
            for id in credentials {
                group.addTask {
                    await read.run(helperRequest(
                        .readUsage, credential: id, params: .init(provider: .claude, credentialKind: .login)))
                }
            }
            var collected: [HelperRequestResult] = []
            for await item in group { collected.append(item) }
            return collected
        }

        #expect(results.count == 8)
        #expect(results.allSatisfy { $0.outcome == .finished })
        #expect(readings.value.count == 8)
        #expect(readings.value.allSatisfy { $0.state == .ok })
        #expect(peak.value == 2)
    }

    // MARK: Multi-account Grok & Gemini isolation + upgrade path

    @Test("two Grok and two Gemini logins isolate their folders and sign-out of one leaves the other passing Verify",
          arguments: [Provider.grok, .gemini])
    func multipleIsolatedGrokAndGeminiAccounts(provider: Provider) async throws {
        let rig = try HelperRig()
        let checks = rig.checks()
        let first = UUID()
        let second = UUID()

        let addedFirst = await checks.add(helperRequest(
            .runAddChecks, credential: first, params: .init(provider: provider, credentialKind: .login)))
        let addedSecond = await checks.add(helperRequest(
            .runAddChecks, credential: second, params: .init(provider: provider, credentialKind: .login)))
        #expect(addedFirst.outcome == .finished)
        #expect(addedSecond.outcome == .finished)

        let folder1 = try #require(rig.folders.existing(for: first))
        let folder2 = try #require(rig.folders.existing(for: second))
        #expect(folder1 != folder2)

        let toolName = provider == .grok ? "grok" : "agy"
        try rig.tools.signOut(toolName, accountFolder: folder1)

        let verifyFirst = await checks.verify(helperRequest(
            .verify, credential: first, params: .init(provider: provider, credentialKind: .login)))
        let verifySecond = await checks.verify(helperRequest(
            .verify, credential: second, params: .init(provider: provider, credentialKind: .login)))

        #expect(verifyFirst.outcome == .failed)
        #expect(verifyFirst.checks.last == HelperCheckResult(check: .signedIn, passed: false, failure: .notSignedIn))
        #expect(verifySecond.outcome == .finished)
    }

    @Test("pre-existing Grok and Gemini credentials without a folder report signed out and recover via Sign in again",
          arguments: [Provider.grok, .gemini])
    func upgradePathMissingFolder(provider: Provider) async throws {
        let rig = try HelperRig()
        let credential = UUID()
        let checks = rig.checks()

        // Verify fails cleanly without making a folder.
        let verified = await checks.verify(helperRequest(
            .verify, credential: credential, params: .init(provider: provider, credentialKind: .login)))
        #expect(verified.outcome == .failed)
        #expect(verified.checks.last == HelperCheckResult(check: .signedIn, passed: false, failure: .notSignedIn))
        #expect(rig.folders.existing(for: credential) == nil)

        // UsageRead reports signed_out cleanly.
        let readings = UsageReadTests.recordReadings(rig)
        let toolName = provider == .grok ? "grok" : "agy"
        let version = provider == .grok ? "grok 1.0.106" : "1.5.27"
        try rig.tools.write(scenario: .init(usage: [.init(tool: toolName, version: version)]))
        var readTimings = fastTimings
        readTimings.readLimit = Patience.scaled(.seconds(30))
        let read = UsageRead(
            api: rig.api, settings: rig.settings, timings: readTimings, http: ProviderHTTP(), vault: MemoryTokenVault(),
            log: quietLog, testedVersions: { _ in [provider == .grok ? "1.0.106" : "1.5.27"] })
        let readResult = await read.run(helperRequest(
            .readUsage, credential: credential, params: .init(provider: provider, credentialKind: .login)))
        #expect(readResult.outcome == .finished)
        #expect(readings.value.first?.state == .signedOut)

        // Sign in again creates the missing isolated folder and succeeds.
        let signedInAgain = await checks.signInAgain(helperRequest(
            .openSignIn, credential: credential, params: .init(provider: provider, credentialKind: .login)))
        #expect(signedInAgain.outcome == .finished)
        let created = try #require(rig.folders.existing(for: credential))
        #expect(rig.tools.isSignedIn(toolName, accountFolder: created))
    }

    private struct SlowCountingReader: UsageReader {
        let active: Locked<Int>
        let peak: Locked<Int>
        let duration: Duration

        func read(_ account: ReaderAccount) async throws -> UsageReading {
            let current = active.update { value -> Int in
                value += 1
                return value
            }
            peak.update { $0 = max($0, current) }
            defer { active.update { $0 -= 1 } }
            try await Task.sleep(for: duration)
            return UsageReading(state: .ok)
        }
    }
}
