import Foundation
import LeverageKit
import LeverageTestSupport
import Testing
@testable import LeverageHelper

@Suite("Claude usage parser and reader", .timeLimit(.minutes(Patience.minutes(1))))
struct ClaudeUsageParserTests {
    @Test("parses stream-json control_response while ignoring hook noise and deduplicating classic fallbacks")
    func parsesStreamJSONAndPrefersLimits() {
        let stream = """
        {"type":"system","subtype":"hook_started","hook_name":"SessionStart"}
        {"type":"system","subtype":"hook_response","exit_code":0}
        {"type":"control_response","response":{"request_id":"other","subtype":"success","response":{"rate_limits_available":false}}}
        {"type":"control_response","response":{"request_id":"u1","subtype":"success","response":{"subscription_type":"max","rate_limits_available":true,"rate_limits":{"five_hour":{"utilization":22,"utilization_precise":22.4,"resets_at":"2026-12-10T01:00:00+00:00"},"seven_day":{"utilization":99,"utilization_precise":99.6,"resets_at":"2026-12-14T05:59:59.779977+00:00"},"seven_day_sonnet":{"utilization":50,"resets_at":"2026-12-14T05:59:59.780136+00:00"},"seven_day_opus":{"utilization":10,"resets_at":"2026-12-14T05:59:59+00:00"},"cedar_ember":null,"extra_usage":{"is_enabled":false,"monthly_limit":null,"used_credits":null,"utilization":null},"limits":[{"kind":"session","group":"session","percent":22,"percent_precise":22.4,"resets_at":"2026-12-10T01:00:00+00:00","scope":null},{"kind":"weekly_all","group":"weekly","percent":99,"percent_precise":99.6,"resets_at":"2026-12-14T05:59:59.779977+00:00","scope":null},{"kind":"weekly_scoped","group":"weekly","percent":100,"percent_precise":100,"resets_at":"2026-12-14T05:59:59.780136+00:00","scope":{"model":{"id":null,"display_name":"Sonnet"},"surface":null}}],"model_scoped":[{"display_name":"Sonnet","utilization":100,"resets_at":"2026-12-14T05:59:59.780136+00:00"}]}}}}
        """
        let reading = ClaudeUsageParser.parse(Data(stream.utf8))
        #expect(reading.state == .ok)
        #expect(reading.resets == nil)
        #expect(reading.figures.map(\.label) == ["5-hour session", "Week, all models", "Sonnet"])
        #expect(reading.figures.map(\.window) == [.fiveHour, .weekly, .perModel])
        #expect(reading.figures.map(\.percentUsed) == [22.4, 99.6, 100])
        #expect(reading.figures[1].resetAt == UsageParsing.parseISO8601("2026-12-14T05:59:59.779977+00:00"))
    }

    @Test("parses direct response.response dictionary, classic fallback, extra usage, clamping, and cedar_ember")
    func parsesDirectPayloadAndResets() {
        let payload = """
        {
          "subscription_type": "max",
          "rate_limits_available": true,
          "rate_limits": {
            "five_hour": { "utilization": 112.4, "resets_at": "2026-12-10T01:00:00+00:00" },
            "seven_day": { "utilization": 54.36, "resets_at": "2026-12-14T05:59:59+00:00" },
            "seven_day_sonnet": null,
            "seven_day_opus": { "utilization": 15.2, "resets_at": "2026-12-14T05:59:59+00:00" },
            "cedar_ember": { "resets_left_total": 3 },
            "extra_usage": { "is_enabled": true, "utilization": 142.0 }
          }
        }
        """
        let reading = ClaudeUsageParser.parse(Data(payload.utf8))
        #expect(reading.state == .ok)
        #expect(reading.resets == [Reset(count: 3, kind: .full, expiresAt: nil)])
        #expect(reading.figures.map(\.label) == ["Week, all models", "5-hour session", "Opus", "Extra usage"])
        #expect(reading.figures.map(\.window) == [.weekly, .fiveHour, .perModel, .spend])
        #expect(reading.figures.map(\.percentUsed) == [54.4, 100.0, 15.2, 100.0])
    }

    @Test("supports surface display_name, fallback label, redaction, and 32-figure cap")
    func surfaceFallbackAndCap() {
        var limits: [[String: Any]] = [
            [
                "kind": "weekly_scoped",
                "percent": 12.0,
                "scope": ["surface": ["display_name": "Web owner@example.invalid"], "model": NSNull()],
            ],
            [
                "kind": "weekly_scoped",
                "percent": 15.0,
                "scope": NSNull(),
            ],
        ]
        for idx in 0..<35 {
            limits.append([
                "kind": "weekly_scoped",
                "percent": Double(idx),
                "scope": ["model": ["display_name": "Model \(idx)"]],
            ])
        }
        let body: [String: Any] = [
            "rate_limits_available": true,
            "rate_limits": [
                "cedar_ember": [],
                "limits": limits,
            ],
        ]
        let data = try! JSONSerialization.data(withJSONObject: body)
        let reading = ClaudeUsageParser.parse(data)
        #expect(reading.state == .ok)
        #expect(reading.resets == [])
        #expect(reading.figures.count == 32)
        #expect(reading.figures[0].label == "Web [email removed]")
        #expect(reading.figures[1].label == "Week, per model")
    }

