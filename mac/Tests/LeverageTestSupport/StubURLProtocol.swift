import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import LeverageKit

/// A stand-in for the network. Each test registers the answers for its own
/// host, so tests running in parallel never see each other's answers or
/// requests. A host answers with one fixed answer, with a list of answers in
/// order (the last one repeats), or with a function of the request.
public final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    public struct Answer: Sendable {
        public var status: Int
        public var body: Data
        public var headers: [String: String]
        /// When set, the request fails with this error instead of answering.
        public var failure: URLError.Code?
        /// When set, the answer is delivered once this is signalled, as a
        /// reply that arrives late; other requests are answered meanwhile.
        public var held: DispatchSemaphore?

        /// This answer, delivered once `signal` is signalled.
        public func held(until signal: DispatchSemaphore) -> Answer {
            var answer = self
            answer.held = signal
            return answer
        }

        public init(status: Int, body: Data, headers: [String: String] = [:]) {
            self.status = status
            self.body = body
            self.headers = headers
            self.failure = nil
        }

        public init(status: Int, json: String, headers: [String: String] = [:]) {
            self.init(status: status, body: Data(json.utf8), headers: headers)
        }

        /// The request fails as if the network did, with `code`.
        public static func failure(_ code: URLError.Code) -> Answer {
            var answer = Answer(status: 0, body: Data())
            answer.failure = code
            return answer
        }
    }

    /// A request as the stub saw it, with its body read from the stream
    /// `URLSession` turns it into.
    public struct Recorded: Sendable {
        public let request: URLRequest
        public let body: Data?

        public var method: String? { request.httpMethod }
        public var url: URL? { request.url }
        public func header(_ name: String) -> String? { request.value(forHTTPHeaderField: name) }
    }

    private enum Script {
        case answers([Answer])
        case respond(@Sendable (URLRequest, Data?) -> Answer)
    }

    /// A launch may script both the hosted endpoint and the same loopback URL as an earlier launch.
    /// The session's header stays inside this protocol and identifies its own set of responses.
    private static let scopeHeader = "X-Leverage-Test-Scope"
    private struct Route: Hashable {
        let host: String
        let scope: UUID?
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var scripts: [Route: Script] = [:]
    nonisolated(unsafe) private static var seen: [Route: [Recorded]] = [:]

    /// Returns a session whose requests to `host` get `answer`.
    public static func session(host: String, answer: Answer) -> URLSession {
        session(host: host, answers: [answer])
    }

    /// Returns a session whose requests to `host` get `answers` in order;
    /// the last one answers every request after it.
    public static func session(host: String, scope: UUID? = nil, answers: [Answer]) -> URLSession {
        precondition(!answers.isEmpty, "give at least one answer")
        return install(host: host, scope: scope, script: .answers(answers))
    }

    /// Returns a session whose requests to `host` are answered by `respond`,
    /// given the request and its body.
    public static func session(
        host: String, scope: UUID? = nil, respond: @escaping @Sendable (URLRequest, Data?) -> Answer
    ) -> URLSession {
        install(host: host, scope: scope, script: .respond(respond))
    }

    /// The last request made to `host`, if any.
    public static func lastRequest(host: String) -> URLRequest? {
        lock.withLock { seen[Route(host: host, scope: nil)]?.last?.request }
    }

    /// Every request made to `host`, in order.
    public static func requests(host: String, scope: UUID? = nil) -> [Recorded] {
        lock.withLock { seen[Route(host: host, scope: scope)] ?? [] }
    }

    private static func install(host: String, scope: UUID?, script: Script) -> URLSession {
        let route = Route(host: host, scope: scope)
        lock.withLock {
            scripts[route] = script
            seen[route] = []
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        if let scope { configuration.httpAdditionalHeaders = [scopeHeader: scope.uuidString] }
        return URLSession(configuration: configuration)
    }

    override public class func canInit(with request: URLRequest) -> Bool { true }

    override public class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    /// The same answers for `ProviderHTTP`, which takes no URLProtocol of a
    /// test's own (FR-074): its own in-memory handler asks this stand-in,
    /// which records the request and answers from the host's script.
    public static let providerStandIn = ProviderHTTP.StandIn { request in
        guard let answer = answer(to: request) else { return .failure(URLError(.cannotConnectToHost)) }
        if let failure = answer.failure { return .failure(URLError(failure)) }
        return .response(
            status: answer.status,
            headers: ["Content-Type": "application/json"].merging(answer.headers) { _, supplied in supplied },
            chunks: [answer.body], finishes: true)
    }

    /// Records `request` and finds its host's answer, if the host has a script.
    private static func answer(to request: URLRequest) -> Answer? {
        let scope = request.value(forHTTPHeaderField: scopeHeader).flatMap(UUID.init(uuidString:))
        let host = request.url?.host() ?? ""
        let body = request.httpBody ?? read(request.httpBodyStream)
        let recorded = Recorded(request: request, body: body)
        let (script, index) = lock.withLock { () -> (Script?, Int) in
            // A script registered for "host:port" answers that port; any other
            // request goes to the script of its host alone.
            var route = Route(host: host, scope: scope)
            if let port = request.url?.port {
                let withPort = Route(host: "\(host):\(port)", scope: scope)
                if scripts[withPort] != nil { route = withPort }
            }
            seen[route, default: []].append(recorded)
            return (scripts[route], seen[route, default: []].count - 1)
        }
        switch script {
        case .answers(let answers):
            return answers[min(index, answers.count - 1)]
        case .respond(let respond):
            return respond(request, body)
        case nil:
            return nil
        }
    }

    override public func startLoading() {
        let answer = Self.answer(to: request)
        guard let held = answer?.held else { return deliver(answer) }
        // Off the loading thread, so that it answers the next request.
        // FoundationNetworking's URLProtocol is not Sendable to the compiler.
        let loading = Loading(stub: self)
        DispatchQueue.global().async {
            _ = held.wait(timeout: .now() + 30)
            loading.stub.deliver(answer)
        }
    }

    private struct Loading: @unchecked Sendable {
        let stub: StubURLProtocol
    }

    private func deliver(_ answer: Answer?) {
        guard let answer, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        if let failure = answer.failure {
            client?.urlProtocol(self, didFailWithError: URLError(failure))
            return
        }
        guard let response = HTTPURLResponse(
            url: url, statusCode: answer.status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"].merging(answer.headers) { _, supplied in supplied })
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        #if canImport(Darwin)
        // FoundationNetworking does not implement URLProtocolClient's redirect callback.
        if answer.status == 302, let location = answer.headers["Location"], let next = URL(string: location, relativeTo: url) {
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: next), redirectResponse: response)
        }
        #endif
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: answer.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override public func stopLoading() {}

    private static func read(_ stream: InputStream?) -> Data? {
        guard let stream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}
