import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageHelper

/// The hosted session reaches only a helper the app launched, on its
/// standard input; a public build has its addresses compiled in (FR-188).
@Suite("Hosted session in the helper (FR-188)", .timeLimit(.minutes(Patience.minutes(1))))
struct HostedSessionTests {
    static let session = "lvh_madeUpHostedSessionForPipeTests00"

    /// A rig whose environment names a control host and the Keychain
    /// account an earlier version handed the helper.
    private func rig() throws -> HelperRig {
        let rig = try HelperRig(prefix: "hosted-session")
        rig.settings.environment[EnvironmentKeys.hostingURL] = "https://control.example"
        rig.settings.environment["LEVERAGE_HOSTED_SESSION_ACCOUNT"] = "owner"
        return rig
    }

    @Test("a helper started without the pipe has no session, whatever its environment says")
    func noPipeNoSession() async throws {
        let rig = try rig()
        let runtime = HelperRuntime(api: rig.api, settings: rig.settings, timings: fastTimings, log: quietLog)
        #expect(runtime.hostedSession.current() == nil)
        let hosting = try #require(runtime.hostedApps.hosting)
        await #expect(throws: HostingError.notSignedIn) {
            _ = try await hosting.readApp(workspaceID: UUID(), taskID: UUID())
        }
        // An input that closes with no line gives none either.
        let pipe = Pipe()
        try pipe.fileHandleForWriting.close()
        await LocalChannel(cleanup: runtime.cleanup, hostedSession: runtime.hostedSession, log: quietLog)
            .run(input: pipe.fileHandleForReading)
        #expect(runtime.hostedSession.current() == nil)
    }

    @Test("the session line on the local channel gives the helper its session, and no log names it")
    func pipeGivesSession() async throws {
        let rig = try rig()
        let log = CapturedLog()
        let runtime = HelperRuntime(api: rig.api, settings: rig.settings, timings: fastTimings, log: log.log)
        let pipe = Pipe()
        var bytes = try LocalHelperMessage.hostedSession(token: Self.session).encodeLine()
        bytes.append(0x0A)
        try pipe.fileHandleForWriting.write(contentsOf: bytes)
        try pipe.fileHandleForWriting.close()
        await LocalChannel(cleanup: runtime.cleanup, hostedSession: runtime.hostedSession, log: log.log)
            .run(input: pipe.fileHandleForReading)
        #expect(runtime.hostedSession.current() == Self.session)
        #expect(!log.text.contains(Self.session))
        #expect(log.text.contains("received the hosted session"))
    }

    @Test("a session line is one JSON object with no credential, and an empty session is refused")
    func sessionLine() throws {
        let line = try LocalHelperMessage.hostedSession(token: Self.session).encodeLine()
        let object = try #require(try JSONSerialization.jsonObject(with: line) as? [String: Any])
        #expect(object["kind"] as? String == "hosted_session" && object["credential_id"] == nil)
        guard case .hostedSession(let token) = try LocalHelperMessage.decodeLine(line) else {
            Issue.record("not a session line")
            return
        }
        #expect(token == Self.session)
        #expect(throws: LocalHelperMessage.CodingError.invalidLine) {
            try LocalHelperMessage.hostedSession(token: "").encodeLine()
        }
        #expect(throws: LocalHelperMessage.CodingError.invalidLine) {
            try LocalHelperMessage.decodeLine(Data(#"{"version":1,"kind":"hosted_session"}"#.utf8))
        }
        #expect(!LocalHelperMessage.hostedSession(token: Self.session).fieldsWithoutToken
            .contains { $0.1.contains(Self.session) })
    }

    @Test("a public build ignores the hosting, API, session account and docker overrides in its environment")
    func publicBuildIgnoresOverrides() throws {
        var environment = [
            "HOME": "/Users/made-up", EnvironmentKeys.helperToken: MadeUp.helperToken,
            EnvironmentKeys.hostingURL: "https://attacker.example",
            EnvironmentKeys.dockerPath: "/tmp/made-up/docker",
            "LEVERAGE_HOSTED_SESSION_ACCOUNT": "owner",
            EnvironmentKeys.apiURL: "https://attacker.example",
        ]
        let program = "/Applications/Leverage.app/Contents/MacOS/LeverageHelper"
        #expect(throws: HelperConfiguration.Failure.apiAddressRefused) {
            try HelperConfiguration(helperToken: MadeUp.helperToken, environment: environment, executablePath: program, publicRelease: true)
        }
        for refused in ["http://127.0.0.1:3000", "http://localhost:47130", "https://127.0.0.1:47130",
                        "http://127.0.0.1:47130/elsewhere", "http://user@127.0.0.1:47130"] {
            #expect(HostedEndpoints.localAPI(environment: [EnvironmentKeys.apiURL: refused], publicRelease: true) == nil,
                    "\(refused)")
        }
        environment[EnvironmentKeys.apiURL] = "http://127.0.0.1:47131"
        let configuration = try HelperConfiguration(helperToken: MadeUp.helperToken, environment: environment, executablePath: program, publicRelease: true)
        #expect(configuration.settings.apiBaseURL == URL(string: "http://127.0.0.1:47131"))
        #expect(configuration.settings.environment[EnvironmentKeys.hostingURL] == nil)
        #expect(configuration.settings.environment[EnvironmentKeys.dockerPath] == nil)
        #expect(HostedEndpoints.hostingURL(environment: environment, publicRelease: true)
            == HostedEndpoints.publicHostingOrigin)
        #expect(DockerTool.locate(settings: configuration.settings)?.path != "/tmp/made-up/docker")

        // A build that is not public keeps the overrides, so tests can name stand-ins.
        let unbundled = try HelperConfiguration(helperToken: MadeUp.helperToken, environment: environment, executablePath: "/x/LeverageHelper",
                                                publicRelease: false)
        #expect(unbundled.settings.environment[EnvironmentKeys.hostingURL] == "https://attacker.example")
        #expect(HostedEndpoints.hostingURL(environment: environment, publicRelease: false)
            == URL(string: "https://attacker.example"))
        #expect(HostedEndpoints.hostingURL(environment: [EnvironmentKeys.hostingURL: "http://plain.example"],
                                           publicRelease: false) == nil)
    }

    @Test("the compiled-in control host is HTTPS")
    func publicOrigin() {
        #expect(HostedEndpoints.publicHostingOrigin.scheme == "https")
        #expect(HostedEndpoints.publicHostingOrigin.path.isEmpty)
        // The deployed service's ControlUrl, not the placeholder that never resolved.
        #expect(HostedEndpoints.publicHostingOrigin.host()?.hasSuffix(".invalid") == false)
        #expect(HostedEndpoints.publicHostingOrigin.host()?.hasSuffix(".lambda-url.us-east-1.on.aws") == true)
    }
}
