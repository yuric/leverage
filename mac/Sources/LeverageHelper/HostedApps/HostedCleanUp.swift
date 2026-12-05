import Foundation
import LeverageKit

/// What a removal leaves on the Mac (FR-180, FR-187). Once a task's app is
/// gone nothing of it is deployed again (the hosting service keeps a
/// removed app's binding to its task), so its snapshots and local images go
/// too. A clean-up that cannot finish, Docker stopped or a folder that
/// cannot be read among the causes, is noted on disk and done again at the
/// helper's next hosted request.
///
/// A pending clean-up takes only what the task held when its app went.
/// Its note lists that, drops each name once it is deleted, and names what
/// a later deploy of the task made or took over since (`kept`), so a
/// resubmission of the same work, whose snapshot has the same hash and
/// whose image the same tag, keeps both. Every step runs in the task's
/// turn (`HostedTasks`), and a retry reads its note again in that turn: a
/// clean-up another request finished meanwhile is not begun again.
///
/// Nothing is deleted on the strength of a note that cannot be read or
/// does not parse: that clean-up stays pending and is reported in the log
/// at every hosted request. What a later deploy makes meanwhile is
/// written beside it (`<task id>.kept`) before the server is told of it.
extension HostedApps {
    /// `<support folder>/hosted/clean-up`: a file per task whose clean-up
    /// is not done yet, kept until it is.
    var cleanUpFolder: URL { hostedFolder.appendingPathComponent("clean-up", isDirectory: true) }

    func cleanUpNote(_ taskID: UUID) -> URL { cleanUpFolder.appendingPathComponent(taskID.contractString) }

    /// What one pending clean-up still has to remove: the names in the
    /// task's snapshot folder and the local image tags, as they were when
    /// the task's app went, less those already deleted. `snapshots` is nil
    /// until the folder could be read, `images` until the backend could list
    /// them; either is then listed at the first chance, less
    /// `keptSnapshots` and `keptImages`: what a later deploy of the task
    /// made since, which is never removed.
    ///
    /// A note says which format it is in (`format`, 1). One that does not,
    /// or names another, or lists a name that cannot be one (`isValid`),
    /// is no list: every other field is optional, so
    /// without it any JSON object would read as "nothing listed yet" and
    /// begin an inventory of everything the task holds.
    struct CleanUpList: Codable, Equatable, Sendable {
        static let currentFormat = 1

        var format = CleanUpList.currentFormat
        var snapshots: [String]?
        var images: [String]?
        var keptSnapshots: [String]?
        var keptImages: [String]?

        var isDone: Bool { snapshots == [] && images == [] }

        /// Whether every name in the list can be what it is listed as. A
        /// snapshot to remove is the name of one entry of the task's
        /// snapshot folder (`WorkSnapshot.isEntryName`). No name anywhere
        /// is empty or holds a NUL, at which a C string ends: such a name
        /// would stand for another one once it reached the C library or a
        /// tool's arguments. A list is checked whole before anything is
        /// deleted on its strength.
        var isValid: Bool {
            (snapshots ?? []).allSatisfy(WorkSnapshot.isEntryName)
                && [images, keptSnapshots, keptImages].allSatisfy { ($0 ?? []).allSatisfy(Self.isName) }
                && !conflicts
        }

        /// Whether a name is listed both to remove and as kept. The helper
        /// never writes such a list (a name it keeps is taken off what is
        /// left to remove in the same write), so one that says both is
        /// damaged, and which half is wrong cannot be told: nothing is
        /// deleted on its strength, the kept artifact least of all.
        var conflicts: Bool {
            let kept = (keptSnapshots ?? []) + (keptImages ?? [])
            // Snapshot names may alias on a case-insensitive volume.
            // Docker tags identify distinct images by their exact spelling.
            return (snapshots ?? []).contains(where: Self.matchesAny(kept))
                || !(Set(images ?? []).isDisjoint(with: kept))
        }

        static func matchesAny(_ names: [String]) -> (String) -> Bool {
            let folded = Set(names.map { $0.lowercased() })
            return { folded.contains($0.lowercased()) }
        }

        static func isName(_ name: String) -> Bool { !name.isEmpty && !name.utf8.contains(0) }
    }

    /// The lists a clean-up could not write to disk, by task.
    final class CleanUpLists: @unchecked Sendable {
        private let lock = NSLock()
        private var lists: [UUID: CleanUpList] = [:]
        func get(_ task: UUID) -> CleanUpList? { lock.withLock { lists[task] } }
        func set(_ task: UUID, _ list: CleanUpList?) { lock.withLock { lists[task] = list } }

    }

