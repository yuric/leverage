#if LEVERAGE_PUBLIC_RELEASE && os(macOS)
import Darwin
import Foundation

extension InstalledBetaImport {
    private func checked<T: Decodable>(_ type: T.Type, at file: URL) throws -> T {
        guard Self.regular(file), (try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? .max) < 1_048_576 else {
            throw ImportFailure("The migration checkpoint is unreadable.")
        }
        return try JSONDecoder().decode(type, from: Data(contentsOf: file))
    }

    private func wait(for file: URL, runtimeRunning: @Sendable () -> Bool) async throws {
        for _ in 0..<(6 * 3600) {
            try Task.checkCancellation()
            // Seen before the replies are read: a runtime that answers and
            // then exits is reported by its answer, not as stopped.
            let running = runtimeRunning()
            if Self.regular(file) { return }
            if let step = try? String(contentsOf: reply.appendingPathComponent("failed"), encoding: .utf8) {
                throw ImportFailure(Self.runtimeFailure(step.trimmingCharacters(in: .whitespacesAndNewlines)))
            }
            guard running else { throw ImportFailure("The workspace stopped before the import finished. Try again to resume it.") }
            try await Task.sleep(for: .seconds(1))
        }
        throw ImportFailure("The workspace did not finish the restore. Try again to resume it.")
    }

    /// The step runtime.rb names in `reply/failed`. Before handoff the beta
    /// can still be reopened as it was.
    static func runtimeFailure(_ step: String) -> String {
        switch step {
        case "stage":
            "This Mac could not verify its copy of the beta workspace (replay, audit or event counts). Details are in logs/native-workspace.log. Quit and reopen Leverage to try again, or choose Reopen Beta or Start New Workspace then to leave the beta as it was."
        case "populated":
            "This Mac's workspace already has data, so the beta workspace was not moved and nothing was changed. The beta app still opens it. Quit and reopen Leverage to use this Mac's workspace."
        case "enable":
            "This Mac could not open the moved workspace. Details are in logs/native-workspace.log. Quit and reopen Leverage to try again."
        default:
            "This Mac's workspace could not start the import. Details are in logs/native-workspace.log. Quit and reopen Leverage to try again, or choose Reopen Beta or Start New Workspace then to leave the beta as it was."
        }
    }

    /// Before each runtime start: forget the last start's failure, and a
    /// profile or receipt that no published export is bound to yet. Until
    /// then the runtime checks and clears the database again on each start.
    func prepareForRuntimeStart() throws {
        var stale = ["failed"]
        if !Self.regular(input.appendingPathComponent("fenced.json")) { stale += ["target.json", "receipt.json"] }
        for name in stale where FileManager.default.fileExists(atPath: reply.appendingPathComponent(name).path) {
            try FileManager.default.removeItem(at: reply.appendingPathComponent(name))
        }
        try Self.sync(reply)
    }

    private func backend(docker: URL?, home: URL) throws -> InstalledBetaDocker {
        let saved = work.appendingPathComponent("state.json")
        let existing = Self.regular(saved) ? try checked(ImportCheckpoint.self, at: saved) : nil
        return try InstalledBetaDocker(source: source, project: existing?.project, docker: docker, home: home)
    }

