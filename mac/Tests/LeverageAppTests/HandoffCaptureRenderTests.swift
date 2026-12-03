import Foundation
import LeverageKit
import LeverageTestSupport
import Testing

@testable import LeverageApp

/// The app's own Needs you watcher and task Activity, given what a real
/// handoff run read from the API (`HandoffCapture`). Runs only when
/// scripts/e2e_handoff.sh names a capture folder, on a Mac, right after the
/// end-to-end test that wrote it; the fake API answers only with the run's
/// captured reads, and the fake notifier posts nothing to the system.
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

    @Test("the Needs you item the run opened is the one the watcher posts, naming the signed-out account and the task")
    func notification() async throws {
        let (capture, folder) = try capture()
        guard let notice = capture.notice else { return }
        let owner = FakeOwnerAPI()
        owner.script {
            $0.listInbox = { _, _ in notice.inbox }
            $0.credentials = { notice.credentials }
            $0.board = { notice.board }
            $0.task = { _ in notice.page }
        }
        let notifier = FakeNotifier()
        let watcher = InboxWatcher(
            owner: owner, notifier: notifier, cursor: FakeInboxCursorStore(), select: {})
        await watcher.start()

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
        let limit = try #require(events.first { $0.type == .credentialLimitReached && $0.subjectID == capture.stopped })
        let limitText = try #require(text(of: limit), "the limit has an Activity line")
        #expect(limitText.hasPrefix("\(stopped) reached its five-hour limit."), "\(limitText)")
        let time = try #require(capture.page.recoveryTimes.first)
        let seconds = try #require(time.seconds)
        #expect(seconds <= capture.ceilingSeconds, "\(seconds) s against the owner's \(capture.ceilingSeconds) s")
        if capture.handedOff {
            #expect(limitText.hasSuffix(" Back at work at once."), "\(limitText)")
        } else {
            #expect(limitText.hasSuffix(seconds == 0 ? " Back at work at once." : "."), "\(limitText)")
            #expect(limitText.contains(" Back at work "), "\(limitText)")
        }

        let switched = events.first { $0.type == .credentialSwitched && $0.subjectID == capture.continued }
        #expect(text(of: switched) == "Builder moved from \(stopped) to \(continued) and went on from the saved work.")
        if !capture.handedOff {
            let held = events.first { $0.type == .holdOpened && $0.taskID == capture.taskID }
            #expect(text(of: held) == "The task is paused until \(continued) is signed in again.")
        }
        try noteRendered("activity: \(limitText)", in: folder)
    }
}
