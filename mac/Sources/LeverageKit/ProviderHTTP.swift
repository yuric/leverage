import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The one executor of provider HTTP on the Mac (ADR 0022, PRD FR-079).
/// Today it sends the single catalog request used to check a token or read
/// its usage (TK-2), for the helper; a run that sends requests of its own
/// will use it too. Its guards: the loopback override is refused in a
/// bundled program, a request to the override needs the test token marker,
/// no redirect is followed, the reply body is capped, the session keeps no
/// cache, cookies or credentials, and only the provider's allowed response
/// headers come back. In a test process a request goes only to the loopback
/// override or to an in-memory `StandIn`, and any other is stopped before
/// it is sent (`ProviderHTTPTestGuard`, FR-074). Errors carry only a known
/// host and a code, even when Foundation's error includes details of the
/// original request or provider reply.
public struct ProviderHTTP: Sendable {
    public struct Response: Sendable {
        public let status: Int
        public let headers: [String: String]
        public let body: Data

        public init(status: Int, headers: [String: String], body: Data) {
            self.status = status
            self.headers = headers
            self.body = body
        }
    }

    public struct Failure: Error, Equatable, Sendable {
        public enum Code: String, Sendable {
            case invalidOverride, unsupportedProvider, invalidTestToken, redirect, bodyTooLarge, invalidResponse, unreachable, timedOut
        }

        public let host: String
        public let code: Code

        public init(host: String, code: Code) {
            self.host = host
            self.code = code
        }
    }

    private static let loopback = "127.0.0.1"
    private static let testMarker = #"LVRG-TOKEN-[0-9a-fA-F]{12}(?![0-9a-fA-F])"#
    private let loopbackBase: URL?
    private let standIn: StandIn?

    public init() {
        loopbackBase = nil
        standIn = nil
    }

    /// Read the override once, at the program's startup. Only a development
    /// program outside an app bundle can send test requests to the loopback
    /// origin. `standIn`, which only tests give, answers every request in
    /// memory in place of the network.
    public init(executableURL: URL, environment: [String: String], standIn: StandIn? = nil) throws {
        self.standIn = standIn
        guard let override = environment[EnvironmentKeys.providerAPIBase] else {
            loopbackBase = nil
            return
        }
        guard !BundledProgram.isBundled(executableURL: executableURL),
              let address = URLComponents(string: override), address.scheme?.lowercased() == "http",
              address.percentEncodedHost == Self.loopback, address.user == nil, address.password == nil,
              address.query == nil, address.fragment == nil, address.path.isEmpty || address.path == "/",
              address.port.map({ (1...65_535).contains($0) }) ?? true,
              let base = address.url
        else { throw Failure(host: "", code: .invalidOverride) }
        loopbackBase = base
    }

    /// The validated loopback override this executor sends to, if any: what
    /// a development helper hands on to the runner it starts, which
    /// validates it again (FR-074). Always nil in a bundled program, which
    /// refuses any override at startup.
    public var loopbackOverride: URL? { loopbackBase }

