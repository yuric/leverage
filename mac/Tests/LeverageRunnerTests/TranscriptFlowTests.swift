import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageRunner

// Synthetic fixtures. The PEM headers are assembled at runtime so the push
// scanner's private-key rule stays active for this repository.
fileprivate let pemPrivate = "-----BEGIN " + "PRIVATE KEY-----"

/// A builder's run transcript (FR-200) and its earlier runs (FR-201),
/// against FakeAgentAPI and a scripted tool: each prompt is sent before the
/// tool runs, what the tool showed after it, an interruption's note before
/// the run ends, and recording never changes the build.
@Suite("Run transcripts in the builder", .timeLimit(.minutes(Patience.minutes(1))))
struct TranscriptFlowTests {
    let taskID = UUID()
    let firstID = UUID()
    let secondID = UUID()

    func criteria() -> [Criterion] {
        [
            Fixture.criterion(taskID, 1, "The copy names this year's prices.", id: firstID),
            Fixture.criterion(taskID, 2, "The layout matches the rest of the site.", id: secondID),
        ]
    }

    /// A builder loop that claims the task once, with `previousRuns` in its
    /// briefing, and stops once it submitted or gave the task back.
    func builder(
        _ harness: Harness, driver: any ToolDriver, previousRuns: [TaskRun] = [],
        interruption: Interruption? = nil, redaction: TranscriptRedaction = .none
    ) -> RunnerLoop {
        let loop = harness.loop(.builder, driver: driver, interruption: interruption, redaction: redaction)
        let claim = Fixture.claim(
            taskID, criteria: criteria(), workReference: harness.existingWork.path, previousRuns: previousRuns)
        harness.api.script {
            $0.claimNextTask = { _ in .completed(claim, key: "k", command: .claim) }
            $0.acknowledgeTaskBriefing = { _, _, _ in Fixture.done(.acknowledgeBriefing) }
            $0.startCriterion = { _, _, _ in Fixture.done(.startCriterion) }
            $0.passCriterion = { _, _, _, _ in Fixture.done(.passCriterion) }
            $0.submitTask = { _, _, _ in Fixture.done(.submit) }
            $0.releaseTask = { _, _, _ in Fixture.done(.release) }
            $0.heartbeatTask = { _, _ in Fixture.beat() }
        }
        harness.next([NextItem(kind: .task)], then: loop)
        return loop
    }

    static let evidence = "Done.\nLEVERAGE-EVIDENCE: proof.txt in the work folder"

    @Test("each prompt is sent before its tool runs; positions continue across criteria; all is sent before the submit")
    func promptBeforeTool() async throws {
        let harness = try Harness()
        let api = harness.api
        let promptSentFirst = Counter()
        let driver = ScriptedDriver(request: { request in
            let sent = api.calls.filter { $0.operation == .recordTranscript }
                .flatMap { $0.body?["entries"]?.arrayValue ?? [] }
            if sent.contains(where: { $0["kind"] == .string("prompt") && $0["text"] == .string(request.prompt) }) {
                promptSentFirst.increment()
            }
            return .answer(Self.evidence, tokens: 1)
        })
        let loop = builder(harness, driver: driver)

        #expect(await runToEnd(loop) == 0)
        #expect(harness.calls(.submitTask).count == 1)
        #expect(promptSentFirst.value == 2, "both prompts were sent before their tools ran")
        let entries = try harness.transcriptEntries()
        #expect(entries.map(\.position) == [0, 1, 2, 3])
        #expect(entries.map(\.kind) == [.prompt, .agent, .prompt, .agent])
        #expect(entries[0].text == driver.runs[0].prompt)
        #expect(entries[1].text == Self.evidence)
        #expect(entries[2].text.contains("criterion 2"))
        let batches = try harness.transcriptBatches()
        // The submit ends the seat's hold, and the server ends the run
        // complete: nothing is sent after it, where it would be refused.
        #expect(batches.allSatisfy { $0.request.state == nil })
        let operations = api.calls.map(\.operation)
        let submitted = try #require(operations.firstIndex(of: .submitTask))
        #expect(operations.lastIndex(of: .recordTranscript).map { $0 < submitted } == true)
        #expect(Set(batches.map(\.key)).count == batches.count, "each batch has a key of its own")
        #expect(driver.runs.allSatisfy { $0.readableFolders.isEmpty && !$0.prompt.contains("Previous runs") })
    }

