import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A run-time guard behind FR-074: inside a test process, `ProviderHTTP`
/// never sends a request to a host other than the loopback stand-in. A test
/// that builds the executor without stand-in routing (no loopback override,
/// no `URLProtocol` stand-in) would otherwise select the provider's real
/// endpoint, so the request is refused before any session or connection
/// exists.
///
/// The guard turns on when the process is a test runner: XCTest is loaded,
/// a test bundle is loaded, or the program is a test runner by name. It is
/// not an environment switch, so no setting a user could make can turn it on
/// in the shipped app, and none can turn it off in a test. A shipped
/// program loads no test bundle and no XCTest.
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
        arguments: CommandLine.arguments,
        xctestLoaded: NSClassFromString("XCTestCase") != nil)

    public static func isTestProcess(bundlePaths: [String], arguments: [String], xctestLoaded: Bool) -> Bool {
        if xctestLoaded { return true }
        if bundlePaths.contains(where: { $0.lowercased().hasSuffix(".xctest") }) { return true }
        let program = (arguments.first.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "").lowercased()
        return program.hasSuffix(".xctest") || program == "xctest" || program == "swiftpm-testing-helper"
    }

    /// Whether `classes` is a list a test supplied and that can only answer
    /// in memory: not empty, every class a `URLProtocol` subclass, and none
    /// of them one of Foundation's own, whose list includes the real HTTP
    /// handler. A list that carries a system class can fall through to the
    /// network, so it does not count as stand-in routing.
    public static func answersInMemoryOnly(_ classes: [AnyClass]?) -> Bool {
        guard let classes, !classes.isEmpty else { return false }
        let system = Set(
            [URLSessionConfiguration.ephemeral, .default].flatMap { $0.protocolClasses ?? [] }.map(ObjectIdentifier.init))
        return classes.allSatisfy { candidate in
            candidate is URLProtocol.Type && candidate != URLProtocol.self
                && !system.contains(ObjectIdentifier(candidate))
        }
    }

    /// Refuses a request to `host` unless it goes to the loopback override
    /// or a `URLProtocol` stand-in answers every request of the session.
    public static func check(host: String, viaLoopbackOverride: Bool, viaStandIn: Bool, inTestProcess: Bool) throws {
        guard inTestProcess, !viaLoopbackOverride, !viaStandIn else { return }
        if throwsInsteadOfStopping { throw Violation(host: host) }
        fatalError("""
            A test sent a request to the real provider host \(host) (FR-074). \
            Build ProviderHTTP with the loopback override or protocolClasses.
            """)
    }
}