    /// Drives the beta's side while the native runtime restores. Once the
    /// handoff proof is published, PostgreSQL checks it again on every resume,
    /// and the beta's engine and volume are no longer needed.
    func complete(buildID: String, docker: URL?, home: URL, runtimeRunning: @Sendable () -> Bool) async throws {
        if Self.regular(enabledProof) { return }
        let file = work.appendingPathComponent("state.json")
        if Self.regular(file) {
            let saved = try checked(ImportCheckpoint.self, at: file)
            if saved.phase == "handed-off" {
                guard saved.support == source.path, saved.target.build == buildID,
                      saved.destination?.profile == saved.target, saved.destination?.generation == saved.generation,
                      saved.destination?.sha256 == saved.sha256 else { throw ImportFailure("The beta handed off to another workspace.") }
                let oldEnvironment = source.appendingPathComponent("server/.env")
                guard Self.folder(oldEnvironment), try FileManager.default.contentsOfDirectory(atPath: oldEnvironment.path).isEmpty,
                      try Self.digest(work.appendingPathComponent("original.env")) == saved.env_sha256 else {
                    throw ImportFailure("The original beta no longer has its recorded fence.")
                }
                try publish(Data(contentsOf: file), archive: nil)
                return
            }
        }
        // The runtime answers before Docker is needed: a native workspace with
        // data is refused and marked even when Docker is missing.
        try await wait(for: profile, runtimeRunning: runtimeRunning)
        let target = try checked(ImportDestination.self, at: profile)
        guard target.build == buildID else { throw ImportFailure("The workspace database belongs to another build.") }
        let journal = try InstalledBetaJournal(selection: self, backend: backend(docker: docker, home: home))
        let prepared = try journal.prepare(target)
        try Task.checkCancellation()
        try publish(JSONEncoder().encode(prepared), archive: journal.archive)
        let receipt = reply.appendingPathComponent("receipt.json")
        try await wait(for: receipt, runtimeRunning: runtimeRunning)
        let final = try InstalledBetaJournal(selection: self, backend: backend(docker: docker, home: home))
        let committed = try final.handoff(checked(ImportDestination.self, at: receipt))
        try publish(JSONEncoder().encode(committed), archive: nil)
    }

    /// Leaves the original beta as it was (Reopen Beta, Start New Workspace)
    /// before the native workspace has been handed the source. The runtime
    /// must not be running. The import is parked (finishParking).
    func cancelBeforeWrites(docker: URL?, home: URL, support: URL, workspace: URL) throws {
        var runtimeLock: Int32 = -1
        defer { if runtimeLock >= 0 { close(runtimeLock) } }
        if Self.folder(workspace) {
            // runtime.rb holds this lock for as long as it runs.
            runtimeLock = open(workspace.appendingPathComponent("runtime.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard runtimeLock >= 0, flock(runtimeLock, LOCK_EX | LOCK_NB) == 0 else {
                throw ImportFailure("Quit the native workspace before reopening the beta.")
            }
        }
        guard !Self.regular(enabledProof) else { throw ImportFailure("The native workspace already owns the beta workspace.") }
        // Only restoring a parked environment needs Docker and the beta's identity.
        if Self.regular(work.appendingPathComponent("original.env")) {
            guard docker != nil else { throw ImportFailure(InstalledBetaJournal.settingsParked) }
            try InstalledBetaJournal(selection: self, backend: backend(docker: docker, home: home)).cancel()
        } else {
            try InstalledBetaJournal.cancelUnparked(self)
        }
        let marker = support.appendingPathComponent("park-import")
        if !Self.regular(marker) {
            try Self.save(Data(UUID().uuidString.utf8), to: marker)
        }
        try Self.finishParking(support: support, workspace: workspace)
    }

    /// Moves an abandoned import to `abandoned-<id>`. `native/` goes with it
    /// only if this import's runtime cleared its database (it published the
    /// profile) and nothing has marked it populated since, so a staged copy
    /// is parked whole and a new import gets a new cluster. Any other
    /// `native/` stays where it is, whichever build made it: the app cannot
    /// read its database. Nothing is deleted.
    static func finishParking(support: URL, workspace: URL) throws {
        let marker = support.appendingPathComponent("park-import")
        guard regular(marker) else { return }
        let id = try String(contentsOf: marker, encoding: .utf8)
        guard UUID(uuidString: id) != nil else { throw ImportFailure("The abandoned import record changed.") }
        let archive = support.appendingPathComponent("abandoned-" + id)
        let fm = FileManager.default
        try fm.createDirectory(at: archive, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // native/ moves first: if the record moved, native/ was already decided.
        let cleared = regular(Self(support: support).profile) && !regular(workspace.appendingPathComponent(populatedMarker))
        for name in (cleared ? [workspace.lastPathComponent] : []) + [directoryName] {
            let src = support.appendingPathComponent(name)
            if fm.fileExists(atPath: src.path) {
                try fm.moveItem(at: src, to: archive.appendingPathComponent(name))
                try sync(archive)
                try sync(support)
            }
        }
        try fm.removeItem(at: marker)
        try sync(support)
    }
}
#endif