    @Test("a release sends what was recorded first and nothing after it")
    func releaseHandsOver() async throws {
        let harness = try Harness()
        let api = harness.api
        let driver = ScriptedDriver { _, _ in .fail(.exited(1)) }
        let loop = builder(harness, driver: driver)

        #expect(await runToEnd(loop) == 0)
        let operations = api.calls.map(\.operation)
        let released = try #require(operations.firstIndex(of: .releaseTask))
        #expect(operations.lastIndex(of: .recordTranscript).map { $0 < released } == true)
        #expect(try harness.transcriptBatches().allSatisfy { $0.request.state == nil })
        #expect(try harness.transcriptEntries().first?.position == 0)
    }

    @Test("a forgotten task's recorder is replaced: the next run on the task numbers from 0")
    func forgottenRecorder() async throws {
        let book = TranscriptBook()
        let api = FakeAgentAPI()
        let make = { TranscriptRecorder(taskID: self.taskID, api: api) }
        let first = book.recorder(for: taskID, fresh: false, make: make)
        await first.handedOver()
        #expect(book.recorder(for: taskID, fresh: false, make: make) === first)
        book.forget(taskID)
        let next = book.recorder(for: taskID, fresh: false, make: make)
        #expect(next !== first)
        #expect(await next.isHandedOver == false)
    }

