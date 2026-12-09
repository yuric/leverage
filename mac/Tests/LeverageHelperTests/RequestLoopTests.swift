import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageHelper

/// The helper's loop: `GET /v1/helper/next`, one task per request, its
/// result reported, exit code 3 on `401` (PK-4, CL-31).
@Suite("Request loop", .timeLimit(.minutes(Patience.minutes(1))))
struct RequestLoopTests {
    /// Hands out the requests in order, then answers nothing, as a long
    /// poll that comes back empty.
    final class Queue: @unchecked Sendable {
        private let lock = NSLock()
        private var waiting: [Result<HelperRequest, any Error>]
        private(set) var polls = 0

        init(_ items: [Result<HelperRequest, any Error>]) { waiting = items }

        func next() async throws -> HelperNext {
            let item: Result<HelperRequest, any Error>? = lock.withLock {
                polls += 1
                return waiting.isEmpty ? nil : waiting.removeFirst()
            }
            guard let item else {
                try await Task.sleep(for: .milliseconds(20))
                return HelperNext(request: nil)
            }
            return HelperNext(request: try item.get())
        }

        var pollCount: Int { lock.withLock { polls } }
    }

    /// A gate a handler waits behind until the test opens it.
    final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var open = false
        func release() { lock.withLock { open = true } }
        func wait() async {
            while !lock.withLock({ open }) { try? await Task.sleep(for: .milliseconds(10)) }
        }
    }

    final class Handled: @unchecked Sendable {
        private let lock = NSLock()
        private var ids: [UUID] = []
        func add(_ id: UUID) { lock.withLock { ids.append(id) } }
        var all: [UUID] { lock.withLock { ids } }
    }

    private func results(_ api: FakeHelperAPI) -> [String] {
        api.calls.filter { $0.operation == .reportRequestResult }.compactMap { $0.path["id"] }
    }

    @Test("a long wait in one request does not block another")
    func longWaitDoesNotBlock() async throws {
        let rig = try HelperRig()
        let slow = helperRequest(.runAddChecks, credential: UUID())
        let quick = helperRequest(.stopSeat, seat: UUID())
        let queue = Queue([.success(slow), .success(quick)])
        rig.api.script { $0.next = { _ in try await queue.next() } }
        let gate = Gate()
        let loop = RequestLoop(api: rig.api, timings: fastTimings, log: quietLog) { request in
            if request.id == slow.id { await gate.wait() }
            return HelperRequestResult(outcome: .finished, checks: [], toolVersion: nil)
        }

        let running = Task { await loop.run() }
        #expect(await eventually { results(rig.api) == [quick.id.contractString] })
        gate.release()
        #expect(await eventually { results(rig.api) == [quick.id.contractString, slow.id.contractString] })
        running.cancel()
        #expect(await running.value == .cancelled)
    }

    @Test("401 ends the loop with the helper's exit code 3")
    func unauthorizedExits() async throws {
        let rig = try HelperRig()
        rig.api.script { $0.next = { _ in throw TransportError(code: .unauthenticated, message: "made up") } }
        let loop = RequestLoop(api: rig.api, timings: fastTimings, log: quietLog) { _ in nil }

        let end = await loop.run()

        #expect(end == .unauthorized)
        #expect(HelperExitCode.code(for: end) == 3)
        #expect(HelperExitCode.unauthorized == 3)
    }

    @Test("a 401 with no transport body also ends the loop")
    func unexpected401Exits() async throws {
        let rig = try HelperRig()
        rig.api.script { $0.next = { _ in throw LeverageClientError.unexpectedStatus(401) } }
        let loop = RequestLoop(api: rig.api, timings: fastTimings, log: quietLog) { _ in nil }

        #expect(await loop.run() == .unauthorized)
    }

    @Test("after another error it asks again, pausing no more than 2 seconds")
    func errorIsRetried() async throws {
        let rig = try HelperRig()
        let request = helperRequest(.stopSeat, seat: UUID())
        let queue = Queue([.failure(URLError(.networkConnectionLost)), .success(request)])
        let asks = Locked<[ContinuousClock.Instant]>([])
        rig.api.script {
            $0.next = { _ in
                asks.update { $0.append(.now) }
                return try await queue.next()
            }
        }
        let loop = RequestLoop(api: rig.api, timings: HelperTimings.standard, log: quietLog) { _ in
            HelperRequestResult(outcome: .finished, checks: [], toolVersion: nil)
        }
        // The pause is the timing's, and the timing is at most 2 seconds.
        // Both are measured without the wall clock's load: the timing is
        // read, and the gap between the two asks can only be longer than the
        // pause the loop scheduled, never shorter.
        #expect(HelperTimings.standard.pauseAfterError <= .seconds(2))

        let running = Task { await loop.run() }
        #expect(await eventually { results(rig.api) == [request.id.contractString] })
        running.cancel()
        _ = await running.value
        let times = asks.value
        try #require(times.count >= 2)
        #expect(times[1] - times[0] >= HelperTimings.standard.pauseAfterError, "it pauses before asking again")
    }

    @Test("it long-polls with the wait the timings give")
    func longPolls() async throws {
        let rig = try HelperRig()
        let waits = Handled()
        rig.api.script {
            $0.next = { wait in
                if wait == 1 { waits.add(UUID()) }
                try await Task.sleep(for: .milliseconds(20))
                return HelperNext(request: nil)
            }
        }
        let loop = RequestLoop(api: rig.api, timings: fastTimings, log: quietLog) { _ in nil }

        let running = Task { await loop.run() }
        #expect(await eventually { waits.all.count >= 2 })
        running.cancel()
        _ = await running.value
        #expect(HelperTimings.standard.longPollSeconds == 30)
    }

    @Test("a request handed out again while it runs is handled once")
    func sameRequestOnce() async throws {
        let rig = try HelperRig()
        let request = helperRequest(.runAddChecks, credential: UUID())
        let queue = Queue([.success(request), .success(request), .success(request)])
        rig.api.script { $0.next = { _ in try await queue.next() } }
        let gate = Gate()
        let handled = Handled()
        let loop = RequestLoop(api: rig.api, timings: fastTimings, log: quietLog) { request in
            handled.add(request.id)
            await gate.wait()
            return HelperRequestResult(outcome: .finished, checks: [], toolVersion: nil)
        }

        let running = Task { await loop.run() }
        #expect(await eventually { queue.pollCount >= 4 })
        gate.release()
        #expect(await eventually { results(rig.api).count == 1 })
        running.cancel()
        _ = await running.value
        #expect(handled.all == [request.id])
    }

    @Test("each result is sent with a key of its own, and a handler that gives none reports nothing")
    func resultKeys() async throws {
        let rig = try HelperRig()
        let first = helperRequest(.stopSeat, seat: UUID())
        let second = helperRequest(.stopSeat, seat: UUID())
        let silent = helperRequest(.stopSeat, seat: UUID())
        let queue = Queue([.success(first), .success(second), .success(silent)])
        rig.api.script { $0.next = { _ in try await queue.next() } }
        let loop = RequestLoop(api: rig.api, timings: fastTimings, log: quietLog) { request in
            request.id == silent.id ? nil : HelperRequestResult(outcome: .finished, checks: [], toolVersion: nil)
        }

        let running = Task { await loop.run() }
        #expect(await eventually { results(rig.api).count == 2 && queue.pollCount >= 5 })
        running.cancel()
        _ = await running.value
        let keys = rig.calls(.reportRequestResult).compactMap(\.key)
        #expect(Set(keys).count == 2)
        #expect(!results(rig.api).contains(silent.id.contractString))
    }

    // A result the server did not take is handed back, so that what the
    // request saved on this Mac can be undone.

    final class HandedBack: @unchecked Sendable {
        private let lock = NSLock()
        private var ids: [UUID] = []
        var record: RequestLoop.Unaccepted { { [self] request, _ in lock.withLock { ids.append(request.id) } } }
        var all: [UUID] { lock.withLock { ids } }
    }

    private static let finished = HelperRequestResult(outcome: .finished, checks: [], toolVersion: nil)

    @Test("a result the server takes is not handed back")
    func acceptedIsNotHandedBack() async throws {
        let rig = try HelperRig()
        let request = helperRequest(.runAddChecks, credential: UUID())
        let queue = Queue([.success(request)])
        rig.api.script { $0.next = { _ in try await queue.next() } }
        let back = HandedBack()
        let loop = RequestLoop(api: rig.api, timings: fastTimings, log: quietLog, onUnaccepted: back.record) { _ in
            Self.finished
        }

        let running = Task { await loop.run() }
        #expect(await eventually { results(rig.api) == [request.id.contractString] })
        running.cancel()
        _ = await running.value
        #expect(back.all.isEmpty)
    }

    @Test("a result the server refuses is handed back once, and not sent again")
    func refusedIsHandedBack() async throws {
        let rig = try HelperRig()
        let request = helperRequest(.runAddChecks, credential: UUID())
        let queue = Queue([.success(request)])
        rig.api.script {
            $0.next = { _ in try await queue.next() }
            $0.reportRequestResult = { _, _, _ in throw TransportError(code: .notFound, message: "made up") }
        }
        let back = HandedBack()
        let loop = RequestLoop(api: rig.api, timings: fastTimings, log: quietLog, onUnaccepted: back.record) { _ in
            Self.finished
        }

        let running = Task { await loop.run() }
        #expect(await eventually { back.all == [request.id] })
        running.cancel()
        _ = await running.value
        #expect(back.all == [request.id])
        #expect(results(rig.api).count == 1)
    }

    @Test("a finished Add with a lost reply is kept on shutdown")
    func lostAddReplyOnShutdown() async throws {
        let rig = try HelperRig()
        let request = helperRequest(.runAddChecks, credential: UUID())
        let queue = Queue([.success(request)])
        rig.api.script {
            $0.next = { _ in try await queue.next() }
            $0.reportRequestResult = { _, _, _ in throw URLError(.cannotConnectToHost) }
        }
        let back = HandedBack()
        let loop = RequestLoop(api: rig.api, timings: fastTimings, log: quietLog, onUnaccepted: back.record) { _ in
            Self.finished
        }

        let running = Task { await loop.run() }
        #expect(await eventually { results(rig.api).count >= 2 })
        #expect(back.all.isEmpty, "it is still being sent")
        running.cancel()
        _ = await running.value
        #expect(back.all.isEmpty)
    }

    @Test("a result that came once the helper was stopping is handed back, and never sent")
    func lateResultIsHandedBack() async throws {
        let rig = try HelperRig()
        let request = helperRequest(.runAddChecks, credential: UUID())
        let queue = Queue([.success(request)])
        rig.api.script { $0.next = { _ in try await queue.next() } }
        let started = Gate(), stopping = Gate()
        let back = HandedBack()
        let loop = RequestLoop(api: rig.api, timings: fastTimings, log: quietLog, onUnaccepted: back.record) { _ in
            started.release()
            await stopping.wait()
            return Self.finished
        }

        let running = Task { await loop.run() }
        await started.wait()
        running.cancel()
        // The loop waits for its requests; this one ends after the stop.
        try await Task.sleep(for: .milliseconds(50))
        stopping.release()
        _ = await running.value
        #expect(back.all == [request.id])
        #expect(results(rig.api).isEmpty)
    }

    @Test("a result the network lost is sent again with the same key until it is accepted")
    func resultSentAgain() async throws {
        let rig = try HelperRig()
        let start = helperRequest(.stopSeat, seat: UUID())
        let queue = Queue([.success(start)])
        let failures = Locked(2)
        rig.api.script {
            $0.next = { _ in try await queue.next() }
            $0.reportRequestResult = { _, _, key in
                let fail = failures.update { left -> Bool in
                    defer { left -= 1 }
                    return left > 0
                }
                if fail { throw URLError(.networkConnectionLost) }
                return .completed(.object([:]), key: key.value, command: .reportRequestResult)
            }
        }
        let loop = RequestLoop(api: rig.api, timings: fastTimings, log: quietLog) { _ in
            HelperRequestResult(outcome: .finished, checks: [], toolVersion: nil)
        }

        let running = Task { await loop.run() }
        #expect(await eventually { results(rig.api).count == 3 })
        try await Task.sleep(for: .milliseconds(200))
        running.cancel()
        _ = await running.value
        let keys = rig.calls(.reportRequestResult).compactMap(\.key)
        #expect(keys.count == 3)
        #expect(Set(keys).count == 1, "every send of one result carries its one key")
    }

    /// Runs a loop that is handed one request whose result `report` answers
    /// (it throws to fail a send), lets it settle, stops it, and returns how
    /// many times the result was sent.
    private func runOneRequest(
        timings: HelperTimings, waitingFor sendsNeeded: Int = 1, report: @escaping @Sendable (Int) throws -> Void
    ) async throws -> Int {
        let rig = try HelperRig()
        let start = helperRequest(.stopSeat, seat: UUID())
        let queue = Queue([.success(start)])
        let sends = Locked(0)
        rig.api.script {
            $0.next = { _ in try await queue.next() }
            $0.reportRequestResult = { _, _, key in
                let number = sends.update { count -> Int in
                    count += 1
                    return count
                }
                try report(number)
                return .completed(.object([:]), key: key.value, command: .reportRequestResult)
            }
        }
        let loop = RequestLoop(api: rig.api, timings: timings, log: quietLog) { _ in
            HelperRequestResult(outcome: .finished, checks: [], toolVersion: nil)
        }
        let running = Task { await loop.run() }
        #expect(await eventually { sends.value >= sendsNeeded && queue.pollCount >= 5 })
        try await Task.sleep(for: .milliseconds(300))
        running.cancel()
        _ = await running.value
        return sends.value
    }

    @Test("a status the API answers a request it will not take with is final, and any other is sent again", arguments: [
        (503, 2), (500, 2), (502, 2), (423, 2), (429, 2), (400, 1), (401, 1), (404, 1), (409, 1), (422, 1),
    ])
    func statusDecidesWhetherToSendAgain(status: Int, sends: Int) async throws {
        let count = try await runOneRequest(
            timings: fastTimings,
            report: { number in if number == 1 { throw LeverageClientError.unexpectedStatus(status) } })
        #expect(count == sends)
    }

    @Test("a result that never gets through is given up on after reportAttempts sends")
    func resultGivenUp() async throws {
        var timings = fastTimings
        timings.pauseAfterError = .zero
        let count = try await runOneRequest(
            timings: timings, waitingFor: RequestLoop.reportAttempts,
            report: { _ in throw URLError(.networkConnectionLost) })
        #expect(count == RequestLoop.reportAttempts)
    }

    @Test(
        "the result of a Share or a removal that could not be sent is kept, and sent again with its key once polling answers",
        arguments: [HelperRequestKind.setShare, .removeApp])
    func changeResultKept(kind: HelperRequestKind) async throws {
        let rig = try HelperRig()
        let change = helperRequest(kind, params: HelperRequestParams(taskID: UUID(), actionID: UUID()))
        let queue = Queue([.success(change)])
        let sends = Locked(0)
        let back = Locked(0)
        // The local API is out of reach for more sends than one result is
        // tried, then answers again.
        let lost = RequestLoop.reportAttempts + 5
        rig.api.script {
            $0.next = { _ in try await queue.next() }
            $0.reportRequestResult = { _, _, key in
                let number = sends.update { count -> Int in
                    count += 1
                    return count
                }
                if number <= lost { throw URLError(.cannotConnectToHost) }
                return .completed(.object([:]), key: key.value, command: .reportRequestResult)
            }
        }
        var timings = fastTimings
        timings.pauseAfterError = .zero
        let handled = Locked(0)
        let loop = RequestLoop(
            api: rig.api, timings: timings, log: quietLog, onUnaccepted: { _, _ in back.update { $0 += 1 } },
            handle: { _ in
                handled.update { $0 += 1 }
                return HelperRequestResult(outcome: .finished, checks: [], toolVersion: nil)
            })
        let running = Task { await loop.run() }
        #expect(await eventually { sends.value == lost + 1 })
        try await Task.sleep(for: .milliseconds(300))
        running.cancel()
        _ = await running.value
        #expect(sends.value == lost + 1, "once taken it is not sent again")
        #expect(handled.value == 1, "the change itself is not made again")
        #expect(back.value == 0, "it was never given up on")
        let calls = rig.calls(.reportRequestResult)
        #expect(Set(calls.compactMap(\.key)).count == 1, "every send carries the result's one key")
        #expect(Set(calls.compactMap { $0.path["id"] }) == [change.id.contractString])
    }

    /// An answer to a result's send, in the shapes the transport gives
    /// them (`HTTPTransport.command`): a decoded outcome for 200, 202 and
    /// 409, a `TransportError` for a status whose body names its code, the
    /// bare status otherwise, and the network's own error.
    enum Answer: String, Sendable, CaseIterable {
        case serviceUnavailable, workspaceLocked, lockedRefusal, pending, bare503, bare423, bare429, invalidBody, network
        case invalidState, forbidden, malformed, invalid, keyReused, notFound, unauthenticated, bare409, bare404

        /// The answers that say the server will never take the result.
        static let final: [Answer] = [
            .invalidState, .forbidden, .malformed, .invalid, .keyReused, .notFound, .unauthenticated, .bare409, .bare404,
        ]
        static let passing: [Answer] = allCases.filter { !final.contains($0) }

        func give(_ key: IdempotencyKey) throws -> PlainOutcome {
            func refusal(_ code: RefusalCode) -> PlainOutcome {
                .refused(Refusal(code: code, ruleID: nil, reason: nil), key: key.value, command: .reportRequestResult)
            }
            func transport(_ code: TransportErrorCode) -> TransportError { TransportError(code: code, message: "made up") }
            switch self {
            case .serviceUnavailable: throw transport(.serviceUnavailable)
            case .workspaceLocked: throw transport(.workspaceLocked)
            case .lockedRefusal: return refusal(.workspaceLocked)
            case .pending: return .pending(key: key.value, command: .reportRequestResult)
            case .bare503: throw LeverageClientError.unexpectedStatus(503)
            case .bare423: throw LeverageClientError.unexpectedStatus(423)
            case .bare429: throw LeverageClientError.unexpectedStatus(429)
            case .invalidBody: throw LeverageClientError.invalidBody
            case .network: throw URLError(.cannotConnectToHost)
            case .invalidState: return refusal(.invalidState)
            case .forbidden: return refusal(.forbidden)
            case .malformed: throw transport(.malformed)
            case .invalid: throw transport(.invalid)
            case .keyReused: throw transport(.keyReused)
            case .notFound: throw transport(.notFound)
            case .unauthenticated: throw transport(.unauthenticated)
            case .bare409: throw LeverageClientError.unexpectedStatus(409)
            case .bare404: throw LeverageClientError.unexpectedStatus(404)
            }
        }
    }

    /// Runs one Share request whose result is answered `first` for
    /// `times` sends and `then` after; gives the sends made and how often
    /// the result was handed back.
    private func changeSends(
        _ first: Answer, times: Int, then: Answer? = nil, kind: HelperRequestKind = .setShare
    ) async throws -> (sends: Int, back: Int, keys: Int) {
        let rig = try HelperRig()
        let change = helperRequest(kind, params: HelperRequestParams(taskID: UUID(), actionID: UUID()))
        let queue = Queue([.success(change)])
        let sends = Locked(0)
        let back = Locked(0)
        rig.api.script {
            $0.next = { _ in try await queue.next() }
            $0.reportRequestResult = { _, _, key in
                let number = sends.update { count -> Int in
                    count += 1
                    return count
                }
                if number <= times { return try first.give(key) }
                if let then { return try then.give(key) }
                return .completed(.object([:]), key: key.value, command: .reportRequestResult)
            }
        }
        var timings = fastTimings
        timings.pauseAfterError = .zero
        let loop = RequestLoop(
            api: rig.api, timings: timings, log: quietLog, onUnaccepted: { _, _ in back.update { $0 += 1 } },
            handle: { _ in HelperRequestResult(outcome: .finished, checks: [], toolVersion: nil) })
        let running = Task { await loop.run() }
        #expect(await eventually { Answer.final.contains(first) ? back.value == 1 : sends.value > times })
        try await Task.sleep(for: .milliseconds(250))
        running.cancel()
        _ = await running.value
        return (sends.value, back.value, Set(rig.calls(.reportRequestResult).compactMap(\.key)).count)
    }

    @Test("an expired helper token cannot settle an earlier Add report whose reply was lost")
    func expiredAfterLostAddReply() async throws {
        let ended = try await changeSends(.network, times: 1, then: .unauthenticated, kind: .runAddChecks)
        #expect(ended.sends == 2 && ended.back == 0 && ended.keys == 1)
    }

    @Test("an explicit workspace-lock refusal followed by a final refusal still rolls back the Add")
    func refusedAfterTemporaryRefusal() async throws {
        let ended = try await changeSends(.lockedRefusal, times: 1, then: .invalidState, kind: .runAddChecks)
        #expect(ended.sends == 2 && ended.back == 1 && ended.keys == 1)
    }

    @Test("an exhausted workspace-lock window keeps the result until polling succeeds")
    func workspaceLockEndsDeliveryWindow() async throws {
        let rig = try HelperRig()
        let request = helperRequest(.setShare, params: HelperRequestParams(taskID: UUID(), actionID: UUID()))
        let queue = Queue([.success(request)])
        let gate = Gate()
        rig.api.script {
            $0.next = { _ in
                if queue.pollCount > 0 { await gate.wait() }
                return try await queue.next()
            }
            $0.reportRequestResult = { _, _, _ in throw TransportError(code: .workspaceLocked, message: "locked") }
        }
        let loop = RequestLoop(api: rig.api, timings: fastTimings, log: quietLog) { _ in Self.finished }
        let running = Task { await loop.run() }
        #expect(await eventually { loop.kept.all.contains { $0.request.id == request.id } })
        #expect(results(rig.api) == [request.id.contractString])
        running.cancel()
        gate.release()
        _ = await running.value
    }

    @Test("a kept result the server then refuses is handed back, and not sent again")
    func keptResultRefused() async throws {
        // A valid 409: the transport gives the decoded refusal, it throws nothing.
        let ended = try await changeSends(.network, times: RequestLoop.reportAttempts, then: .invalidState)
        #expect(ended.sends == RequestLoop.reportAttempts + 1 && ended.back == 1)
    }

    // First review of the follow-ups, findings 2 and 6. One rule: a Share
    // or removal result is dropped only on an answer that says the server
    // will never take it. Every other answer keeps it under its key.
    @Test("a Share or removal result outlasts every answer that is not final, however long it goes on", arguments: Answer.passing)
    func changeResultOutlasts(answer: Answer) async throws {
        let lost = answer == .workspaceLocked ? 2 : RequestLoop.reportAttempts + 5
        let ended = try await changeSends(answer, times: lost)
        #expect(ended.sends == lost + 1, "sent until taken, then no more")
        #expect(ended.back == 0, "never given up on")
        #expect(ended.keys == 1, "every send carries the result's one key")
    }

    @Test("a Share or removal result is dropped at the first answer that says the server will never take it", arguments: Answer.final)
    func changeResultDropped(answer: Answer) async throws {
        let ended = try await changeSends(answer, times: 1)
        #expect(ended.sends == 1 && ended.back == 1)
    }

    @Test("a 409 the transport decoded is a refusal, for any kind of request: the result is handed back once")
    func refusedOutcomeIsHandedBack() async throws {
        let rig = try HelperRig()
        let request = helperRequest(.runAddChecks, credential: UUID())
        let queue = Queue([.success(request)])
        rig.api.script {
            $0.next = { _ in try await queue.next() }
            $0.reportRequestResult = { _, _, key in try Answer.invalidState.give(key) }
        }
        let back = HandedBack()
        let loop = RequestLoop(api: rig.api, timings: fastTimings, log: quietLog, onUnaccepted: back.record) { _ in
            Self.finished
        }
        let running = Task { await loop.run() }
        #expect(await eventually { back.all == [request.id] })
        try await Task.sleep(for: .milliseconds(200))
        running.cancel()
        _ = await running.value
        #expect(back.all == [request.id])
        #expect(results(rig.api).count == 1)
    }

    @Test("the pause between sends of one result grows but is never more than 2 seconds (CL-31)")
    func resultPauseIsCapped() async throws {
        var timings = fastTimings
        timings.pauseAfterError = .milliseconds(1900)
        let stamps = Locked<[ContinuousClock.Instant]>([])
        let count = try await runOneRequest(
            timings: timings, waitingFor: 3,
            report: { number in
                stamps.update { $0.append(.now) }
                if number <= 2 { throw URLError(.networkConnectionLost) }
            })
        #expect(count == 3)
        let times = stamps.value
        let gaps = zip(times.dropFirst(), times).map { $0 - $1 }
        #expect(gaps.count == 2)
        #expect(gaps.allSatisfy { $0 < .milliseconds(2600) }, "no pause is longer than 2 seconds: \(gaps)")
        #expect(gaps.allSatisfy { $0 > .milliseconds(1500) }, "the pauses are kept: \(gaps)")
    }

    @Test("a result the server refused is not sent again")
    func refusedResultNotSentAgain() async throws {
        let rig = try HelperRig()
        let start = helperRequest(.stopSeat, seat: UUID())
        let queue = Queue([.success(start)])
        rig.api.script {
            $0.next = { _ in try await queue.next() }
            $0.reportRequestResult = { _, _, _ in throw TransportError(code: .invalid, message: "made up") }
        }
        let loop = RequestLoop(api: rig.api, timings: fastTimings, log: quietLog) { _ in
            HelperRequestResult(outcome: .finished, checks: [], toolVersion: nil)
        }

        let running = Task { await loop.run() }
        #expect(await eventually { results(rig.api).count == 1 && queue.pollCount >= 5 })
        try await Task.sleep(for: .milliseconds(200))
        running.cancel()
        _ = await running.value
        #expect(results(rig.api).count == 1)
    }

    // MARK: The helper's own dispatch

    @Test("stop_seat still stops a registered run after its credential is forgotten")
    func stopsSeatAfterCredentialIsForgotten() async throws {
        let rig = try HelperRig()
        let runtime = HelperRuntime(api: rig.api, settings: rig.settings, timings: fastTimings, log: quietLog)
        let seat = UUID()
        let credential = UUID()
        _ = try runtime.cleanup.createFolder(for: credential)
        let start = helperRequest(
            .startSeat, seat: seat, credential: credential, params: .init(provider: .claude, role: .builder))
        let started = await runtime.handle(start)
        #expect(started?.outcome == .finished)
        #expect(await runtime.launcher.runningSeats() == [seat])

        await runtime.cleanup.forget(credential)
        let result = await runtime.handle(helperRequest(.stopSeat, seat: seat, credential: credential))
        let remaining = await runtime.launcher.runningSeats()
        let stopped = rig.calls(.reportRunStopped)
        await runtime.shutdown()

        #expect(result?.outcome == .finished)
        #expect(remaining.isEmpty)
        #expect(stopped.map { $0.path["id"] } == [seat.contractString])
    }

    @Test("forget does not cancel a stop_seat already in flight with that credential ID")
    func forgettingCredentialKeepsInFlightStop() async {
        let running = RunningRequests()
        let gate = Gate()
        let credential = UUID()
        running.start(helperRequest(.stopSeat, seat: UUID(), credential: credential)) {
            await gate.wait()
        }

        let workToCancel = running.forget(credential)
        gate.release()
        await running.cancelAll()

        #expect(workToCancel.isEmpty)
    }

    @Test("the helper dispatches read_usage and reports an unavailable reading for a login with no reader")
    func dispatchesUsage() async throws {
        let rig = try HelperRig()
        rig.api.script {
            $0.reportReading = { _, _, key in
                .completed(.object([:]), key: key.value, command: .reportReading)
            }
        }
        let runtime = HelperRuntime(
            api: rig.api, settings: rig.settings, timings: fastTimings, log: quietLog,
            usageReaders: { _ in nil })

        let result = await runtime.handle(helperRequest(
            .readUsage, credential: UUID(), params: .init(provider: .gemini, credentialKind: .login)))

        #expect(result?.checks == [HelperCheckResult(check: .readingTaken, passed: true)])
        #expect(rig.calls(.reportReading).count == 1)
        #expect(try rig.tools.calls().isEmpty)
    }

    @Test("the helper sends each kind to the part that does it")
    func dispatch() async throws {
        let rig = try HelperRig()
        let runtime = HelperRuntime(
            api: rig.api, settings: rig.settings, timings: fastTimings, log: quietLog, prober: StandInPrompt())
        let credential = UUID()
        let seat = UUID()

        let added = await runtime.handle(helperRequest(
            .runAddChecks, credential: credential, params: .init(provider: .codex, credentialKind: .login)))
        #expect(added?.outcome == .finished)
        let verified = await runtime.handle(helperRequest(
            .verify, credential: credential, params: .init(provider: .codex, credentialKind: .login)))
        #expect(verified?.outcome == .finished)
        let signedInAgain = await runtime.handle(helperRequest(
            .openSignIn, credential: credential, params: .init(provider: .codex, credentialKind: .login)))
        #expect(signedInAgain?.outcome == .finished)
        #expect(signedInAgain?.checks.count == 3)
        let started = await runtime.handle(helperRequest(
            .startSeat, seat: seat, credential: credential, params: .init(provider: .codex, role: .reviewer)))
        #expect(started?.outcome == .finished)
        #expect(await eventually { (try? rig.tools.runnerStarts().count) == 1 })
        let stopped = await runtime.handle(helperRequest(.stopSeat, seat: seat))
        #expect(stopped?.outcome == .finished)
        #expect(rig.calls(.reportRunStopped).count == 1)
    }

    @Test("a request cancelled before pickup reports failed without starting work or forgetting its credential")
    func cancelRequestBeforePickup() async throws {
        let rig = try HelperRig()
        let running = RunningRequests()
        let queued = helperRequest(.runAddChecks, credential: UUID(), params: .init(provider: .gemini, credentialKind: .login))
        let executed = Locked(false)
        _ = running.cancelRequest(queued.id)

        let queue = Queue([.success(queued)])
        let reported = Locked<[HelperRequestResult]>([])
        rig.api.script {
            $0.next = { _ in try await queue.next() }
            $0.reportRequestResult = { _, result, key in
                reported.update { $0.append(result) }
                return .completed(.object([:]), key: key.value, command: .reportRequestResult)
            }
        }
        let loop = RequestLoop(api: rig.api, timings: fastTimings, log: quietLog, running: running) { _ in
            executed.value = true
            return HelperRequestResult(outcome: .finished, checks: [], toolVersion: nil)
        }
        let task = Task { await loop.run() }
        #expect(await eventually { reported.value.count == 1 })
        task.cancel()
        _ = await task.value

        #expect(!executed.value)
        #expect(reported.value.first?.outcome == .failed)
        #expect(!running.isForgotten(queued.credentialID!))
    }

    @Test("a request cancelled between start and attachWork still reports failed and never hangs picked_up")
    func cancelRequestBetweenStartAndAttachWork() async throws {
        let rig = try HelperRig()
        let running = RunningRequests()
        let credential = UUID()
        let request = helperRequest(.runAddChecks, credential: credential, params: .init(provider: .gemini, credentialKind: .login))
        let queue = Queue([.success(request)])
        let reported = Locked<[HelperRequestResult]>([])
        let workCancelled = Locked(false)
        let enteredAttachHook = Gate()
        let releaseAttachHook = Gate()

        rig.api.script {
            $0.next = { _ in try await queue.next() }
            $0.reportRequestResult = { _, result, key in
                reported.update { $0.append(result) }
                return .completed(.object([:]), key: key.value, command: .reportRequestResult)
            }
        }
        var loop = RequestLoop(api: rig.api, timings: fastTimings, log: quietLog, running: running) { _ in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(20))
            }
            workCancelled.value = true
            return nil
        }
        loop.beforeAttachWork = { id in
            guard id == request.id else { return }
            enteredAttachHook.release()
            await releaseAttachHook.wait()
        }

        let loopTask = Task { await loop.run() }
        await enteredAttachHook.wait()
        let cancelled = running.cancelRequest(request.id)
        releaseAttachHook.release()
        await cancelled.awaitWork?()

        #expect(await eventually { reported.value.count == 1 })
        loopTask.cancel()
        _ = await loopTask.value

        #expect(cancelled.credentialID == credential)
        #expect(workCancelled.value)
        #expect(reported.value.first?.outcome == .failed)
        #expect(!running.isForgotten(credential))
    }

    @Test("pendingCancels evicts only the oldest ID in FIFO order when exceeding capacity")
    func pendingCancelsBoundedFIFO() {
        let running = RunningRequests()
        var ids: [UUID] = []
        for _ in 0...RunningRequests.maxPendingCancels {
            let id = UUID()
            ids.append(id)
            _ = running.cancelRequest(id)
        }
        let oldest = ids[0]
        let secondOldest = ids[1]
        let newest = ids[ids.count - 1]

        #expect(!running.takePendingCancel(oldest))
        #expect(running.takePendingCancel(secondOldest))
        #expect(running.takePendingCancel(newest))
    }
}
