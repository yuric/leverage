#if LEVERAGE_GUEST_REHEARSAL && LEVERAGE_PUBLIC_RELEASE
#error("Private guest fixtures cannot be compiled into a public release.")
#endif
#if LEVERAGE_GUEST_REHEARSAL
import Darwin
import Foundation
@testable import LeverageKit

/// This composition is compiled only for the private runtime evaluation.
actor RehearsalServer: ServerSupervising {
    static let syntheticBuild = "32ee0f02-9f12-444d-be47-c70e380ff052"
    private let root: URL
    private let guest: URL
    private var child: Process?
    private var control: URL?
    private var shutdownWait = 60
    private(set) var claimedTask: RehearsalTask?
    private(set) var stoppedCleanly = false
    private var current: ServerState = .notStarted
    private var disk: URL { root.appendingPathComponent("guest") }
    private var record: URL { root.appendingPathComponent("fixture-release-status") }

    init(support: URL, executable: URL) {
        root = support
        guest = executable
    }

    static func gate(support: URL) -> ReleaseGate {
        let fixture = Data("""
            {"format":1,"revision":1,"minimum_safe_sequence":1,"latest_approved":null,
             "builds":[{"id":"\(syntheticBuild)","version":"runtime-probe","sequence":1,"status":"candidate"}]}
            """.utf8)
        return ReleaseGate(buildID: syntheticBuild, folder: support.appendingPathComponent("fixture-release-status"),
                           fetch: { fixture })
    }

    func state() async -> ServerState {
        if case .running = current, child?.isRunning != true {
            current = .failed(reason: "The private workspace exited.")
        }
        return current
    }

    func start() async -> ServerState {
        guard child == nil else { return current }
        current = .starting
        do {
            let mode = try RehearsalMode.configured()
            if mode == .reopen {
                claimedTask = try RehearsalCheckpoint.claim(in: root, source: RehearsalCheckpoint.signedSource())
            }
            let fm = FileManager.default
            let boot = root.appendingPathComponent("boot-" + UUID().uuidString)
            guard mkdir(boot.path, 0o700) == 0 else { throw POSIXError(.EEXIST) }
            let staging = boot.appendingPathComponent("permit-media")
            guard mkdir(staging.path, 0o700) == 0 else { throw POSIXError(.EEXIST) }
            try Data((mode.rawValue + "\n").utf8).write(to: staging.appendingPathComponent("mode"))
            // Package the exact record the running app just wrote. Only the
            // test manifest can designate this fixed synthetic build.
            let bytes = try Data(contentsOf: record.appendingPathComponent("status.json"))
            let output = staging.appendingPathComponent("status.json")
            try bytes.write(to: output, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: output.path)
            let iso = boot.appendingPathComponent("permit.iso")
            let pack = Process()
            pack.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            pack.arguments = ["makehybrid", "-quiet", "-iso", "-joliet", "-default-volume-name", "permit",
                              "-o", iso.path, staging.path]
            try pack.run()
            pack.waitUntilExit()
            guard pack.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
            let vm = Process()
            vm.executableURL = guest
            vm.arguments = [disk.path, iso.path, String(WorkspacePort.range.lowerBound), String(WorkspacePort.range.upperBound),
                            boot.path, mode.rawValue]
            vm.environment = ["PATH": "/usr/bin:/bin"]
            try vm.run()
            child = vm
            control = boot
            // Durable runs allow extra time for PostgreSQL to close and Linux to halt.
            shutdownWait = mode == .fresh ? 60 : 100
            print("PRIVATE_GUEST_PROCESS mode=\(mode.rawValue) pid=\(vm.processIdentifier)")
            let endpoint = boot.appendingPathComponent("endpoint")
            for _ in 0..<450 {
                guard vm.isRunning else { break }
                if let string = try? String(contentsOf: endpoint, encoding: .utf8),
                   let url = URL(string: string.trimmingCharacters(in: .newlines)),
                   url.scheme == "http", url.host == "127.0.0.1",
                   let port = url.port, WorkspacePort.range.contains(port) {
                    let (data, response) = try await URLSession.shared.data(from: url.appendingPathComponent("v1/health"))
                    guard (response as? HTTPURLResponse)?.statusCode == 200,
                          (try JSONSerialization.jsonObject(with: data) as? [String:String])?["status"] == "ok"
                    else { throw CocoaError(.fileReadCorruptFile) }
                    current = .running(apiBaseURL: url)
                    return current
                }
                try await Task.sleep(for: .seconds(1))
            }
        } catch {}
        await pauseForRelease()
        current = .failed(reason: "The private signed workspace did not become ready.")
        return current
    }

    func pauseForRelease() async {
        guard let child, let control else { return }
        try? Data().write(to: control.appendingPathComponent("finish"))
        for _ in 0..<shutdownWait where child.isRunning { try? await Task.sleep(for: .seconds(1)) }
        stoppedCleanly = !child.isRunning && child.terminationReason == .exit && child.terminationStatus == 0
        if child.isRunning { child.terminate() }
        self.child = nil
        self.control = nil
        current = .notStarted
    }
}
#endif
