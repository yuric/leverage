import Foundation
import LeverageTestSupport
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The stand-ins' copy (`StandIns.copy(into:)`), which every test that runs
/// a stand-in tool makes while other tests start programs at the same time.
@Suite("Stand-in copies", .timeLimit(.minutes(Patience.minutes(1))))
struct StandInsCopyTests {
    #if os(Linux)
    /// Linux refuses to run a file that any process holds open for writing
    /// (ETXTBSY). A child holds a copy of its parent's descriptors from the
    /// moment it is made until its exec, close-on-exec ones included, so a
    /// copied tool still open in the test's process when another test made
    /// a child there failed to start (a stand-in exited 126). The copy must
    /// never open a copied file in the test's process.
    ///
    /// A watcher thread reads this process's descriptors in `/proc/self/fd`
    /// again and again while the stand-ins are copied, and must have read
    /// them during every copy. Linux only: on macOS posix_spawn makes and
    /// execs a child in one system call.
    @Test("no copied file is ever open in the test's process while the stand-ins are copied")
    func theCopyOpensNoCopiedFileInTheTestsProcess() throws {
        let copies = 20
        let scratch = try TemporaryFolder(prefix: "standins-copy-into")
        let watcher = DescriptorWatcher(watching: scratch.url.path + "/")
        let finished = DispatchSemaphore(value: 0)
        Thread {
            watcher.run()
            finished.signal()
        }.start()
        var failure: (any Error)?
        for copy in 0..<copies where failure == nil {
            watcher.mark(copying: copy)
            do {
                _ = try StandIns.copy(into: scratch.path("\(copy)"))
            } catch {
                failure = error
            }
            watcher.mark(copying: nil)
        }
        watcher.stop()
        let stopped = finished.wait(timeout: .now() + .seconds(Int(Patience.scaled(.seconds(10)).components.seconds)))
        try #require(stopped == .success, "the watcher stops within its time")
        if let failure { throw failure }

        let report = watcher.report
        #expect(report.errors == [], "every read of this process's descriptors succeeds")
        #expect(
            (0..<copies).allSatisfy { report.readsDuring[$0, default: 0] > 0 },
            "the descriptors are read during every copy: \(report.readsDuring.sorted { $0.key < $1.key })")
        #expect(report.copiedFilesOpen == [], "copied files open in the test's process during the copy")
    }
    #endif

    @Test("the copy holds every file of the stand-ins with the same bytes, and runnable programs")
    func copyIsFaithful() throws {
        let folder = try TemporaryFolder(prefix: "standins-copy")
        let tools = try StandIns.copy(into: folder.url)
        let source = Self.files(under: StandIns.sourceFolder)
        let copied = Self.files(under: tools.root)
        #expect(!source.isEmpty)
        #expect(copied.keys.sorted() == source.keys.sorted())
        for (path, bytes) in source {
            #expect(copied[path] == bytes, "\(path) differs")
        }
        for program in StandIns.toolNames.map(tools.tool) + [tools.docker, tools.runner, tools.installer] {
            let mode = try FileManager.default.attributesOfItem(atPath: program.path)[.posixPermissions] as? Int
            #expect(mode == 0o755, "\(program.lastPathComponent)")
        }
    }

    /// Every regular file under `root` by its path relative to `root`,
    /// leaving out what the copy leaves out (`state`, `__pycache__`).
    private static func files(under root: URL) -> [String: Data] {
        var found: [String: Data] = [:]
        let prefix = root.resolvingSymlinksInPath().path + "/"
        guard let walk = FileManager.default.enumerator(
            at: root.resolvingSymlinksInPath(), includingPropertiesForKeys: [.isRegularFileKey])
        else { return found }
        for case let url as URL in walk {
            let path = url.resolvingSymlinksInPath().path
            guard path.hasPrefix(prefix) else { continue }
            let relative = String(path.dropFirst(prefix.count))
            if ["state", "__pycache__"].contains(relative.split(separator: "/").first.map(String.init)) {
                continue
            }
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
            found[relative] = try? Data(contentsOf: url)
        }
        return found
    }
}

#if os(Linux)
/// Reads this process's descriptors in `/proc/self/fd` until stopped, and
/// keeps every one that names a file under `prefix`.
private final class DescriptorWatcher: @unchecked Sendable {
    struct Report {
        /// For each copy, how many complete reads began and ended during it.
        var readsDuring: [Int: Int] = [:]
        var copiedFilesOpen: [String] = []
        var errors: [String] = []
    }

    private let prefix: String
    private let lock = NSLock()
    private var copying: Int?
    private var stopped = false
    private var found = Report()

    init(watching prefix: String) { self.prefix = prefix }

    /// The copy in progress, or nil between copies.
    func mark(copying copy: Int?) { lock.withLock { copying = copy } }
    func stop() { lock.withLock { stopped = true } }
    var report: Report { lock.withLock { found } }

    func run() {
        while true {
            let (done, before) = lock.withLock { (stopped, copying) }
            if done { return }
            let read = Self.openFiles()
            lock.withLock {
                switch read {
                case .failure(let error):
                    found.errors.append("\(error)")
                case .success(let targets):
                    found.copiedFilesOpen += targets.filter { $0.hasPrefix(prefix) }
                    if let before, copying == before { found.readsDuring[before, default: 0] += 1 }
                }
            }
        }
    }

    /// What each of this process's descriptors names. A descriptor closed
    /// between the listing and its read is left out; any other failure is
    /// returned.
    private static func openFiles() -> Result<[String], POSIXError> {
        guard let folder = opendir("/proc/self/fd") else { return .failure(error(errno)) }
        defer { closedir(folder) }
        var targets: [String] = []
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        while true {
            errno = 0
            guard let entry = readdir(folder) else {
                return errno == 0 ? .success(targets) : .failure(error(errno))
            }
            let name = withUnsafeBytes(of: entry.pointee.d_name) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            if name == "." || name == ".." { continue }
            let length = readlinkat(dirfd(folder), name, &buffer, buffer.count - 1)
            guard length >= 0 else {
                if errno == ENOENT { continue }
                return .failure(error(errno))
            }
            targets.append(String(decoding: buffer[0..<length].map { UInt8(bitPattern: $0) }, as: UTF8.self))
        }
    }

    private static func error(_ code: Int32) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
}
#endif
