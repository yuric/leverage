import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageApp

/// The app's own Needs you watcher and task Activity, given what a real
/// handoff run read from the API (`HandoffCapture`). Runs only when a
/// capture folder is named: scripts/e2e_handoff.sh does so on a Mac right
/// after the end-to-end test that wrote it, and CI's macOS job with the
/// Linux job's captures. The fake API answers only with the run's captured
/// reads, and the fake notifier posts nothing to the system.
@MainActor
@Suite("A real handoff run, as the app shows it", .serialized,
       .enabled(if: HandoffCapture.folderFromEnvironment != nil))
struct HandoffCaptureRenderTests {
    private func capture() throws -> (HandoffCapture, URL) {
        let folder = try #require(HandoffCapture.folderFromEnvironment)
        return (try HandoffCapture.read(from: folder), folder)
    }

    private func noteRendered(_ line: String, in folder: URL) throws {
        let file = folder.appendingPathComponent(HandoffCapture.renderedFileName)
        if !FileManager.default.fileExists(atPath: file.path) {
            FileManager.default.createFile(atPath: file.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("\(line)\n".utf8))
    }

    @Test("the item opening while the app runs is posted once, naming the signed-out account and the task")
    func notification() async throws {
        let (capture, folder) = try capture()
        guard let notice = capture.notice else { return }
        // Before the item opens: the inbox as it was, without it.
        let before = InboxPage(
            items: notice.inbox.items.filter { $0.id != notice.itemID }, nextAfterSeq: notice.opened.seq - 1)
        let inbox = Locked(before)
        let owner = FakeOwnerAPI()
        owner.script {
            $0.listInbox = { _, _ in inbox.value }
            $0.credentials = { notice.credentials }
            $0.board = { notice.board }
            $0.task = { _ in notice.page }
        }
        let notifier = FakeNotifier()
        let watcher = InboxWatcher(owner: owner, notifier: notifier, cursor: FakeInboxCursorStore(), select: {})
        await watcher.start()
        #expect(notifier.posted.value.isEmpty, "nothing is open when the app starts")

        // The item opens: the shared tail hands the watcher the run's own
        // inbox.opened, as it does while the app runs.
        inbox.value = notice.inbox
        await watcher.handle(events: [notice.opened])
        await watcher.handle(events: [notice.opened])

        let posted = notifier.posted.value
        let account = try #require(capture.accountName(capture.continued, in: notice.credentials))
        let title = notice.page.task.title
        #expect(posted.map(\.itemID) == [notice.itemID], "one notification, for the run's item")
        #expect(posted.first?.title == "\(account) is signed out")
        #expect(posted.first?.body.contains(title) == true, "\(posted.first?.body ?? "-")")
        #expect(posted.first?.body.contains(account) == true, "\(posted.first?.body ?? "-")")
        try noteRendered("notification \(notice.itemID.contractString): \(posted.first?.title ?? "-")", in: folder)
    }

    @Test("the task's Activity tells the interruption and the return in plain language, from the run's log")
    func activity() async throws {
        let (capture, folder) = try capture()
        let owner = FakeOwnerAPI()
        owner.script {
            $0.task = { _ in capture.page }
            $0.credentials = { capture.credentials }
        }
        let model = TaskPageModel(taskID: capture.taskID, api: owner, noteRead: { _ in })
        await model.load()
        let log = model.log
        func text(of event: EventRecord?) -> String? {
            guard let event else { return nil }
            return log.first { $0.seq == event.seq }.map { TaskScreenFixtures.flat($0.text) }
        }

        let stopped = try #require(capture.accountName(capture.stopped))
        let continued = try #require(capture.accountName(capture.continued))
        let events = capture.page.events
        let report = try #require(events.first {
            [.credentialLimitReached, .credentialSignedOut].contains($0.type) && $0.subjectID == capture.stopped
        }, "the run's interruption is in the page's log")
        let reportText = try #require(text(of: report), "the interruption has an Activity line")
        let time = try #require(capture.page.recoveryTimes.first)
        let seconds = try #require(time.seconds)
        #expect(seconds <= capture.ceilingSeconds, "\(seconds) s against the owner's \(capture.ceilingSeconds) s")
        let back: String
        if capture.handedOff {
            #expect(seconds == 0)
            back = "Back at work at once."
        } else {
            #expect(seconds > 0, "a wait takes time")
            back = "Back at work after \(Self.words(seconds))."
        }
        if report.type == .credentialLimitReached {
            #expect(reportText.hasPrefix("\(stopped) reached its five-hour limit. It resets at "), "\(reportText)")
            #expect(reportText.hasSuffix(" \(back)"), "\(reportText)")
        } else {
            #expect(reportText == "\(stopped) was signed out, so Builder stopped. \(back)")
        }

        if capture.continued != capture.stopped {
            let switched = events.first { $0.type == .credentialSwitched && $0.subjectID == capture.continued }
            #expect(text(of: switched) == "Builder moved from \(stopped) to \(continued) and went on from the saved work.")
        }
        if !capture.handedOff {
            let held = events.first { $0.type == .holdOpened && $0.taskID == capture.taskID }
            #expect(text(of: held) == "The task is paused until \(continued) is signed in again.")
        }
        try noteRendered("activity: \(reportText)", in: folder)
    }

    /// The recorded duration in words, written out here rather than taken
    /// from the app: seconds below a minute, then minutes.
    private static func words(_ seconds: Int) -> String {
        let (count, unit) = seconds < 60 ? (seconds, "second") : (seconds / 60, "minute")
        return "\(count) \(unit)\(count == 1 ? "" : "s")"
    }
}