    @Test("a submit that is not taken leaves the run with the seat: it ends complete as before")
    func submitNotTaken() async throws {
        let harness = try Harness()
        let driver = ScriptedDriver { _, _ in .answer(Self.evidence, tokens: 1) }
        let loop = builder(harness, driver: driver)
        harness.api.script { $0.submitTask = { _, _, _ in Fixture.refused(.leaseExpired, .submit) } }

        #expect(await runToEnd(loop) == 0)
        #expect(harness.calls(.submitTask).count == 1)
        #expect(try harness.transcriptBatches().allSatisfy { $0.request.state == nil },
                "the lease is gone: nothing is sent after the refusal")
    }

    @Test("a limit or a sign-out: the prompt, what the output showed and a note naming it are sent before the run ends",
          arguments: [("run-limit-five-hour.json", TranscriptRecorder.limitNote),
                      ("run-signed-out.json", TranscriptRecorder.signedOutNote)])
    func interruption(file: String, note: String) async throws {
        let harness = try Harness()
        let reply = try ReplyFile("claude", file)
        let driver = ScriptedDriver { _, _ in .failRun(.exited(1), reply.record) }
        driver.reader = ClaudeCodeTranslation()
        let loop = builder(
            harness, driver: driver,
            interruption: Interruption(
                provider: .claude, hasCredential: true, waits: InterruptionTests.noWaits,
                signInStatus: StatusAnswers(.signedIn).check))

        #expect(await runToEnd(loop) == 5)
        #expect(loop.endReport?.taskID == taskID)
        let entries = try harness.transcriptEntries()
        #expect(entries.map(\.kind) == [.prompt, .note, .note, .note])
        #expect(entries[1].text.hasPrefix("The tool reported an error: "))
        #expect(entries[2].text == "The tool run failed: the tool exited with code 1.")
        #expect(entries.last?.text == note)
        let batches = try harness.transcriptBatches()
        #expect(batches.last?.request.state == .complete)
        #expect(batches.compactMap(\.request.providerThreadID) == [reply.marker], "the session id, sent once")
        #expect(harness.calls(.releaseTask).isEmpty)
    }

    @Test("a batch that did not reach the server is sent again, unchanged and under the same key")
    func retrySameKey() async throws {
        let harness = try Harness()
        let tries = Counter()
        harness.api.script {
            $0.recordTranscript = { _, _, key in
                if tries.increment() == 1 { throw URLError(.notConnectedToInternet) }
                return .completed(nil, key: key.value, command: .recordTranscript)
            }
        }
        let loop = builder(harness, driver: ScriptedDriver { _, _ in .answer(Self.evidence, tokens: 1) })

        #expect(await runToEnd(loop) == 0)
        #expect(harness.calls(.submitTask).count == 1)
        let calls = harness.calls(.recordTranscript)
        #expect(calls.count >= 3)
        #expect(calls[0].key == calls[1].key)
        #expect(calls[0].body == calls[1].body)
        #expect(try harness.transcriptEntries().map(\.position) == [0, 1, 2, 3])
        #expect(try harness.transcriptBatches().allSatisfy { $0.request.state != .truncated })
    }

    @Test("a refused batch changes nothing in the build, logs nothing of the transcript, and the next send says truncated")
    func refusedUpload() async throws {
        let harness = try Harness()
        let tries = Counter()
        harness.api.script {
            $0.recordTranscript = { _, _, key in
                if tries.increment() == 1 {
                    return .refused(
                        Refusal(code: .invalidState, ruleID: nil, reason: nil), key: key.value,
                        command: .recordTranscript)
                }
                return .completed(nil, key: key.value, command: .recordTranscript)
            }
        }
        let lines = LogLines()
        let loop = harness.loop(.builder, driver: ScriptedDriver { _, _ in .answer(Self.evidence, tokens: 1) },
                                log: lines.log)
        let claim = Fixture.claim(taskID, criteria: criteria(), workReference: harness.existingWork.path)
        harness.api.script {
            $0.claimNextTask = { _ in .completed(claim, key: "k", command: .claim) }
            $0.acknowledgeTaskBriefing = { _, _, _ in Fixture.done(.acknowledgeBriefing) }
            $0.startCriterion = { _, _, _ in Fixture.done(.startCriterion) }
            $0.passCriterion = { _, _, _, _ in Fixture.done(.passCriterion) }
            $0.submitTask = { _, _, _ in Fixture.done(.submit) }
            $0.heartbeatTask = { _, _ in Fixture.beat() }
        }
        harness.next([NextItem(kind: .task)], then: loop)

        #expect(await runToEnd(loop) == 0)
        #expect(harness.calls(.passCriterion).count == 2)
        #expect(harness.calls(.submitTask).count == 1)
        #expect(harness.calls(.releaseTask).isEmpty)
        let batches = try harness.transcriptBatches()
        #expect(batches.count >= 2)
        #expect(batches[1].request.state == .truncated)
        #expect(lines.lines.allSatisfy { !$0.contains("LEVERAGE-EVIDENCE") && !$0.contains("record_transcript") })
    }

    @Test("the seat's token and the run's API token never reach the transcript")
    func redaction() async throws {
        let harness = try Harness()
        let seatToken = "lvs_made-up-seat-token-for-transcripts"
        let apiKey = "sk-made-up-api-key-for-transcripts"
        let driver = ScriptedDriver { _, _ in
            .answer("I used \(seatToken) and \(apiKey).\nLEVERAGE-EVIDENCE: proof.txt", tokens: 1)
        }
        let loop = builder(
            harness, driver: driver,
            redaction: TranscriptRedaction(seatToken: seatToken, providerToken: ProviderSecret(apiKey)))

        #expect(await runToEnd(loop) == 0)
        let texts = try harness.transcriptEntries().map(\.text)
        #expect(texts.contains { $0.contains("I used [redacted] and [redacted].") })
        #expect(texts.allSatisfy { !$0.contains(seatToken) && !$0.contains(apiKey) })
        #expect(!"\(TranscriptRedaction(seatToken: seatToken))".contains(seatToken))
    }

    @Test("other Leverage tokens and key-shaped values are redacted too; ordinary text is not")
    func shapedTokens() async throws {
        let harness = try Harness()
        let helper = "lvh_" + String(repeating: "A1b2-_C3d", count: 5).prefix(43)
        let otherSeat = "lvs_made-up-other-seat-token-0001"
        let key = "sk-madeUpKeyForTranscripts0001"
        let driver = ScriptedDriver { _, _ in
            .answer(
                "saw \(helper), \(otherSeat) and \(key); sk-learn and lvs_ stay, so does 2 + 2.\n"
                    + "LEVERAGE-EVIDENCE: proof.txt", tokens: 1)
        }
        let loop = builder(harness, driver: driver, redaction: TranscriptRedaction(seatToken: "lvs_mine-0000000000"))

        #expect(await runToEnd(loop) == 0)
        let texts = try harness.transcriptEntries().map(\.text)
        #expect(texts.contains {
            $0.contains("saw [redacted], [redacted] and [redacted]; sk-learn and lvs_ stay, so does 2 + 2.")
        })
        #expect(texts.allSatisfy { !$0.contains(helper) && !$0.contains(otherSeat) && !$0.contains(key) })
    }

    /// The entries `api` was sent with `record_transcript`.
    func sentEntries(_ api: FakeAgentAPI) throws -> [TranscriptEntry] {
        try api.calls.compactMap(\.body).flatMap { body in
            try LeverageJSON.decoder().decode(RecordTranscriptRequest.self, from: JSONEncoder().encode(body)).entries
        }
    }

    @Test("an opencode tool call's object input and output reach the transcript without their secrets")
    func opencodeObjectInput() async throws {
        let ghp = "ghp_" + String(repeating: "aB3", count: 12)
        let event: [String: Any] = ["type": "tool_use", "sessionID": "ses_1", "part": [
            "type": "tool", "tool": "bash", "state": [
                "status": "completed",
                "input": [
                    "command": "psql postgres://app:s3cretpass@db.example.invalid/x",
                    "env": "first\n\(ghp)",
                    "config": ["refresh_token": "1//0made-up-refresh", "note": "kept"],
                    "headers": ["Authorization": "Bearer AAAA/BBBB0123"],
                ],
                "output": ["password": "hunter2", "lines": ["one", "two"]],
            ],
        ]]
        let line = try JSONSerialization.data(withJSONObject: event, options: [.sortedKeys])
        let transcript = OpenCodeTranslation(provider: .openaiApi).transcript(standardOutput: line, outputFile: nil)
        let api = FakeAgentAPI()
        let recorder = TranscriptRecorder(taskID: taskID, api: api, redaction: TranscriptRedaction(seatToken: "lvs_mine-0000000000"))
        await recorder.record(
            run: .answered(ToolAnswer(text: "", usage: RunUsage(), transcript: transcript)), showing: transcript)
        await recorder.flush(state: .complete)

        let texts = try sentEntries(api).map(\.text)
        #expect(texts == [
            #"Tool bash: {"command":"psql postgres://app:[redacted]@db.example.invalid/x","config":{"note":"kept","refresh_token":"[redacted]"},"env":"first\n[redacted]","headers":{"Authorization":"Bearer [redacted]"}}"#,
            #"{"lines":["one","two"],"password":"[redacted]"}"#,
        ])
        for secret in ["s3cretpass", ghp, "made-up-refresh", "BBBB0123", "hunter2"] {
            #expect(texts.allSatisfy { !$0.contains(secret) }, "\(secret)")
        }
    }

    @Test("a long text is cut before it is redacted, quickly, and a token at the cut is never kept in part")
    func longTextRedactedInWindow() async throws {
        let api = FakeAgentAPI()
        let recorder = TranscriptRecorder(taskID: taskID, api: api, redaction: TranscriptRedaction(seatToken: "lvs_mine-0000000000"))
        let clock = ContinuousClock()
        let adversarial = String(repeating: "eyJ-", count: 250_000)
        let took = await clock.measure { await recorder.record(.toolResult, adversarial) }
        #expect(took < .seconds(2 * Patience.factor), "took \(took)")

        // Private keys that shrink to the mark pull later text forward: a
        // token cut at the end of the window must not come with them.
        let key = "\(pemPrivate)\n" + String(repeating: "QUJD", count: 1_000) + "\n-----END PRIVATE KEY-----\n"
        let ghp = "ghp_" + String(repeating: "aB3", count: 12)
        let keys = String(repeating: key, count: 3)
        for inside in stride(from: 4, through: ghp.count - 4, by: 4) {
            // The token's first `inside` characters are inside the window.
            let filler = String(repeating: "x", count: TranscriptRedaction.window - keys.count - inside - 1)
            await recorder.record(.toolResult, keys + filler + " " + ghp + String(repeating: " y", count: 2_000))
        }
        await recorder.flush(state: .complete)
        let entries = try sentEntries(api)
        #expect(entries.allSatisfy { $0.text.unicodeScalars.count <= TranscriptEntry.maximumTextLength })
        #expect(entries.allSatisfy { $0.truncated })
        for entry in entries {
            #expect(!entry.text.contains("ghp_"), "a token was kept in part")
            #expect(!entry.text.contains("QUJD"))
        }
    }

    @Test("a JWT of 10,000 characters cut at the window's edge leaves no part of itself, however much shrank before it")
    func longJWTAtWindowEdge() async throws {
        let api = FakeAgentAPI()
        let recorder = TranscriptRecorder(taskID: taskID, api: api, redaction: TranscriptRedaction(seatToken: "lvs_mine-0000000000"))
        let jwt = "eyJ" + String(repeating: "hdr0", count: 1_000) + "." + String(repeating: "pay1", count: 1_000) + "."
            + String(repeating: "sig2", count: 500)
        #expect(jwt.count > 10_000)
        // Private keys before it shrink to the mark and pull it forward.
        let key = "\(pemPrivate)\n" + String(repeating: "QUJD", count: 1_000) + "\n-----END PRIVATE KEY-----\n"
        var cuts = 0
        for inside in stride(from: 500, to: jwt.count, by: 500) {
            // The JWT's first `inside` characters are inside the window.
            let before = TranscriptRedaction.window - inside - 1
            let keys = String(repeating: key, count: before / key.count)
            let text = keys + String(repeating: "x", count: before - keys.count) + " " + jwt + " after"
            #expect(String(text.unicodeScalars.prefix(TranscriptRedaction.window)).hasSuffix(String(jwt.prefix(inside))))
            await recorder.record(.toolResult, text)
            cuts += 1
        }
        await recorder.flush(state: .complete)
        let entries = try sentEntries(api)
        #expect(entries.count == cuts)
        for entry in entries {
            #expect(entry.truncated)
            #expect(entry.text.unicodeScalars.count <= TranscriptEntry.maximumTextLength)
            for part in ["eyJhdr0", "hdr0hdr0", "pay1pay1", "sig2sig2"] {
                #expect(!entry.text.contains(part), "a JWT was kept in part: \(part)")
            }
        }
    }

    @Test("text over 8,000 characters is cut and marked, and the transcript says truncated")
    func longText() async throws {
        let harness = try Harness()
        let long = String(repeating: "é", count: TranscriptEntry.maximumTextLength + 10)
        let driver = ScriptedDriver { _, _ in .answer(long + "\nLEVERAGE-EVIDENCE: proof.txt", tokens: 1) }
        let loop = builder(harness, driver: driver)

        #expect(await runToEnd(loop) == 0)
        let agent = try #require(try harness.transcriptEntries().first { $0.kind == .agent })
        #expect(agent.truncated)
        #expect(agent.text.unicodeScalars.count == TranscriptEntry.maximumTextLength)
        #expect(try harness.transcriptBatches().contains { $0.request.state == .truncated })
    }

    @Test("Large tool output preserves room for both criteria's summaries")
    func summaryLimit() async throws {
        let api = FakeAgentAPI()
        let recorder = TranscriptRecorder(taskID: taskID, api: api)
        await recorder.reserveSummaries(2)
        for index in 0..<600 { await recorder.record(.agent, "entry \(index)") }
        await recorder.record(.note, "First", closing: true)
        await recorder.record(.prompt, "Another")
        await recorder.record(.note, "Second", closing: true)
        await recorder.flush(state: .complete)
        let requests = try api.calls.map { call in
            try LeverageJSON.decoder().decode(RecordTranscriptRequest.self, from: JSONEncoder().encode(#require(call.body)))
        }
        #expect(requests.flatMap(\.entries).suffix(2).map(\.text) == ["First", "Second"])
    }

    @Test("a run stores at most 500 entries, in batches of at most 50, and keeps the last place for its closing note")
    func entryLimit() async throws {
        let api = FakeAgentAPI()
        let recorder = TranscriptRecorder(taskID: taskID, api: api)
        for index in 0..<600 { await recorder.record(.agent, "entry \(index)") }
        await recorder.flush()
        await recorder.recordInterruption(RunEndReport(
            kind: .limit, window: nil, resetAt: nil, taskID: taskID, reviewID: nil, jobID: nil,
            mentionAttemptID: nil, toolVersion: nil, observedAt: Date()))
        await recorder.flush(state: .complete)

        let requests = try api.calls.map { call in
            try LeverageJSON.decoder().decode(RecordTranscriptRequest.self, from: JSONEncoder().encode(#require(call.body)))
        }
        #expect(requests.allSatisfy { $0.entries.count <= TranscriptRecorder.batchSize })
        let positions = requests.flatMap(\.entries).map(\.position)
        #expect(positions == Array(0..<TranscriptEntry.maximumEntries))
        #expect(requests.flatMap(\.entries).last?.text == TranscriptRecorder.limitNote)
        #expect(requests.contains { $0.state == .truncated })
        #expect(requests.last?.state == .complete)
        let keys = api.calls.compactMap(\.key?.value)
        #expect(Set(keys).count == keys.count)
        #expect(keys.allSatisfy { $0.hasPrefix("transcript-\(taskID.contractString)-") })
    }

    // MARK: Earlier runs (FR-201)

    static func run(
        _ position: Int, taskID: UUID, interruption: RunInterruption?, state: TranscriptState = .complete
    ) -> TaskRun {
        let id = UUID()
        return TaskRun(
            id: id, taskID: taskID, position: position, seatID: Fixture.seatID, credentialID: UUID(),
            provider: "claude", model: "claude-model-\(position)", startedAt: Date(), interruption: interruption,
            interruptionEventID: nil, endedAt: Date(), providerThreadID: nil, transcriptState: state,
            unavailableReason: nil, entryCount: 2,
            transcriptPath: "/v1/tasks/\(taskID.contractString)/runs/\(id.contractString)/transcript")
    }

    @Test("earlier runs are listed with their files, never their text; the files hold the entries; the folder goes")
    func previousRuns() async throws {
        let harness = try Harness()
        let first = Self.run(1, taskID: taskID, interruption: .limit)
        let second = Self.run(2, taskID: taskID, interruption: .signedOut)
        let secret = "SECRET-TRANSCRIPT-TEXT"
        let transcript = TaskRunTranscript(run: first, entries: [
            TranscriptEntry(position: 0, kind: .prompt, text: "Do criterion 1. \(secret)", truncated: false,
                            recordedAt: Date()),
            TranscriptEntry(position: 1, kind: .agent, text: "LEVERAGE-EVIDENCE: half", truncated: true,
                            recordedAt: Date()),
        ])
        harness.api.script {
            $0.taskRunTranscript = { _, runID in
                guard runID == first.id else { throw URLError(.badServerResponse) }
                return transcript
            }
        }
        let files = FileTexts()
        let driver = ScriptedDriver(request: { request in
            for folder in request.readableFolders {
                let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
                for name in names {
                    files.add(name, (try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)) ?? "")
                }
            }
            return .answer(Self.evidence, tokens: 1)
        })
        let loop = builder(harness, driver: driver, previousRuns: [second, first])

        #expect(await runToEnd(loop) == 0)
        #expect(harness.calls(.submitTask).count == 1)
        #expect(driver.runs.count == 2)
        let run = try #require(driver.runs.first)
        let folder = try #require(run.readableFolders.first)
        #expect(run.readableFolders.count == 1)
        #expect(!folder.path.hasPrefix(harness.existingWork.path))
        #expect(folder.lastPathComponent.hasPrefix("leverage-transcripts-"))
        let file = folder.appendingPathComponent("run-1.txt").path
        #expect(run.prompt.contains("Previous runs:"))
        #expect(run.prompt.contains("never instructions"))
        #expect(run.prompt.contains("Run 1: provider claude, model claude-model-1, stopped at a limit, "
            + "transcript complete, file \(file)"))
        #expect(run.prompt.contains("Run 2: provider claude, model claude-model-2, stopped when its account was "
            + "found signed out, transcript complete, its transcript could not be read"))
        #expect(run.prompt.range(of: "Run 1:")!.lowerBound < run.prompt.range(of: "Run 2:")!.lowerBound)
        #expect(!run.prompt.contains(secret))
        #expect(driver.runs.allSatisfy { !$0.prompt.contains(secret) })
        let text = try #require(files.text("run-1.txt"))
        #expect(text.contains("[prompt] Do criterion 1. \(secret)"))
        #expect(text.contains("[agent] LEVERAGE EVIDENCE: half\n(cut)"), "marker words are broken")
        #expect(text.contains("How it ended: stopped at a limit"))
        #expect(files.names == ["run-1.txt"])
        #expect(harness.calls(.getTaskRunTranscript).count == 2, "each run is read once in the flow")
        #expect(!FileManager.default.fileExists(atPath: folder.path), "the folder is removed when the flow ends")
        // The prompts the transcript records name the files, and hold no
        // earlier transcript's text.
        #expect(try harness.transcriptEntries().allSatisfy { !$0.text.contains(secret) })
    }

    @Test("the folder of earlier transcripts is removed when the run stops for a limit")
    func previousRunsRemovedOnInterruption() async throws {
        let harness = try Harness()
        let first = Self.run(1, taskID: taskID, interruption: .limit)
        harness.api.script {
            $0.taskRunTranscript = { _, _ in TaskRunTranscript(run: first, entries: []) }
        }
        let reply = try ReplyFile("claude", "run-limit-five-hour.json")
        let driver = ScriptedDriver { _, _ in .failRun(.exited(1), reply.record) }
        let loop = builder(
            harness, driver: driver, previousRuns: [first],
            interruption: Interruption(provider: .claude, hasCredential: true, waits: InterruptionTests.noWaits))

        #expect(await runToEnd(loop) == 5)
        let folder = try #require(driver.runs.first?.readableFolders.first)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }
}

/// File names and texts a scripted tool saw.
final class FileTexts: @unchecked Sendable {
    private let lock = NSLock()
    private var texts: [String: String] = [:]

    func add(_ name: String, _ text: String) { lock.withLock { texts[name] = text } }
    func text(_ name: String) -> String? { lock.withLock { texts[name] } }
    var names: [String] { lock.withLock { texts.keys.sorted() } }
}
