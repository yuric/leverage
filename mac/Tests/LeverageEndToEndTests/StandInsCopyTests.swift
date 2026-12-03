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
    /// copied tool that a child made during the copy still holds open fails
    /// to start (a stand-in exited 126). The copy must leave no descriptor of
    /// a copied file in the test's process for a child to take.
    ///
    /// Children are made while copies are written and held before their
    /// exec, in their file actions, by opening a FIFO nobody writes; each
    /// one's descriptors are then read in `/proc`. Linux only: macOS's
    /// posix_spawn makes and execs the child in one system call.
    @Test("no child made while the stand-ins are copied holds a copied file")
    func childrenMadeDuringTheCopyHoldNoCopiedFile() throws {
        let scratch = try TemporaryFolder(prefix: "standins-copy")
        let fifo = scratch.path("hold").path
        try #require(mkfifo(fifo, 0o600) == 0)
        let children = 64

        // Each thread makes one child at its turn; posix_spawn returns only
        // once the FIFO is opened for writing and the child has run.
        let started = Counter()
        let threads = (0..<children).map { _ in
            Thread {
                var actions = posix_spawn_file_actions_t()
                posix_spawn_file_actions_init(&actions)
                defer { posix_spawn_file_actions_destroy(&actions) }
                posix_spawn_file_actions_addopen(&actions, 3, fifo, O_RDONLY, 0)
                var pid: pid_t = 0
                let argv: [UnsafeMutablePointer<CChar>?] = [strdup("/bin/true"), nil]
                defer { argv.forEach { free($0) } }
                started.add()
                if posix_spawn(&pid, "/bin/true", &actions, nil, argv, environ) == 0 {
                    var status: Int32 = 0
                    while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
                }
            }
        }

        var copies: [TemporaryFolder] = []
        var held: [pid_t] = []
        var next = 0
        let deadline = Date().addingTimeInterval(Double(Patience.scaled(.seconds(20)).components.seconds))
        // Copy again and again, starting a thread every millisecond of each
        // copy, until every child is held.
        while held.count < children, Date() < deadline {
            let folder = try TemporaryFolder(prefix: "standins-copy-into")
            copies.append(folder)
            let copying = Thread {
                _ = try? StandIns.copy(into: folder.url)
            }
            copying.start()
            while !copying.isFinished {
                if next < children {
                    threads[next].start()
                    next += 1
                }
                usleep(1_000)
            }
            held = Self.heldChildren()
        }
        // Another child of this process may be listed too, before its exec.
        #expect(held.count >= children, "every child is made and held before its exec: \(held.count) held")

        var holding: [String] = []
        for child in held {
            for target in Self.openFiles(of: child)
            where copies.contains(where: { target.hasPrefix($0.url.path + "/") }) {
                holding.append("\(child): \(target)")
            }
        }

        // Let the children run, and wait for every thread.
        let release = open(fifo, O_WRONLY | O_NONBLOCK)
        if release >= 0 { close(release) }
        while threads.contains(where: { !$0.isFinished }) { usleep(10_000) }
        #expect(started.value == children)
        #expect(holding.isEmpty, "children made during the copy hold copied files: \(holding.prefix(5))")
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

    #if os(Linux)
    /// This process's children that have not run their own program yet.
    private static func heldChildren() -> [pid_t] {
        let me = getpid()
        let ownProgram = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/exe")
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: "/proc")) ?? []
        return entries.compactMap { pid_t($0) }.filter { pid in
            guard let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8),
                  let close = stat.lastIndex(of: ")")
            else { return false }
            // "pid (name) state ppid ..."
            let fields = stat[stat.index(after: close)...].split(separator: " ")
            guard fields.count > 2, pid_t(fields[2]) == me else { return false }
            return (try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/\(pid)/exe")) == ownProgram
        }
    }

    /// What each of a process's descriptors names.
    private static func openFiles(of pid: pid_t) -> [String] {
        let folder = "/proc/\(pid)/fd"
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        return entries.compactMap { try? FileManager.default.destinationOfSymbolicLink(atPath: "\(folder)/\($0)") }
    }

    #endif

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
/// A count several threads add to.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func add() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}
#endif
