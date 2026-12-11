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
        // Deterministically wait until the waiter is actually enqueued.
        #expect(await eventually { gate.waitingCount == 1 })
        queued.cancel()
        let result = await queued.value
        #expect(result == nil)
        #expect(!bodyRan.value)
        #expect(gate.waitingCount == 0)

        gate.release()
        // Permit is free and uncorrupted for the next caller.
        let next = await gate.withPermit { 42 }
        #expect(next == 42)
    }

    @Test("ConcurrencyGate drops a waiter when its deadline expires without leaking permits")
    func gateExpiresQueuedWaiterAtDeadline() async {
        let gate = ConcurrencyGate(limit: 1)
        #expect(await gate.acquire())

        let bodyRan = Locked(false)
        let deadline = ContinuousClock.now + Patience.scaled(.milliseconds(80))
        let queued = Task {
            await gate.withPermit(until: deadline) {
                bodyRan.update { $0 = true }
                return true
            }
        }
        let result = await queued.value
        #expect(result == nil)
        #expect(!bodyRan.value)
        #expect(gate.waitingCount == 0)

        gate.release()
        let next = await gate.withPermit { 99 }
        #expect(next == 99)
    }

    @Test("ProviderSignInGate serializes the same provider while allowing different providers concurrently")
    func signInGatePerProvider() async {
        let gate = ProviderSignInGate()
        let activeCodex = Locked(0)
        let peakCodex = Locked(0)
        let claudeEnteredWhileCodexHeld = Locked(false)
        let releaseFirstCodex = AsyncStream<Void>.makeStream()

        let firstCodexEntered = Locked(false)
        let firstCodex = Task {
            await gate.withLock(for: .codex) {
                activeCodex.update { $0 += 1 }
                peakCodex.update { $0 = max($0, activeCodex.value) }
                firstCodexEntered.update { $0 = true }
                for await _ in releaseFirstCodex.stream { break }
                activeCodex.update { $0 -= 1 }
                return true
            }
        }

        #expect(await eventually { firstCodexEntered.value })

        let secondCodex = Task {
            await gate.withLock(for: .codex) {
                activeCodex.update { $0 += 1 }
                peakCodex.update { $0 = max($0, activeCodex.value) }
                activeCodex.update { $0 -= 1 }
                return true
            }
        }
        // Deterministically confirm secondCodex is queued before Claude enters.
        #expect(await eventually { gate.waitingCount(for: .codex) == 1 })

        let claude = Task {
            await gate.withLock(for: .claude) {
                if activeCodex.value > 0 {
                    claudeEnteredWhileCodexHeld.update { $0 = true }
                }
                return true
            }
        }

        #expect(await claude.value == true)
        #expect(claudeEnteredWhileCodexHeld.value)
        releaseFirstCodex.continuation.yield()
        releaseFirstCodex.continuation.finish()
        #expect(await firstCodex.value == true)
        #expect(await secondCodex.value == true)
        #expect(peakCodex.value == 1)
    }

    // MARK: Safeguard (a): AddChecks per-provider sign-in serialization & M1 shared deadline

    @Test("two concurrent Add requests for the same provider serialize sign-in and keep queued check out of waitingForSignIn")
    func addChecksSerializesSameProviderSignIn() async throws {
        let rig = try HelperRig()
        let activeSignIns = rig.folder.path("active-signins")
        let overlapFlag = rig.folder.path("overlap-detected")
        let firstStarted = rig.folder.path("first-started")
        let releaseGate = rig.folder.path("release-first")
        let tool = rig.tools.tool("grok")
        let original = rig.tools.tool("grok-original")
        try FileManager.default.moveItem(at: tool, to: original)
        let script = """
        #!/bin/sh
        if [ "$1" = login ]; then
          if ! mkdir "\(activeSignIns.path)" 2>/dev/null; then
            printf 'overlap\n' > "\(overlapFlag.path)"
          fi
          if [ ! -f "\(firstStarted.path)" ]; then
            printf 'started\n' > "\(firstStarted.path)"
            while [ ! -f "\(releaseGate.path)" ]; do sleep 0.02; done
          fi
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
        let firstRequest = helperRequest(
            .runAddChecks, credential: firstID, params: .init(provider: .grok, credentialKind: .login))
        let secondRequest = helperRequest(
            .runAddChecks, credential: secondID, params: .init(provider: .grok, credentialKind: .login))

        let first = Task { await checks.add(firstRequest) }
        #expect(await eventually { FileManager.default.fileExists(atPath: firstStarted.path) })

        let second = Task { await checks.add(secondRequest) }
        // Second request deterministically queues behind first and must NOT report
        // waitingForSignIn before its own window opens (M1).
        #expect(await eventually { checks.signInGate.waitingCount(for: .grok) == 1 })
        #expect(rig.progress(of: firstRequest.id).contains { $0.state == .waitingForSignIn })
        #expect(!rig.progress(of: secondRequest.id).contains { $0.state == .waitingForSignIn })

        try Data("go\n".utf8).write(to: releaseGate)

        let (firstResult, secondResult) = await (first.value, second.value)
        #expect(firstResult.outcome == .finished)
        #expect(secondResult.outcome == .finished)
        #expect(rig.progress(of: secondRequest.id).contains { $0.state == .waitingForSignIn })
        #expect(!FileManager.default.fileExists(atPath: overlapFlag.path),
                "concurrent Grok sign-in windows must not overlap")
        let folder1 = try #require(rig.folders.existing(for: firstID))
        let folder2 = try #require(rig.folders.existing(for: secondID))
        #expect(folder1 != folder2)
        #expect(rig.tools.isSignedIn("grok", accountFolder: folder1))
        #expect(rig.tools.isSignedIn("grok", accountFolder: folder2))
    }

    @Test("a queued same-provider sign-in times out under a single shared waitAtMost deadline")
    func queuedSignInRespectsSingleWaitDeadline() async throws {
        let rig = try HelperRig()
        let releaseGate = AsyncStream<Void>.makeStream()
        let holderEntered = Locked(false)
        var timings = fastTimings
        timings.waitAtMost = Patience.scaled(.milliseconds(150))
        let checks = AddChecks(
            api: rig.api, settings: rig.settings, timings: timings, prober: StandInPrompt(), log: quietLog)

        let holder = Task {
            await checks.signInGate.withLock(for: .grok) {
                holderEntered.update { $0 = true }
                for await _ in releaseGate.stream { break }
                return true
            }
        }
        #expect(await eventually { holderEntered.value })

        let queuedRequest = helperRequest(
            .runAddChecks, credential: UUID(), params: .init(provider: .grok, credentialKind: .login))
        let result = await checks.add(queuedRequest)

        #expect(result.outcome == .failed)
        #expect(result.checks.last == HelperCheckResult(check: .signedIn, passed: false, failure: .timedOut))
        #expect(!rig.progress(of: queuedRequest.id).contains { $0.state == .waitingForSignIn })
        releaseGate.continuation.yield()
        releaseGate.continuation.finish()
        _ = await holder.value
    }

    // MARK: Safeguard (c): UsageRead concurrency cap, adaptive N=40 scaling & queue expiry (H4)

    @Test("UsageRead reports .running only after acquiring a slot and starts each read's timeout inside the slot")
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

        // 8 reads with fixed limit 2 -> 4 waves of 300ms = ~1.2s wall time.
        // readLimit is 900ms (< 1.2s): wave 4 only succeeds because each read's
        // timeout clock starts AFTER acquiring a concurrency permit, not while queued.
        var timings = fastTimings
        timings.readLimit = Patience.scaled(.milliseconds(900))
        timings.readQueueLimit = Patience.scaled(.seconds(10))
        let sleepDuration = Patience.scaled(.milliseconds(300))
        let read = UsageRead(
            api: rig.api, settings: rig.settings, timings: timings, http: try Self.stubHTTP(), vault: MemoryTokenVault(),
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

    @Test("sticky high-water adaptive gate drains 40 and 50 worst-case reads at exact 1:100 production time scale with zero drops")
    func stickyHighWaterAdaptiveGateDrainsWorstCaseBursts() async {
        // Exact 1:100 scale of production (15s read -> 150ms, 60s target -> 600ms,
        // 70s readQueueLimit -> 700ms, 90s PICKUP_TIMEOUT -> 900ms), zero subprocess jitter.
        let scaledRead = Patience.scaled(.milliseconds(150))
        let scaledTarget = Patience.scaled(.milliseconds(600))
        let scaledQueueLimit = Patience.scaled(.milliseconds(700))
        let scaledPickupBudget = Patience.scaled(.milliseconds(900))
        let gate = ConcurrencyGate(
            limit: 4,
            adaptiveLimit: UsageRead.adaptiveConcurrencyLimit(
                base: 4, readLimit: scaledRead, targetDrainWindow: scaledTarget, maxCap: 20))

        for (count, expectedPeak) in [(40, 10), (50, 13)] {
            let active = Locked(0)
            let peak = Locked(0)
            let started = ContinuousClock.now
            let deadline = started + scaledQueueLimit
            let outcomes = await withTaskGroup(of: Bool.self) { group in
                for _ in 0..<count {
                    group.addTask {
                        let ran: Bool? = await gate.withPermit(until: deadline) {
                            let current = active.update { value -> Int in
                                value += 1
                                return value
                            }
                            peak.update { $0 = max($0, current) }
                            try? await Task.sleep(for: scaledRead)
                            active.update { $0 -= 1 }
                            return true
                        }
                        return ran == true
                    }
                }
                var collected: [Bool] = []
                for await item in group { collected.append(item) }
                return collected
            }
            let elapsed = ContinuousClock.now - started
            #expect(outcomes.count == count)
            #expect(outcomes.allSatisfy { $0 }, "burst of \(count) worst-case reads must drop zero items")
            #expect(peak.value == expectedPeak)
            #expect(elapsed < scaledPickupBudget, "burst of \(count) must drain well inside 90s pickup ratio")
        }

        // Once completely idle, sticky high-water cap resets back to base 4.
        let smallActive = Locked(0)
        let smallPeak = Locked(0)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    _ = await gate.withPermit {
                        let current = smallActive.update { value -> Int in
                            value += 1
                            return value
                        }
                        smallPeak.update { $0 = max($0, current) }
                        try? await Task.sleep(for: Patience.scaled(.milliseconds(60)))
                        smallActive.update { $0 -= 1 }
                        return true
                    }
                }
            }
        }
        #expect(smallPeak.value == 4, "sticky high-water cap must reset back to base 4 once idle")
    }

    @Test("UsageRead adaptive scaling drains 40 concurrent credentials well within the 90-second ratio without timing out")
    func usageReadScalesForFortyCredentialsWithinBudget() async throws {
        // Verify the production formula directly for 1..50 credentials against 15s readLimit / 60s target.
        let prodFormula = UsageRead.adaptiveConcurrencyLimit(
            base: 4, readLimit: .seconds(15), targetDrainWindow: .seconds(60), maxCap: 20)
        #expect(prodFormula(1) == 4)
        #expect(prodFormula(16) == 4)
        #expect(prodFormula(40) == 10)
        #expect(prodFormula(50) == 13)

        let rig = try HelperRig()
        let readings = UsageReadTests.recordReadings(rig)
        let active = Locked(0)
        let peak = Locked(0)
        let credentials = (0..<40).map { _ in UUID() }
        for id in credentials {
            let folder = try rig.folders.createFresh(for: id)
            try rig.tools.signIn("claude", accountFolder: folder)
        }
        let entry = try #require(ProviderCatalog.entry(for: "claude"))
        let version = try #require(await ToolLocator(settings: rig.settings, timings: fastTimings).locate(entry)).version

        // Preserve the exact 15:60:70 production ratio scaled above Python stand-in startup overhead
        // (each UsageRead runs `claude --version` + `claude auth status` + reader).
        let scaledRead = Patience.scaled(.seconds(2))
        let scaledTarget = Patience.scaled(.seconds(8))
        let scaledQueueLimit = Patience.scaled(.milliseconds(9333))
        var timings = fastTimings
        timings.readLimit = scaledRead
        timings.readQueueLimit = scaledQueueLimit
        let gate = ConcurrencyGate(
            limit: 4,
            adaptiveLimit: UsageRead.adaptiveConcurrencyLimit(
                base: 4, readLimit: scaledRead, targetDrainWindow: scaledTarget, maxCap: 20))
        let read = UsageRead(
            api: rig.api, settings: rig.settings, timings: timings, http: try Self.stubHTTP(), vault: MemoryTokenVault(),
            log: quietLog,
            readers: { _ in SlowCountingReader(active: active, peak: peak, duration: Patience.scaled(.milliseconds(100))) },
            testedVersions: { _ in [version] },
            readGate: gate)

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

        #expect(results.count == 40)
        #expect(results.allSatisfy { $0.outcome == .finished }, "sticky high-water scaling must drop zero reads")
        #expect(readings.value.count == 40)
        #expect(peak.value == 10, "40 reads at 15:60 ratio must hold concurrency at 10 across all waves")

        // Once completely idle, the sticky high-water mark resets back to base 4.
        let smallPeak = Locked(0)
        let smallActive = Locked(0)
        let smallRead = UsageRead(
            api: rig.api, settings: rig.settings, timings: timings, http: try Self.stubHTTP(), vault: MemoryTokenVault(),
            log: quietLog,
            readers: { _ in SlowCountingReader(active: smallActive, peak: smallPeak, duration: Patience.scaled(.milliseconds(80))) },
            testedVersions: { _ in [version] },
            readGate: gate)
        await withTaskGroup(of: Void.self) { group in
            for id in credentials.prefix(6) {
                group.addTask {
                    _ = await smallRead.run(helperRequest(
                        .readUsage, credential: id, params: .init(provider: .claude, credentialKind: .login)))
                }
            }
        }
        #expect(smallPeak.value == 4, "sticky high-water cap must reset back to base 4 after draining idle")
    }

    @Test("UsageRead drops an expired queued read without sending .running or invoking the provider reader")
    func usageReadDropsExpiredQueuedReadWithoutRunning() async throws {
        let rig = try HelperRig()
        let gate = ConcurrencyGate(limit: 1)
        #expect(await gate.acquire())
        let readerCalled = Locked(false)
        let id = UUID()
        let folder = try rig.folders.createFresh(for: id)
        try rig.tools.signIn("claude", accountFolder: folder)

        var timings = fastTimings
        timings.readQueueLimit = Patience.scaled(.milliseconds(60))
        let read = UsageRead(
            api: rig.api, settings: rig.settings, timings: timings, http: try Self.stubHTTP(), vault: MemoryTokenVault(),
            log: quietLog,
            readers: { _ in
                FlaggingReader { readerCalled.update { $0 = true } }
            },
            testedVersions: { _ in ["0.0.1"] },
            readGate: gate)
        let request = helperRequest(.readUsage, credential: id, params: .init(provider: .claude, credentialKind: .login))

        let result = await read.run(request)
        gate.release()

        #expect(result.outcome == .failed)
        #expect(result.checks.last == HelperCheckResult(check: .readingTaken, passed: false, failure: .timedOut))
        #expect(!readerCalled.value)
        #expect(!rig.progress(of: request.id).contains { $0.state == .running })
    }

    // MARK: Verify All concurrency cap (M8)

    @Test("AddChecks.verify caps concurrent verification runs")
    func verifyAllRespectsConcurrencyGate() async throws {
        let rig = try HelperRig()
        let active = Locked(0)
        let peak = Locked(0)
        let prober = CountingProber(active: active, peak: peak, duration: Patience.scaled(.milliseconds(80)))
        var checks = AddChecks(api: rig.api, settings: rig.settings, timings: fastTimings, prober: prober, log: quietLog)
        checks.verifyGate = ConcurrencyGate(limit: 2)

        let credentials = (0..<6).map { _ in UUID() }
        for id in credentials {
            let folder = try rig.folders.createFresh(for: id)
            try rig.tools.signIn("claude", accountFolder: folder)
        }

        let capturedChecks = checks
        let results = await withTaskGroup(of: HelperRequestResult.self) { group in
            for id in credentials {
                group.addTask {
                    await capturedChecks.verify(helperRequest(
                        .verify, credential: id, params: .init(provider: .claude, credentialKind: .login)))
                }
            }
            var collected: [HelperRequestResult] = []
            for await item in group { collected.append(item) }
            return collected
        }

        #expect(results.count == 6)
        #expect(results.allSatisfy { $0.outcome == .finished })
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
            api: rig.api, settings: rig.settings, timings: readTimings, http: try Self.stubHTTP(), vault: MemoryTokenVault(),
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

    private static func stubHTTP() throws -> ProviderHTTP {
        try ProviderHTTP(
            executableURL: URL(fileURLWithPath: "/test/LeverageHelper"),
            environment: [:],
            standIn: ProviderHTTP.StandIn { _ in .reply(finishes: false) })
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

    private struct FlaggingReader: UsageReader {
        let onRead: @Sendable () -> Void

        func read(_ account: ReaderAccount) async throws -> UsageReading {
            onRead()
            return UsageReading(state: .ok)
        }
    }

    private struct CountingProber: TestPrompting {
        let active: Locked<Int>
        let peak: Locked<Int>
        let duration: Duration

        func answers(
            _ entry: ProviderEntry, tool: LocatedTool, accountFolder: URL?, settings: HelperSettings
        ) async -> Bool {
            let current = active.update { value -> Int in
                value += 1
                return value
            }
            peak.update { $0 = max($0, current) }
            defer { active.update { $0 -= 1 } }
            try? await Task.sleep(for: duration)
            return true
        }
    }
}
