import Foundation
import LeverageKit
import LeverageTestSupport
import Testing
@testable import LeverageHelper

@Suite("Grok agent stdio", .timeLimit(.minutes(Patience.minutes(1))))
struct GrokAgentStdioTests {
    @Test("usage sends initialize and _x.ai/billing while ignoring notifications")
    func usageCallsAndNotifications() async throws {
        let rig = try HelperRig()
        let account = try makeAccount(rig, reply: "grok/usage-credit-and-spend.json")
        let fixture = rig.tools.replies.appendingPathComponent("grok/usage-credit-and-spend.json")
        var reply = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: fixture)) as? [String: Any])
        reply["server_messages"] = [["jsonrpc": "2.0", "method": "session/update", "params": ["phase": "ready"]]]
        try JSONSerialization.data(withJSONObject: reply).write(to: fixture)

        let reading = try await GrokUsageReader().read(account)

        #expect(reading.state == .ok)
        #expect(reading.figures.map(\.label) == ["Monthly limit", "On-demand spend", "Credits remaining"])
        let call = try #require(try rig.tools.calls().last)
        #expect(call.argv == ["agent", "stdio"])
        #expect(call.env["GROK_DISABLE_AUTOUPDATER"] == "1")
        #expect(call.env["BROWSER"] == "false")
        let sent = try messages(rig)
        #expect(sent.compactMap { $0["method"]?.stringValue } == ["initialize", "_x.ai/billing"])
        #expect(sent.first?["params"]?["protocolVersion"]?.intValue == 1)
        #expect(sent.first?["params"]?["clientInfo"]?["name"] == .string("leverage"))
    }

    @Test("signed-out initialize stops before _x.ai/billing")
    func signedOutStopsAtInitialize() async throws {
        let rig = try HelperRig()
        let account = try makeAccount(rig, reply: "grok/usage-signed-out.json")
        let reading = try await GrokUsageReader().read(account)

        #expect(reading == UsageReading(state: .signedOut))
        #expect(try messages(rig).compactMap { $0["method"]?.stringValue } == ["initialize"])
    }

    @Test("completed replies survive EOF, shutdown error, or lingering process, and cancel reaps descendants",
          arguments: ["clean", "error", "wait", "truncated", "cancel"])
    func closesAndReaps(afterEOF: String) async throws {
        let rig = try HelperRig()
        let account = try makeAccount(rig)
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
            replies = {
                "initialize": {"defaultAuthMethodId": "oauth", "authMethods": []},
                "_x.ai/billing": {
                    "config": {
                        "currentPeriod": {"type": "USAGE_PERIOD_TYPE_WEEKLY", "end": "2026-12-14T10:30:34.740197+00:00"}
                    },
                    "subscription_tier": "Free"
                }
            }
            if "\(afterEOF)" == "truncated":
                sys.stderr.buffer.write(b"x" * ((4 << 20) + 1))
                sys.stderr.buffer.flush()
            for line in sys.stdin:
                call = json.loads(line)
                if "\(afterEOF)" == "cancel" and call["method"] == "_x.ai/billing":
                    pathlib.Path("last-read").touch()
                    while os.getppid() != 1:
                        time.sleep(0.05)
                print(json.dumps({"jsonrpc": "2.0", "id": call["id"], "result": replies[call["method"]]}), flush=True)
            pathlib.Path("stdin-closed").touch()
            if "\(afterEOF)" == "wait":
                deadline = time.monotonic() + 3
                while os.getppid() != 1 and time.monotonic() < deadline:
                    time.sleep(0.05)
                pathlib.Path("server-wait-ended").touch()
            sys.exit(7 if "\(afterEOF)" == "error" else 0)
            """
        let tool = rig.tools.tool("grok")
        try Data(standIn.utf8).write(to: tool, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)

        let work = account.workingDirectory
        let task = Task { try await GrokUsageReader().read(account) }
        defer { task.cancel() }
        if afterEOF == "cancel" {
            try #require(await eventually(within: 30) {
                FileManager.default.fileExists(atPath: work.appendingPathComponent("last-read").path)
            })
            task.cancel()
        }
        let reading = try await task.value
        #expect(reading.state == (["truncated", "cancel"].contains(afterEOF) ? .unavailable : .ok))
        if afterEOF != "cancel" {
            #expect(FileManager.default.fileExists(atPath: work.appendingPathComponent("stdin-closed").path))
        }
        #expect(!FileManager.default.fileExists(atPath: work.appendingPathComponent("server-wait-ended").path))
        let pids = try String(contentsOf: work.appendingPathComponent("pids"), encoding: .utf8)
            .split(separator: " ").compactMap { Int32($0) }
        try #require(pids.count == 2)
        #expect(!isAlive(pids[0]))
        #expect(await eventually { !isAlive(pids[1]) })
    }

    @Test("accountFacts cancels cleanly during _x.ai/auth/info without sending _x.ai/billing")
    func accountFactsCancelsCleanly() async throws {
        let rig = try HelperRig()
        let account = try makeAccount(rig)
        let standIn = """
            #!/usr/bin/env python3
            import json, pathlib, sys, time

            for line in sys.stdin:
                call = json.loads(line)
                method = call["method"]
                pathlib.Path("seen.jsonl").open("a").write(method + "\\n")
                if method == "initialize":
                    print(json.dumps({"jsonrpc": "2.0", "id": call["id"], "result": {"defaultAuthMethodId": "oauth"}}), flush=True)
                elif method == "_x.ai/auth/info":
                    pathlib.Path("waiting-auth").touch()
                    time.sleep(30)
            """
        let tool = rig.tools.tool("grok")
        try Data(standIn.utf8).write(to: tool, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)

        let work = account.workingDirectory
        let task = Task { await GrokAgentStdio.accountFacts(account) }
        defer { task.cancel() }
        try #require(await eventually(within: 30) {
            FileManager.default.fileExists(atPath: work.appendingPathComponent("waiting-auth").path)
        })
        task.cancel()
        let result = await task.value
        #expect(result == nil)
        let seen = try String(contentsOf: work.appendingPathComponent("seen.jsonl"), encoding: .utf8)
            .split(separator: "\n")
            .map(String.init)
        #expect(seen == ["initialize", "_x.ai/auth/info"])
    }

    private func messages(_ rig: HelperRig) throws -> [JSONValue] {
        let file = rig.tools.state.appendingPathComponent("grok-agent-stdio.jsonl")
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map {
            try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8))
        }
    }

    private func makeAccount(_ rig: HelperRig, reply: String? = nil) throws -> ReaderAccount {
        try rig.tools.signIn("grok")
        if let reply {
            try rig.tools.write(scenario: .init(usage: [
                .init(tool: "grok", reply: reply),
            ]))
        }
        let entry = try #require(ProviderCatalog.entry(for: "grok"))
        let tool = LocatedTool(path: rig.tools.tool("grok").path, version: "grok 1.0.106")
        let locator = ToolLocator(settings: rig.settings, timings: fastTimings)
        return ReaderAccount(
            entry: entry, tool: tool, accountFolder: nil,
            environment: locator.toolEnvironment(entry, toolPath: tool.path, accountFolder: nil),
            workingDirectory: try rig.folder.folder("reads"),
            deadline: ContinuousClock.now + fastTimings.commandLimit)
    }
}
