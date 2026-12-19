import Foundation
import LeverageTestSupport
import Testing

@testable import LeverageKit

@Suite("Hosted interaction uploads (FR-225)")
struct HostedInteractionClientTests {
    private static let body = Data(#"{"events":[]}"#.utf8)

    private struct Fixture {
        let host = "interactions-\(UUID().uuidString.lowercased()).test"
        let store = FakeSessionStore()
        let gate: SessionGate
        let client: HostedInteractionClient

        init(_ answers: [StubURLProtocol.Answer], gate: SessionGate = SessionGate(),
             wait: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
            self.gate = gate
            store.token.value = "made-up-native-session"
            let origin = URL(string: "https://\(host)")!
            let session = StubURLProtocol.session(host: host, answers: answers)
            client = HostedInteractionClient(sessions: store, gate: gate, session: session,
                                             origin: origin, wait: wait)
        }

        var requests: [StubURLProtocol.Recorded] {
            StubURLProtocol.requests(host: host)
        }
    }

    @Test("collector backpressure delays retries without blocking permanent failures")
    func retryAfter() async {
        let pauses = Locked<[Duration]>([])
        let fixture = Fixture([
            .init(status: 503, json: "", headers: ["Retry-After": "60"]),
            .init(status: 429, json: "", headers: ["Retry-After": "6000"]),
            .init(status: 503, json: "", headers: ["Retry-After": "invalid"]),
            .init(status: 401, json: "", headers: ["Retry-After": "30"])
        ]) { delay in pauses.update { $0.append(delay) } }
        for _ in 0..<3 { #expect(await fixture.client.upload(Self.body) == .retry) }
        #expect(await fixture.client.upload(Self.body) == .discard)
        #expect(pauses.value == [.seconds(60), .seconds(3600)])
        #expect(fixture.requests.count == 4)
    }

    @Test("closing the session during a storage pause ends delivery")
    func withdrawalDuringBackoff() async {
        let gate = SessionGate()
        let fixture = Fixture([.init(status: 503, json: "", headers: ["Retry-After": "60"])],
                              gate: gate) { _ in gate.close() }
        #expect(await fixture.client.upload(Self.body) == .discard)
        #expect(await fixture.client.upload(Self.body) == .discard)
        #expect(fixture.requests.count == 1)
    }

    @Test("production uploads target the fixed HTTPS endpoint")
    func productionEndpoint() {
        let client = HostedInteractionClient(sessions: FakeSessionStore(), gate: SessionGate())
        #expect(client.endpoint.absoluteString == "https://macinteractionkit.ageoflever.com/v1/batch")
    }

    @Test("uploads only with the public project key and never the native bearer")
    func upload() async throws {
        let fixture = Fixture([.init(status: 204, json: "")])
        #expect(await fixture.client.upload(Self.body) == .accepted)
        #expect(fixture.requests.count == 1)
        let request = try #require(fixture.requests.first)
        #expect(request.url?.absoluteString == "https://\(fixture.host)/v1/batch")
        #expect(request.method == "POST")
        #expect(request.header("Content-Type") == "application/json")
        let authorization = try #require(request.header("Authorization"))
        #expect(authorization.hasPrefix("Bearer mik_"))
        #expect(authorization.count == 43)
        #expect(!authorization.contains("made-up-native-session"))
        #expect(request.header("Cookie") == nil)
        #expect(request.body == Self.body)
    }

    @Test("rejects an oversized body without sending, and permits the exact limit")
    func bodyLimit() async {
        let fixture = Fixture([.init(status: 204, json: "")])
        let limit = 128 * 1024
        let bodyAtLimit = Self.body + Data(repeating: 0x20, count: limit - Self.body.count)
        #expect(await fixture.client.upload(bodyAtLimit + Data([0x20])) == .discard)
        #expect(fixture.requests.isEmpty)
        #expect(await fixture.client.upload(bodyAtLimit) == .accepted)
        #expect(fixture.requests.count == 1)
    }

    @Test("sends nothing for missing, empty or unreadable hosted sessions")
    func noSession() async {
        let fixture = Fixture([.init(status: 204, json: "")])
        fixture.store.token.value = nil
        #expect(await fixture.client.upload(Self.body) == .discard)
        fixture.store.token.value = ""
        #expect(await fixture.client.upload(Self.body) == .discard)
        fixture.store.token.value = "made-up-native-session"
        fixture.store.failure.value = CocoaError(.fileReadUnknown)
        #expect(await fixture.client.upload(Self.body) == .discard)
        #expect(fixture.requests.isEmpty)
    }

    @Test("closing the gate immediately before the task starts prevents the upload")
    func gateClosesBeforeStart() async {
        let fixture = Fixture([.init(status: 204, json: "")])
        fixture.gate.beforeStart = { [weak gate = fixture.gate] _ in gate?.close() }
        #expect(await fixture.client.upload(Self.body) == .discard)
        #expect(!fixture.gate.isOpen)
        #expect(await fixture.client.upload(Self.body) == .discard)
        #expect(fixture.requests.isEmpty)
    }

    @Test("ending the hosted session prevents the child gate from starting an upload")
    func parentClosesBeforeStart() async {
        let parent = SessionGate()
        let gate = SessionGate(parent: parent)
        let fixture = Fixture([.init(status: 204, json: "")], gate: gate)
        gate.beforeStart = { [weak parent] _ in parent?.close() }
        #expect(gate.isOpen)
        #expect(await fixture.client.upload(Self.body) == .discard)
        #expect(!gate.isOpen)
        #expect(fixture.requests.isEmpty)
    }

    @Test("withdrawing consent leaves the parent session and other children open")
    func closeOnlyChild() {
        let parent = SessionGate()
        let gate = SessionGate(parent: parent)
        let sibling = SessionGate(parent: parent)
        gate.close()
        #expect(!gate.isOpen)
        #expect(!gate.whileOpen { Issue.record("Closed child started a request") })
        #expect(parent.isOpen)
        #expect(parent.whileOpen {})
        #expect(sibling.isOpen)
        #expect(sibling.whileOpen {})
    }

    @Test(
        "returns the HTTP outcome without a second attempt",
        arguments: [
            (200, HostedInteractionClient.Result.discard), (400, .invalidBatch), (401, .discard),
            (403, .discard), (413, .invalidBatch), (422, .discard), (408, .retry), (429, .retry),
            (500, .retry), (503, .retry), (599, .retry),
        ])
    func responses(status: Int, expected: HostedInteractionClient.Result) async {
        let fixture = Fixture([.init(status: status, json: ""), .init(status: 204, json: "")])
        #expect(await fixture.client.upload(Self.body) == expected)
        #expect(fixture.requests.count == 1)
    }

    private static let image = Data([0xFF, 0xD8, 0xFF, 0xE0]) + Data(repeating: 0x20, count: 60)
    private static let hash = String(repeating: "0123456789abcdef", count: 4)

    @Test("production screenshots go to the fixed HTTPS image endpoint")
    func productionImageEndpoint() {
        let client = HostedInteractionClient(sessions: FakeSessionStore(), gate: SessionGate())
        #expect(client.images.absoluteString == "https://macinteractionkit.ageoflever.com/v1/frames")
    }

    @Test("puts a screenshot under its hash with the public project key and never the native bearer")
    func uploadImage() async throws {
        let fixture = Fixture([.init(status: 204, json: "")])
        #expect(await fixture.client.uploadImage(Self.image, sha256: Self.hash) == .accepted)
        let request = try #require(fixture.requests.first)
        #expect(request.url?.absoluteString == "https://\(fixture.host)/v1/frames/\(Self.hash)")
        #expect(request.method == "PUT")
        #expect(request.header("Content-Type") == "image/jpeg")
        let authorization = try #require(request.header("Authorization"))
        #expect(authorization.hasPrefix("Bearer mik_"))
        #expect(authorization.count == 43)
        #expect(!authorization.contains("made-up-native-session"))
        #expect(request.header("Cookie") == nil)
        #expect(request.body == Self.image)
    }

    @Test("sends no empty, oversized or misnamed screenshot, and permits the exact limit")
    func imageLimits() async {
        let fixture = Fixture([.init(status: 204, json: "")])
        let atLimit = Self.image + Data(repeating: 0x20, count: 1_048_576 - Self.image.count)
        #expect(await fixture.client.uploadImage(Data(), sha256: Self.hash) == .discard)
        #expect(await fixture.client.uploadImage(atLimit + Data([0x20]), sha256: Self.hash) == .discard)
        for name in [Self.hash.uppercased(), String(Self.hash.dropLast()), "../batch", Self.hash + "0"] {
            #expect(await fixture.client.uploadImage(Self.image, sha256: name) == .discard, "\(name)")
        }
        #expect(fixture.requests.isEmpty)
        #expect(await fixture.client.uploadImage(atLimit, sha256: Self.hash) == .accepted)
        #expect(fixture.requests.count == 1)
    }

    @Test("sends no screenshot without an open hosted session and consent")
    func imageNeedsSessionAndConsent() async {
        let fixture = Fixture([.init(status: 204, json: "")])
        fixture.store.token.value = nil
        #expect(await fixture.client.uploadImage(Self.image, sha256: Self.hash) == .discard)
        fixture.store.token.value = "made-up-native-session"
        fixture.gate.close()
        #expect(await fixture.client.uploadImage(Self.image, sha256: Self.hash) == .discard)
        #expect(fixture.requests.isEmpty)
    }

    @Test(
        "discards a rejected screenshot and retries only temporary failures",
        arguments: [
            (200, HostedInteractionClient.Result.discard), (400, .discard), (401, .discard), (413, .discard),
            (415, .discard), (408, .retry), (429, .retry), (500, .retry), (503, .retry),
        ])
    func imageResponses(status: Int, expected: HostedInteractionClient.Result) async {
        let fixture = Fixture([.init(status: status, json: ""), .init(status: 204, json: "")]) { _ in }
        #expect(await fixture.client.uploadImage(Self.image, sha256: Self.hash) == expected)
        #expect(fixture.requests.count == 1)
    }

    @Test(
        "returns the transport outcome without a second attempt",
        arguments: [
            (URLError.Code.notConnectedToInternet, HostedInteractionClient.Result.retry),
            (.networkConnectionLost, .retry), (.timedOut, .retry), (.cancelled, .discard),
            (.serverCertificateUntrusted, .discard),
        ])
    func failures(code: URLError.Code, expected: HostedInteractionClient.Result) async {
        let fixture = Fixture([.failure(code), .init(status: 204, json: "")])
        #expect(await fixture.client.upload(Self.body) == expected)
        #expect(fixture.requests.count == 1)
    }

    @Test("discards an upload cancelled before it starts")
    func cancelledBeforeStart() async {
        let fixture = Fixture([.init(status: 204, json: "")])
        let result = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await fixture.client.upload(Self.body)
        }.value
        #expect(result == .discard)
        #expect(fixture.requests.isEmpty)
    }

    @Test("discards a redirect without following it")
    func redirect() async {
        let fixture = Fixture([
            .init(status: 302, json: "", headers: ["Location": "/unexpected"]),
            .init(status: 204, json: ""),
        ])
        #expect(await fixture.client.upload(Self.body) == .discard)
        #expect(fixture.requests.count == 1)
    }
}