    @Test("returns unavailable when rate_limits_available is not true and signedOut on auth error")
    func unavailableAndSignedOut() {
        let unavailable = #"{"type":"control_response","response":{"request_id":"u1","subtype":"success","response":{"rate_limits_available":false}}}"#
        #expect(ClaudeUsageParser.parse(Data(unavailable.utf8)) == UsageReading(state: .unavailable))

        let authError = #"{"type":"control_response","response":{"request_id":"u1","subtype":"error","error":"Authentication required: please run /login"}}"#
        #expect(ClaudeUsageParser.parse(Data(authError.utf8)) == UsageReading(state: .signedOut))

        let otherError = #"{"type":"control_response","response":{"request_id":"u1","subtype":"error","error":"Timeout"}}"#
        #expect(ClaudeUsageParser.parse(Data(otherError.utf8)) == UsageReading(state: .unavailable))
    }

    @Test("session sends control_request, falls back to ClaudeResetCache when cedar_ember is null, and reaps child",
          arguments: ["clean", "wait", "error", "cancel"])
    func sessionLifecycleAndReap(mode: String) async throws {
        let rig = try HelperRig()
        let folder = try rig.folders.createFresh(for: UUID())
        let work = try rig.folder.folder("reads")
        let entry = try #require(ProviderCatalog.entry(for: "claude"))
        let toolURL = rig.tools.tool("claude")
        let now = Date(timeIntervalSince1970: 1_798_761_600)
        try Data(#"{"cachedUsageUtilization":{"fetchedAtMs":1798761600000,"utilization":{"cedar_ember":[]}}}"#.utf8)
            .write(to: folder.appendingPathComponent(".claude.json"))

        let standIn = """
            #!/usr/bin/env python3
            import json, os, pathlib, subprocess, sys, time

            child_code = '''
            import os, sys, time
            parent = int(sys.argv[1])
            while True:
                try:
                    os.kill(parent, 0)
                except ProcessLookupError:
                    break
                time.sleep(0.05)
            '''
            child = subprocess.Popen([
                sys.executable, "-I", "-c", child_code,
                "\(ProcessInfo.processInfo.processIdentifier)"
            ], stdin=subprocess.DEVNULL)
            pathlib.Path("pids").write_text(f"{os.getpid()} {child.pid}")
            for line in sys.stdin:
                req = json.loads(line)
                if "\(mode)" == "cancel":
                    pathlib.Path("received").touch()
                    while os.getppid() != 1:
                        time.sleep(0.05)
                print(json.dumps({"type": "system", "subtype": "hook_started"}), flush=True)
                print(json.dumps({
                    "type": "control_response",
                    "response": {
                        "request_id": req["request_id"],
                        "subtype": "success",
                        "response": {
                            "rate_limits_available": True,
                            "rate_limits": {
                                "cedar_ember": None,
                                "limits": [
                                    {"kind": "session", "percent": 15, "resets_at": "2026-12-10T01:00:00+00:00", "scope": None}
                                ]
                            }
                        }
                    }
                }), flush=True)
                break
            for _ in sys.stdin:
                pass
            pathlib.Path("stdin-closed").touch()
            if "\(mode)" == "wait":
                deadline = time.monotonic() + 3
                while os.getppid() != 1 and time.monotonic() < deadline:
                    time.sleep(0.05)
                pathlib.Path("wait-ended").touch()
            sys.exit(7 if "\(mode)" == "error" else 0)
            """
        try Data(standIn.utf8).write(to: toolURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: toolURL.path)

        let located = LocatedTool(path: toolURL.path, version: "2.1.340")
        let locator = ToolLocator(settings: rig.settings, timings: fastTimings)
        let account = ReaderAccount(
            entry: entry, tool: located, accountFolder: folder,
            environment: locator.toolEnvironment(entry, toolPath: located.path, accountFolder: folder),
            workingDirectory: work, deadline: ContinuousClock.now + fastTimings.commandLimit)
        var reader = ClaudeUsageReader()
        reader.now = { now }

        let task = Task { try await reader.read(account) }
        defer { task.cancel() }
        if mode == "cancel" {
            try #require(await eventually(within: 30) {
                FileManager.default.fileExists(atPath: work.appendingPathComponent("received").path)
            })
            task.cancel()
        }
        let reading = try await task.value
        if mode == "cancel" {
            #expect(reading == UsageReading(state: .unavailable))
        } else {
            #expect(reading.state == .ok)
            #expect(reading.resets == [])
            #expect(reading.figures.map(\.label) == ["5-hour session"])
            #expect(FileManager.default.fileExists(atPath: work.appendingPathComponent("stdin-closed").path))
        }
        #expect(!FileManager.default.fileExists(atPath: work.appendingPathComponent("wait-ended").path))
        let pids = try String(contentsOf: work.appendingPathComponent("pids"), encoding: .utf8)
            .split(separator: " ").compactMap { Int32($0) }
        try #require(pids.count == 2)
        #expect(!isAlive(pids[0]))
        #expect(await eventually { !isAlive(pids[1]) })
    }

    @Test("early exit with signed-out error before stdin write still reports signedOut")
    func earlyExitSignedOut() async throws {
        let rig = try HelperRig()
        let folder = try rig.folders.createFresh(for: UUID())
        let work = try rig.folder.folder("reads")
        let entry = try #require(ProviderCatalog.entry(for: "claude"))
        let toolURL = rig.tools.tool("claude")
        let script = """
            #!/bin/sh
            printf 'Not logged in\\n' >&2
            exit 1
            """
        try Data(script.utf8).write(to: toolURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: toolURL.path)

        let located = LocatedTool(path: toolURL.path, version: "2.1.340")
        let locator = ToolLocator(settings: rig.settings, timings: fastTimings)
        let account = ReaderAccount(
            entry: entry, tool: located, accountFolder: folder,
            environment: locator.toolEnvironment(entry, toolPath: located.path, accountFolder: folder),
            workingDirectory: work, deadline: ContinuousClock.now + fastTimings.commandLimit)
        let reading = try await ClaudeUsageReader().read(account)
        #expect(reading == UsageReading(state: .signedOut))
    }
}
