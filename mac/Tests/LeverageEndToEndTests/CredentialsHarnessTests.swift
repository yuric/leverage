import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

struct CredentialsHarnessTests {
    @Test("The helper launch writes the token line first and keeps standard input open for credential messages")
    func helperInput() async throws {
        let token = ["made", "up", "helper", "value"].joined(separator: "-")
        let child = try await RunningHelper.launch(.init(
            executable: "/bin/cat", arguments: [], environment: [:],
            timeLimit: Patience.scaled(.seconds(30))), token: token)
        try await withCleanup {
            let id = UUID()
            let line = try LocalHelperMessage.forget(credentialID: id).encodeLine()
            try await child.writeLine(line)
            child.closeInput()
            let result = await child.wait()
            #expect(result.succeeded)
            // Decoded, since JSON key order may differ between encodings.
            let lines = result.standardOutput.split(separator: 0x0A, omittingEmptySubsequences: false)
            #expect(lines.count == 3 && lines.last?.isEmpty == true)
            let first = lines.first.flatMap { try? LocalHelperMessage.decodeLine(Data($0)) }
            let second = lines.dropFirst().first.flatMap { try? LocalHelperMessage.decodeLine(Data($0)) }
            guard case .helperToken(let received)? = first, case .forget(let forgotten)? = second else {
                Issue.record("the helper token line did not come first, then the credential message")
                return
            }
            #expect(received == token)
            #expect(forgotten == id)
        } cleanup: {
            child.stop()
            _ = await child.wait()
        }
    }

    @Test("The stand-in provider API endpoint uses the port it published")
    func assignedPort() throws {
        let folder = try TemporaryFolder(prefix: "provider-api-port")
        let portFile = folder.url.appendingPathComponent("port")
        #expect(try RunningProviderAPI.endpoint(from: portFile) == nil)
        try Data("49155\n".utf8).write(to: portFile)
        #expect(try RunningProviderAPI.endpoint(from: portFile)?.absoluteString == "http://127.0.0.1:49155")
        try Data("0\n".utf8).write(to: portFile)
        #expect(throws: EndToEndFailure.self) { try RunningProviderAPI.endpoint(from: portFile) }
    }
}
