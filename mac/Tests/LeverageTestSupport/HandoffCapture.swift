import Foundation
import LeverageKit

/// What a handoff end-to-end run read from the real API, kept so that the
/// app's own code can show it afterwards (PRD release acceptance, Handoff).
/// The end-to-end lane has no `LeverageApp` (it builds on Linux), so
/// `scripts/e2e_handoff.sh` writes this from the run and, on a Mac, hands
/// the folder to the app lane's `HandoffCaptureRenderTests` in
/// `HandoffCapture.environmentKey`. Every value is the API's own answer,
/// read during or after that run: nothing in it is made up.
public struct HandoffCapture: Codable, Equatable, Sendable {
    /// The folder `scripts/e2e_handoff.sh` names to the app lane.
    public static let environmentKey = "LEVERAGE_E2E_HANDOFF_CAPTURE"
    /// The folder a test writes under its own, and its one file.
    public static let folderName = "app-capture"
    public static let fileName = "capture.json"
    /// The file the app lane writes beside it, one line per check it made,
    /// so the script can tell that the checks ran.
    public static let renderedFileName = "rendered.txt"

    /// The Needs you item the run opened, and what the app reads to name it,
    /// all read while the item was open.
    public struct Notice: Codable, Equatable, Sendable {
        public let itemID: UUID
        public let inbox: InboxPage
        public let credentials: CredentialsList
        public let board: Board
        public let page: TaskPage

        public init(itemID: UUID, inbox: InboxPage, credentials: CredentialsList, board: Board, page: TaskPage) {
            self.itemID = itemID
            self.inbox = inbox
            self.credentials = credentials
            self.board = board
            self.page = page
        }
    }

    public let taskID: UUID
    /// The account whose run stopped, and the one the work went on with.
    public let stopped: UUID
    public let continued: UUID
    /// Whether the work went on in the report's own command (0 s) or after a wait.
    public let handedOff: Bool
    /// The recovery time ceiling the owner set, as the settings read returns it.
    public let ceilingSeconds: Int
    public let notice: Notice?
    /// The task page and the credentials once the task was Done.
    public let page: TaskPage
    public let credentials: CredentialsList

    public init(
        taskID: UUID, stopped: UUID, continued: UUID, handedOff: Bool, ceilingSeconds: Int, notice: Notice?,
        page: TaskPage, credentials: CredentialsList
    ) {
        self.taskID = taskID
        self.stopped = stopped
        self.continued = continued
        self.handedOff = handedOff
        self.ceilingSeconds = ceilingSeconds
        self.notice = notice
        self.page = page
        self.credentials = credentials
    }

    /// Writes `<folder>/app-capture/capture.json`.
    public func write(under folder: URL) throws {
        let capture = folder.appendingPathComponent(Self.folderName, isDirectory: true)
        try FileManager.default.createDirectory(at: capture, withIntermediateDirectories: true)
        try LeverageJSON.encoder().encode(self).write(to: capture.appendingPathComponent(Self.fileName))
    }

    /// Reads the capture in `folder` (an `app-capture` folder).
    public static func read(from folder: URL) throws -> HandoffCapture {
        try LeverageJSON.decoder().decode(
            HandoffCapture.self, from: Data(contentsOf: folder.appendingPathComponent(fileName)))
    }

    /// The capture folder the script named, if any.
    public static var folderFromEnvironment: URL? {
        guard let path = ProcessInfo.processInfo.environment[environmentKey], !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// The account as the app names it: "Claude, One".
    public func accountName(_ id: UUID, in list: CredentialsList? = nil) -> String? {
        guard let credential = (list ?? credentials).credentials.first(where: { $0.credential.id == id })?.credential
        else { return nil }
        return "\(credential.provider.descriptor.displayName), \(credential.name)"
    }
}
