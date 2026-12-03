import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A run-time guard behind FR-074: inside a test process, `ProviderHTTP`
/// sends a request only over the validated loopback override, or answers it
/// in memory from a `ProviderHTTP.StandIn`. Any other request would go to
/// the provider's real endpoint, so it is stopped before any session or
/// connection exists.
///
/// The guard turns on when the process is a test runner: XCTest is loaded,
/// a test bundle is loaded, or the program is a test runner by its name and
/// layout. It is not an environment switch, so no setting a user could make
/// can turn it on in the shipped app, and none can turn it off in a test. A
/// shipped program loads no test bundle and no XCTest, and is named
/// LeverageApp, LeverageHelper, LeverageRunner or LeverageMCP.
public enum ProviderHTTPTestGuard {
    /// The request was aimed at a real host from a test process.
    public struct Violation: Error, Equatable, Sendable {
        public let host: String

        public init(host: String) { self.host = host }
    }

    /// When true, a violation throws `Violation`. By default a violation
    /// ends the process with a message, because callers fold a thrown error
    /// into an ordinary failed check and a test could pass over it. Only the
    /// guard's own test sets this.
    @TaskLocal public static var throwsInsteadOfStopping = false

    /// A test's own seam. When set, `ProviderHTTP.get` reports the address
    /// it would send to, after the guard has passed, and fails with an
    /// unreachable error instead of creating a session. A test of the guard
    /// sets it, so that a regression of the guard still sends nothing.
    @TaskLocal public static var sendTrap: (@Sendable (URL) -> Void)?

    /// Whether this process is a test runner. Decided once.
    public static let inTestProcess: Bool = isTestProcess(
        bundlePaths: Bundle.allBundles.map(\.bundlePath),
        program: Bundle.main.executableURL?.path ?? CommandLine.arguments.first ?? "",
        xctestLoaded: NSClassFromString("XCTestCase") != nil)

    /// The suffix of the program SwiftPM 6.4 builds on Linux to run a test
    /// target, beside the target's shared library: `<Target>-test-runner`
    /// and `<Target>.so`, with no `.xctest` bundle.
    static let linuxRunnerSuffix = "-test-runner"

    /// Whether a process with these loaded bundles, this program path and
    /// XCTest loaded or not is a test runner. `fileExists` looks for the
    /// shared library beside a Linux runner program.
    public static func isTestProcess(
        bundlePaths: [String], program: String, xctestLoaded: Bool,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> Bool {
        if xctestLoaded { return true }
        if bundlePaths.contains(where: { $0.lowercased().hasSuffix(".xctest") }) { return true }
        let path = URL(fileURLWithPath: program)
        let name = path.lastPathComponent
        let lowered = name.lowercased()
        if lowered.hasSuffix(".xctest") || lowered == "xctest" || lowered == "swiftpm-testing-helper" { return true }
        guard name.hasSuffix(linuxRunnerSuffix) else { return false }
        let target = name.dropLast(linuxRunnerSuffix.count)
        guard !target.isEmpty else { return false }
        return fileExists(path.deletingLastPathComponent().appendingPathComponent("\(target).so").path)
    }

    /// Refuses a request to `host` unless it goes to the loopback override
    /// or a `ProviderHTTP.StandIn` answers it in memory.
    public static func check(host: String, viaLoopbackOverride: Bool, viaStandIn: Bool, inTestProcess: Bool) throws {
        guard inTestProcess, !viaLoopbackOverride, !viaStandIn else { return }
        if throwsInsteadOfStopping { throw Violation(host: host) }
        fatalError("""
            A test sent a request to the real provider host \(host) (FR-074). \
            Build ProviderHTTP with the loopback override or a StandIn.
            """)
    }
}

extension ProviderHTTP {
    /// An in-memory provider, for tests: it answers each request of an
    /// executor built with it, and nothing of that executor's reaches the
    /// network. The executor's session has one handler, LeverageKit's own,
    /// which calls `answer` and passes on its reply; it has no way to send
    /// a request onward. The shipped programs never build one.
    public struct StandIn: Sendable {
        /// What the stand-in gives for a request.
        public enum Reply: Sendable {
            /// A response with `status` and `headers`, then the body in
            /// `chunks`; when `finishes` is false the reply never ends, as a
            /// stalled connection.
            case response(status: Int, headers: [String: String], chunks: [Data], finishes: Bool)
            /// The request fails as it would on the network, with `error`.
            case failure(URLError)

            /// A response with these parts; a finished one by default.
            public static func reply(
                status: Int = 200, headers: [String: String] = [:], body: Data? = nil, finishes: Bool = true
            ) -> Reply {
                .response(status: status, headers: headers, chunks: body.map { [$0] } ?? [], finishes: finishes)
            }
        }

        let answer: @Sendable (URLRequest) -> Reply
        let stopped: @Sendable () -> Void

        /// `answer` is given each request as the session would send it;
        /// `stopped` is called when the session stops a request, after a
        /// timeout or a cancellation, or after it ended.
        public init(
            stopped: @escaping @Sendable () -> Void = {}, answer: @escaping @Sendable (URLRequest) -> Reply
        ) {
            self.answer = answer
            self.stopped = stopped
        }
    }
}

/// The one handler of an executor's session that has a stand-in. It finds
/// the stand-in by the route the executor put on the request, removes the
/// route, and passes on the stand-in's reply. It is final and internal, so
/// no test can give a handler of its own that sends the request onward.
final class ProviderStandInProtocol: URLProtocol, @unchecked Sendable {
    static let routeHeader = "X-Leverage-Provider-Stand-In"
    private static let lock = NSLock()
    nonisolated(unsafe) private static var routes: [String: ProviderHTTP.StandIn] = [:]
    private let ownLock = NSLock()
    private var answering: ProviderHTTP.StandIn?

    static func register(_ standIn: ProviderHTTP.StandIn) -> String {
        let route = UUID().uuidString
        lock.withLock { routes[route] = standIn }
        return route
    }

    static func remove(_ route: String) {
        _ = lock.withLock { routes.removeValue(forKey: route) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var seen = request
        let route = seen.value(forHTTPHeaderField: Self.routeHeader)
        seen.setValue(nil, forHTTPHeaderField: Self.routeHeader)
        guard let route, let standIn = Self.lock.withLock({ Self.routes[route] }), let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        ownLock.withLock { answering = standIn }
        switch standIn.answer(seen) {
        case .failure(let error):
            client?.urlProtocol(self, didFailWithError: error)
        case .response(let status, let headers, let chunks, let finishes):
            guard let response = HTTPURLResponse(
                url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)
            else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            // Allowed, as a real reply would be: the executor's session
            // keeps no cache, which a test of it then shows.
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .allowed)
            for chunk in chunks { client?.urlProtocol(self, didLoad: chunk) }
            if finishes { client?.urlProtocolDidFinishLoading(self) }
        }
    }

    override func stopLoading() {
        ownLock.withLock { answering }?.stopped()
    }
}
