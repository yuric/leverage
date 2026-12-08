import Foundation
import LeverageTestSupport
import Testing

@testable import LeverageKit

@Suite("Device token in hosted requests", .serialized)
struct HostedDeviceTokenClientTests {
    private static let user = #"{"id":"9aae1447-661d-4d90-8b65-35db141124ab","email_address":"owner@example.invalid","email_verified":true}"#
    private static let credentials = SignInRequest(emailAddress: "owner@example.invalid", password: "made-up")

    private func client(host: String, _ answers: [StubURLProtocol.Answer]) -> HostedSessionClient {
        .init(session: StubURLProtocol.session(host: host, answers: answers),
              accountEndpoint: URL(string: "https://\(host)/session")!)
    }

    private func sentObject(host: String, at index: Int = 0) throws -> [String: [String: String]] {
        let sent = StubURLProtocol.requests(host: host)
        return try JSONDecoder().decode([String: [String: String]].self, from: #require(sent[index].body))
    }

    @Test("sign-in with no stored device token leaves device_token out of the body")
    func omitsWhenNone() async throws {
        let host = "device-token-\(UUID()).test"
        _ = try await client(host: host, [.init(status: 201, json: #"{"token":"t","user":\#(Self.user)}"#)])
            .signIn(Self.credentials)
        #expect(try sentObject(host: host) == ["session": ["email_address": "owner@example.invalid", "password": "made-up"]])
    }

    @Test("sign-in sends the stored device token")
    func sendsStored() async throws {
        let host = "device-token-\(UUID()).test"
        _ = try await client(host: host, [.init(status: 201, json: #"{"token":"t","user":\#(Self.user)}"#)])
            .signIn(Self.credentials, deviceToken: "made-up-device")
        #expect(try sentObject(host: host)["session"]?["device_token"] == "made-up-device")
    }

    @Test("a sign-in reply carries its device token, and one that is empty, too long or not text reads as none")
    func readsReply() async throws {
        let host = "device-token-\(UUID()).test"
        let long = String(repeating: "a", count: 1025)
        let replies = [
            #"{"token":"t","user":\#(Self.user),"device_token":"fresh"}"#,
            #"{"token":"t","user":\#(Self.user)}"#,
            #"{"token":"t","user":\#(Self.user),"device_token":""}"#,
            #"{"token":"t","user":\#(Self.user),"device_token":"\#(long)"}"#,
            #"{"token":"t","user":\#(Self.user),"device_token":7}"#,
        ].map { StubURLProtocol.Answer(status: 201, json: $0) }
        let client = client(host: host, replies)
        var seen: [String?] = []
        for _ in replies { seen.append(try await client.signIn(Self.credentials).deviceToken) }
        #expect(seen == ["fresh", nil, nil, nil, nil])
    }

    @Test("account deletion sends the device token, or leaves it out when there is none")
    func deletionBody() async throws {
        let host = "device-token-\(UUID()).test"
        let client = client(host: host, [.init(status: 204, json: ""), .init(status: 204, json: "")])
        try await client.deleteAccount("bearer", password: "made-up", deviceToken: "made-up-device")
        try await client.deleteAccount("bearer", password: "made-up")
        #expect(try sentObject(host: host, at: 0)["account_deletion"] == [
            "password": "made-up", "confirmation": "delete", "device_token": "made-up-device"])
        #expect(try sentObject(host: host, at: 1)["account_deletion"] == [
            "password": "made-up", "confirmation": "delete"])
    }

    @Test("a hosted login prints without its tokens")
    func description() throws {
        let login = try JSONDecoder().decode(HostedLogin.self, from: Data(
            #"{"token":"secret-session","user":\#(Self.user),"device_token":"secret-device"}"#.utf8))
        #expect(login.deviceToken == "secret-device")
        for text in ["\(login)", String(describing: login), String(reflecting: login), "\(Mirror(reflecting: login).children.map { "\($0)" })"] {
            #expect(!text.contains("secret-device"))
            #expect(!text.contains("secret-session"))
        }
    }
}