    /// What is known of a task's pending clean-up.
    enum PendingCleanUp: Equatable {
        /// None: never begun, or finished.
        case none
        case list(CleanUpList)
        /// A note is there, or may be, and could not be read, or does not
        /// parse (an empty one too): it gives no leave to delete anything.
        case unreadable
    }

    /// The task's pending clean-up: the list this helper kept when the
    /// note could not be written, else the note's.
    func pendingCleanUp(_ taskID: UUID) -> PendingCleanUp {
        if let kept = cleanUpLists.get(taskID) { return .list(kept) }
        let data: Data
        do {
            data = try Data(contentsOf: cleanUpNote(taskID))
        } catch {
            return Self.isNoSuchFile(error) ? .none : .unreadable
        }
        guard let list = try? JSONDecoder().decode(CleanUpList.self, from: data),
              list.format == CleanUpList.currentFormat, list.isValid else { return .unreadable }
        return .list(list)
    }

    /// `<task id>.kept`, beside the note: the names a later deploy made
    /// while the note could not be read, one a line. A clean-up that can
    /// read its note takes them over.
    func keptNote(_ taskID: UUID) -> URL { cleanUpFolder.appendingPathComponent(taskID.contractString + ".kept") }

    /// The names kept beside the note: none when there is no such file,
    /// nil when one is there, or may be, and cannot be read, or holds a
    /// name that is none (`CleanUpList.isName`). Unread is
    /// never taken for none: a clean-up waits rather than delete what a
    /// later deploy made.
    func keptNames(_ taskID: UUID) -> [String]? {
        do {
            let text = try String(contentsOf: keptNote(taskID), encoding: .utf8)
            let names = text.split(separator: "\n").map(String.init)
            return names.allSatisfy(CleanUpList.isName) ? names : nil
        } catch {
            return Self.isNoSuchFile(error) || Self.isNotInAFolder(error) ? [] : nil
        }
    }

    /// The path's parent is no folder (a file where `clean-up/` goes), so
    /// nothing can be at the path.
    static func isNotInAFolder(_ error: any Error) -> Bool {
        let error = error as NSError
        let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError
        return [error, underlying].contains { $0?.domain == NSPOSIXErrorDomain && $0?.code == Int(ENOTDIR) }
    }