    public func get(_ provider: Provider, token: String, timeout: Duration) async throws -> Response {
        try Task.checkCancellation()
        guard let api = provider.descriptor.api else {
            throw Failure(host: "", code: .unsupportedProvider)
        }
        let address: URL
        if let loopbackBase {
            guard token.range(of: Self.testMarker, options: .regularExpression) != nil else {
                throw Failure(host: Self.loopback, code: .invalidTestToken)
            }
            address = loopbackBase.appending(path: String(api.validityURL.path.drop(while: { $0 == "/" })))
        } else {
            address = api.validityURL
        }
        let host = address.host() ?? ""
        try ProviderHTTPTestGuard.check(
            host: host, viaLoopbackOverride: loopbackBase != nil, viaStandIn: standIn != nil,
            inTestProcess: ProviderHTTPTestGuard.inTestProcess)
        if let trap = ProviderHTTPTestGuard.sendTrap {
            trap(address)
            throw Failure(host: host, code: .unreachable)
        }
        guard timeout > .zero else { throw Failure(host: host, code: .timedOut) }

        let (seconds, attoseconds) = timeout.components
        let interval = Double(seconds) + Double(attoseconds) / 1e18
        var request = URLRequest(url: address, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: interval)
        request.httpMethod = api.validityMethod.value
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (header, value) in api.requestHeaders.value { request.setValue(value, forHTTPHeaderField: header) }
        let auth = api.authentication.value
        request.setValue(auth.scheme.map { "\($0) \(token)" } ?? token, forHTTPHeaderField: auth.header)

        let configuration = URLSessionConfiguration.ephemeral
        var route: String?
        if let standIn {
            // The in-memory handler is the session's only one, so no request
            // of this session can reach the network.
            let registered = ProviderStandInProtocol.register(standIn)
            route = registered
            request.setValue(registered, forHTTPHeaderField: ProviderStandInProtocol.routeHeader)
            configuration.protocolClasses = [ProviderStandInProtocol.self]
        }
        defer { if let route { ProviderStandInProtocol.remove(route) } }
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = interval
        configuration.timeoutIntervalForResource = interval
        let transfer = ProviderReplyTransfer(host: host, headerNames: provider.descriptor.api?.responseHeaders.value ?? [])
        let session = URLSession(configuration: configuration, delegate: transfer, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        // An absolute deadline also bounds a response whose data keeps
        // arriving slowly enough to reset URLSession's idle timer.
        let deadline = ContinuousClock.now.advanced(by: timeout)
        let sentRequest = request
        let reply = try await withThrowingTaskGroup(of: Response.self) { group in
            group.addTask { try await transfer.send(sentRequest, session: session) }
            group.addTask {
                try await Task.sleep(until: deadline, clock: .continuous)
                throw Failure(host: host, code: .timedOut)
            }
            defer { group.cancelAll() }
            guard let reply = try await group.next() else { throw Failure(host: host, code: .invalidResponse) }
            return reply
        }
        try Task.checkCancellation()
        return reply
    }
}

/// URLSession calls the delegate on a serial queue, which owns the reply
/// fields. Cancellation may come from another task, so the pending task and
/// continuation are protected by the lock and taken exactly once.
private final class ProviderReplyTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private typealias Response = ProviderHTTP.Response
    private typealias Failure = ProviderHTTP.Failure
    private static let maximumBodyBytes = 1 << 20
    private let host: String
    private let headerNames: [String]
    private let lock = NSLock()
    private var pending: (task: URLSessionDataTask, continuation: CheckedContinuation<Response, any Error>)?
    private var cancelled = false
    private var status: Int?
    private var headers = [String: String]()
    private var body = Data()

    init(host: String, headerNames: [String]) {
        self.host = host
        self.headerNames = headerNames
    }

    func send(_ request: URLRequest, session: URLSession) async throws -> ProviderHTTP.Response {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let started = lock.withLock {
                    guard !cancelled else { return false }
                    let task = session.dataTask(with: request)
                    pending = (task, continuation)
                    task.resume()
                    return true
                }
                if !started { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let running = lock.withLock {
                cancelled = true
                let running = pending
                pending = nil
                return running
            }
            running?.task.cancel()
            running?.continuation.resume(throwing: CancellationError())
        }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            finish(.failure(Failure(host: host, code: .invalidResponse)))
            completionHandler(.cancel)
            return
        }
        guard !(300..<400).contains(http.statusCode) else {
            finish(.failure(Failure(host: host, code: .redirect)))
            completionHandler(.cancel)
            return
        }
        status = http.statusCode
        for name in headerNames { headers[name] = http.value(forHTTPHeaderField: name) }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard data.count <= Self.maximumBodyBytes - body.count else {
            finish(.failure(Failure(host: host, code: .bodyTooLarge)))
            dataTask.cancel()
            return
        }
        body.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if error == nil, let status {
            finish(.success(Response(status: status, headers: headers, body: body)))
            return
        }
        let code: Failure.Code
        switch (error as? URLError)?.code {
        case .timedOut: code = .timedOut
        case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .networkConnectionLost, .notConnectedToInternet,
             .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .clientCertificateRejected,
             .clientCertificateRequired, .internationalRoamingOff, .dataNotAllowed, .callIsActive:
            code = .unreachable
        default: code = .invalidResponse
        }
        finish(.failure(Failure(host: host, code: code)))
    }

    private func finish(_ result: Result<Response, any Error>) {
        let continuation = lock.withLock {
            let continuation = pending?.continuation
            pending = nil
            return continuation
        }
        continuation?.resume(with: result)
    }
}