    static func isNoSuchFile(_ error: any Error) -> Bool {
        let error = error as NSError
        if error.domain == NSCocoaErrorDomain {
            return error.code == NSFileReadNoSuchFileError || error.code == NSFileNoSuchFileError
        }
        return error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT)
    }

    /// Notes the list on disk, in one move, or keeps it in this helper when
    /// that fails; true when it is on disk. (A note that could be written
    /// once and then not again stays as it was on disk; this helper goes
    /// by its own copy, and `spare` reports that as not durable.)
    @discardableResult
    private func noteCleanUp(_ taskID: UUID, _ list: CleanUpList) -> Bool {
        try? FileManager.default.createDirectory(
            at: cleanUpFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let noted = (try? JSONEncoder().encode(list)).flatMap {
            try? $0.write(to: cleanUpNote(taskID), options: .atomic)
        } != nil
        cleanUpLists.set(taskID, noted ? nil : list)
        if !noted {
            log.warning(
                "the clean-up of task \(taskID.contractString) could not be noted on disk; this helper keeps it")
        }
        return noted
    }

    /// Begins the clean-up of a task whose app a removal just found gone,
    /// in the task's turn: everything the task holds now was that app's,
    /// whatever an earlier pending clean-up had listed or spared.
    func cleanUp(taskID: UUID) async {
        try? FileManager.default.removeItem(at: keptNote(taskID))
        await runCleanUp(taskID, CleanUpList())
    }

    /// Does a pending clean-up again, in the task's turn. The note is read
    /// here, not when the retry was planned: one finished since, by
    /// another request, is not begun again, so nothing recorded after it
    /// is taken for the removed app's. A note that cannot be read is left
    /// for the next request.
    func retryCleanUp(taskID: UUID) async {
        switch pendingCleanUp(taskID) {
        case .none:
            await tasks.cleanUpDone(taskID)
        case .unreadable:
            log.warning("the clean-up note of task \(taskID.contractString) could not be read; it is tried again later")
        case .list(let list):
            await runCleanUp(taskID, list)
        }
    }

    private func runCleanUp(_ taskID: UUID, _ pending: CleanUpList) async {
        var list = pending
        await tasks.cleanUpPending(taskID)
        guard let spared = keptNames(taskID) else {
            log.warning("the names kept from the clean-up of task \(taskID.contractString) could not be read; it is tried again later")
            return
        }
        if !spared.isEmpty {
            // Kept while the note could not be read: the list has them
            // from here on, and is noted before their file goes.
            list.snapshots?.removeAll(where: CleanUpList.matchesAny(spared))
            list.images?.removeAll(where: spared.contains)
            list.keptSnapshots = Self.adding(spared, to: list.keptSnapshots)
            list.keptImages = Self.adding(spared, to: list.keptImages)
        }
        if list.snapshots == nil, let names = snapshots.names(taskID: taskID) {
            let isKept = CleanUpList.matchesAny(list.keptSnapshots ?? [])
            list.snapshots = names.filter { !isKept($0) }
        }
        // The images are listed once, the first time the backend answers.
        let tool = imageTool
        if list.images == nil, let tags = await tool.listImages(taskID: taskID) {
            list.images = tags.filter { !(list.keptImages ?? []).contains($0) }
        }
        guard list.isValid else {
            log.warning("conflicting or invalid clean-up names; the clean-up stays pending")
            return
        }
        // Noted before anything is deleted, so a helper that stops here
        // knows what was the removed app's.
        if noteCleanUp(taskID, list) { try? FileManager.default.removeItem(at: keptNote(taskID)) }
        if let owned = list.snapshots {
            list.snapshots = snapshots.remove(names: owned, taskID: taskID)
        }
        if let owned = list.images, !owned.isEmpty, let present = await tool.listImages(taskID: taskID) {
            let left = present.filter(owned.contains)
            list.images = await tool.removeImages(tags: left, taskID: taskID) ? [] : left
        }
        guard list.isDone else {
            // What is deleted is no longer listed: a snapshot or image of
            // the same name made later is not this clean-up's.
            noteCleanUp(taskID, list)
            log.warning("the clean-up of task \(taskID.contractString) is not done; it is tried again later")
            return
        }
        let note = cleanUpNote(taskID)
        try? FileManager.default.removeItem(at: keptNote(taskID))
        try? FileManager.default.removeItem(at: note)
        if FileManager.default.fileExists(atPath: note.path) {
            // The note could not be removed: it says nothing is left.
            noteCleanUp(taskID, list)
        }
        cleanUpLists.set(taskID, nil)
        await tasks.cleanUpDone(taskID)
    }

    /// Takes snapshots and image tags a hosted request of the task just
    /// made, or found and took over, out of the task's pending clean-up,
    /// for good, in the task's turn. True when that is on disk, or no
    /// clean-up is pending: only then may the server be told of what was
    /// made, so a helper started again never deletes what the server
    /// recorded.
    func spare(taskID: UUID, snapshots: [String] = [], images: [String] = []) -> Bool {
        switch pendingCleanUp(taskID) {
        case .none:
            return true
        case .unreadable:
            // The note cannot be read or changed: the names go beside it.
            guard let kept = keptNames(taskID) else { return false }
            let names = Self.adding(snapshots + images, to: kept)
            try? FileManager.default.createDirectory(
                at: cleanUpFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            return (try? Data(names.joined(separator: "\n").utf8).write(to: keptNote(taskID), options: .atomic)) != nil
        case .list(var list):
            list.snapshots?.removeAll(where: CleanUpList.matchesAny(snapshots))
            list.images?.removeAll(where: images.contains)
            list.keptSnapshots = Self.adding(snapshots, to: list.keptSnapshots)
            list.keptImages = Self.adding(images, to: list.keptImages)
            // Kept in this helper alone it is durable only when no older
            // note is on disk for a helper started again to read.
            return noteCleanUp(taskID, list) || !FileManager.default.fileExists(atPath: cleanUpNote(taskID).path)
        }
    }

    private static func adding(_ names: [String], to kept: [String]?) -> [String] {
        let kept = kept ?? []
        return kept + names.filter { !kept.contains($0) }
    }

    /// Whether a clean-up is left to do, on disk or in this helper.
    func hasLeftovers() async -> Bool {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: cleanUpFolder.path)) ?? []
        let kept = await tasks.pendingCleanUps()
        return names.contains { UUID(uuidString: $0) != nil } || !kept.isEmpty
    }

    /// Does again every clean-up left pending, each in its task's turn.
    func cleanUpLeftovers() async {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: cleanUpFolder.path)) ?? []
        let left = Set(names.compactMap(UUID.init(uuidString:))).union(await tasks.pendingCleanUps())
        for taskID in left.sorted(by: { $0.uuidString < $1.uuidString }) {
            await tasks.begin(taskID)
            await retryCleanUp(taskID: taskID)
            await tasks.end(taskID)
        }
    }
}
