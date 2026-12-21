import AppKit
import Foundation
import LeverageKit
import Observation

/// Where the owner is in the window.
@MainActor
@Observable
final class Navigator {
    enum Place: String, CaseIterable, Sendable {
        case board, needsYou, chat, decided, activity, agents, credentials, handoff, imaginarium, rules, projects
        /// Leverage's own subscription, opened from the account menu (FR-002).
        case subscription

        var allowsInteractionSharing: Bool {
            switch self {
            case .credentials, .subscription: false
            case .board, .needsYou, .chat, .decided, .activity, .agents, .handoff, .imaginarium, .rules, .projects: true
            }
        }
    }

    enum RulesTab: String, CaseIterable { case rules, workspaceSettings, analytics }

    /// Only reviewed places and the three fixed Rules tabs can become section IDs.
    struct InteractionSection: RawRepresentable, CaseIterable {
        let rawValue: String

        static let allCases = (
            Place.allCases.filter { $0.allowsInteractionSharing && $0 != .rules }.map(\.rawValue)
                + RulesTab.allCases.map(\.rawValue)
        ).map(InteractionSection.init(rawValue:))
    }

    var rulesTab: RulesTab = .rules
    var interactionSection: InteractionSection {
        InteractionSection(rawValue: place == .rules ? rulesTab.rawValue : place.rawValue)
    }

    private(set) var place: Place = .board
    /// Shared by the pane, the Board and the Add task sheet.
    var boardFilter = BoardFilter()
    var boardLayout: ViewLayout = .board
    var boardGrouping: ViewGrouping = .none
    var boardSorting: ViewSorting = .priority
    private(set) var savedViewID: UUID?
    @ObservationIgnored private var appliedSavedView: SavedView?
    @ObservationIgnored private var previousBoardPresentation: (ViewLayout, ViewGrouping, ViewSorting)?
    var selectedListRowID: BoardListGroup.Row.ID?

    func selectSavedView(_ id: UUID) {
        if savedViewID != id {
            if savedViewID == nil { previousBoardPresentation = (boardLayout, boardGrouping, boardSorting) }
            savedViewID = id
            appliedSavedView = nil
            (boardLayout, boardGrouping, boardSorting) = (.list, .none, .priority)
            selectListRow(nil)
        }
        show(.board)
    }

    func adopt(_ view: SavedView) {
        guard view.id == savedViewID, view != appliedSavedView else { return }
        appliedSavedView = view
        (boardLayout, boardGrouping, boardSorting) = (view.layout, view.grouping, view.sorting)
    }

    private func leaveSavedView() {
        savedViewID = nil
        appliedSavedView = nil
        if let previousBoardPresentation {
            (boardLayout, boardGrouping, boardSorting) = previousBoardPresentation
            self.previousBoardPresentation = nil
        }
    }

    func selectBoard() {
        if returningToBoard {
            shortcut(.board)
            return
        }
        if savedViewID != nil {
            leaveSavedView()
            selectListRow(nil)
        }
        show(.board)
    }

    func selectLabel(_ id: UUID) {
        leaveSavedView()
        boardFilter = BoardFilter()
        boardFilter.options.labelIDs = [id]
        selectListRow(nil)
        show(.board)
    }

    func selectListRow(_ id: BoardListGroup.Row.ID?) {
        selectedListRowID = id
        selectedBoardTaskID = id?.task
    }
    /// The task whose page is open in the content area (MA-9); nil shows the
    /// screen of `place`.
    var openTaskID: UUID? { taskPresentation?.taskID }

    @MainActor
    final class TaskPresentation {
        let id = UUID()
        let taskID: UUID
        var model: TaskPageModel?

        init(taskID: UUID, model: TaskPageModel?) {
            self.taskID = taskID
            self.model = model
        }
    }

    private(set) var taskPresentation: TaskPresentation?
    var selectedBoardTaskID: UUID?
    var selectedInboxID: UUID?
    private(set) var openInboxID: UUID?
    private(set) var selectedSeatID: UUID?
    private(set) var chatMessageID: UUID?
    private(set) var taskCommentID: UUID?
    /// Whether the Add task sheet is showing. The shell presents it.
    var isAddTaskPresented = false
    /// Whether Credentials should show its Add credential sheet.
    var isAddCredentialPresented = false
    /// Whether the board shows its Manage labels sheet.
    var isManagingLabels = false
    /// The task whose page was opened to change it; its page takes the
    /// request once. Not observed: taking it changes nothing on screen.
    @ObservationIgnored private var editRequest: UUID?

    @ObservationIgnored weak var boardViewport: NSClipView?
    @ObservationIgnored var returnOrigin: CGPoint?
    @ObservationIgnored private var returningToBoard = false
    @ObservationIgnored private var returnTask: TaskPresentation?

    /// A shortcut is a detour. Explicit project, task or view commands
    /// still start a new navigation and discard the previous return point.
    func shortcut(_ destination: Place) {
        guard destination != place else { return }
        let hasBoard = place == .board || returningToBoard
        let task = place == .board ? taskPresentation : returnTask
        let origin = place == .board ? boardViewport?.bounds.origin : returnOrigin
        show(destination)
        returnOrigin = origin
        if destination == .board { taskPresentation = task }
        else {
            returningToBoard = hasBoard
            returnTask = task
        }
    }

    /// Shows a tab's screen.
    func show(_ place: Place) {
        if self.place != .rules { rulesTab = .rules }
        returningToBoard = false
        returnTask = nil
        returnOrigin = nil
        boardViewport = nil
        self.place = place
        taskPresentation = nil
        openInboxID = nil
        selectedInboxID = nil
        selectedSeatID = nil
        chatMessageID = nil
        taskCommentID = nil
        editRequest = nil
        isAddCredentialPresented = false
        isManagingLabels = false
    }

    /// Opens the Board scoped to this project, or to All projects for nil.
    func selectProject(_ id: UUID?) {
        leaveSavedView()
        boardFilter.projectID = id
        selectListRow(nil)
        show(.board)
    }

    /// Opens the Board on this project with no agent filter, so a task just
    /// saved into it shows (the Imaginarium's See it on the board, FR-040).
    func showProjectAlone(_ id: UUID?) {
        boardFilter = BoardFilter(projectID: id)
        selectProject(id)
    }

    /// Opens a task's page, with a way back to the board (MA-9). `editing`
    /// asks the page to open the contract editor once it has read the task
    /// (Needs you's Change the task, HM-24, HM-49).
    func open(task id: UUID, editing: Bool = false, model: TaskPageModel? = nil) {
        show(.board)
        taskPresentation = TaskPresentation(taskID: id, model: model)
        selectedBoardTaskID = id
        editRequest = editing ? id : nil
    }

    func open(chatMessage id: UUID) {
        show(.chat)
        chatMessageID = id
    }

    func open(task id: UUID, commentID: UUID) {
        open(task: id)
        taskCommentID = commentID
    }

    func open(inboxItem id: UUID) {
        if place != .needsYou { show(.needsYou) }
        selectedInboxID = id
        openInboxID = id
    }

    func closeInboxItem() { openInboxID = nil }

    func open(seat id: UUID) {
        show(.agents)
        selectedSeatID = id
    }

    func clearSeatSelection(_ id: UUID) {
        if selectedSeatID == id { selectedSeatID = nil }
    }

    /// Whether the page of `id` was opened to change the task; true once.
    func takeEditRequest(for id: UUID) -> Bool {
        guard editRequest == id else { return false }
        editRequest = nil
        return true
    }

    /// Back to the board from a task's page.
    func closeTask() {
        taskPresentation = nil
        editRequest = nil
    }

    func presentAddTask() { isAddTaskPresented = true }

    func presentAddCredential() {
        show(.credentials)
        isAddCredentialPresented = true
    }

    /// After Add task saved: the sheet closes and the board shows.
    func finishAddTask() {
        isAddTaskPresented = false
        show(.board)
    }
}

/// What every screen of the content area needs, in the SwiftUI environment:
///
///     @Environment(ScreenContext.self) private var context
///
/// The shell builds each screen with no arguments and gives it its
/// context this way, so a screen's own files never need
/// the shell to change. A screen builds its view model from `owner` when it
/// appears, tells `feed` where each of its reads stood (`noteRead`), reads
/// again when `feed` reports events, and uses `navigator` to open a task or
/// come back to the board.
///
/// `owner` already returns the app to the sign-in screen when any call of it
/// answers 401 (MA-6): a view model still sees the error and shows its own
/// signed-out state, and does nothing more about it.
@MainActor
@Observable
final class ScreenContext {
    let owner: any OwnerAPI
    let feed: EventFeed
    let health: HealthLineModel
    let navigator: Navigator
    let runtime: any AppRuntime
    let interactions: InteractionSharing?

    /// Both screens can show a sign-in field inline, outside a sheet.
    /// The toolbar and the recorder must agree whenever that state changes.
    var allowsInteractionSharing: Bool {
        switch navigator.place {
        case .needsYou, .agents:
            return needsYou.signInCodeWaiting.isEmpty
        default:
            return navigator.place.allowsInteractionSharing
        }
    }

    /// The signed-in session's gate, which the clients below are bound to.
    let gate: SessionGate?
    let subscriptionService: any SubscriptionServiceClient
    let hosting: (any HostingAPI)?
    let board: BoardModel
    let workspaceLabels: WorkspaceLabelsModel
    let savedViews: SavedViewsModel
    @ObservationIgnored private var selectedTaskPage: TaskPageModel?
    @ObservationIgnored lazy var chat = ChatModel(api: owner)
    @ObservationIgnored lazy var needsYou = NeedsYouModel(
        api: owner, noteRead: { [feed] in feed.noteRead(asOfSeq: $0) },
        openTask: { [navigator] task, editing in navigator.open(task: task, editing: editing) },
        openAgents: { [navigator] in navigator.show(.agents) },
        localRows: { [subscription] in subscription.needsYouRows },
        saveLocalNote: { [subscription] in try subscription.saveNote(for: $0, previousCount: $1, text: $2) },
        openPaymentUpdate: { [weak self] in Task { await self?.updateSubscriptionPaymentMethod() } },
        openSubscription: { [navigator] in navigator.show(.subscription) },
        helper: runtime.helper)
    /// Counts the open Needs you items and announces each new one (HM-29).
    let inbox: InboxWatcher
    /// First-run setup: the assistant, the checklist, or neither (docs/onboarding/PRD.md).
    let setup: SetupModel
    /// Leverage's own subscription on this Mac: the account row's second
    /// line and the Subscription item of Needs you (FR-001, FR-017, FR-023).
    let subscription: SubscriptionModel
    /// The Subscription page and its sheets, kept while the window is, so a
    /// Checkout in the browser is still waited for on another tab (FR-010).
    let subscriptionPage: SubscriptionPageModel
    /// The server's agent management switch, and the plan's agents count sent
    /// while it is on (FR-207).
    let agentManagement: AgentManagementSwitch
    /// The token Adds whose checks have not ended, which every Add token
    /// pop-up counts toward the plan's API tokens, one at a time (FR-193).
    let tokenAdds = UnfinishedTokenAdds()
    private(set) var paneProjects: [Project] = []
    private(set) var ownerEmail: String?
    @ObservationIgnored private var isReadingOwnerIdentity = false
    private(set) var projectListFailure: ShellCopy?

    init(
        owner: any OwnerAPI, feed: EventFeed, health: HealthLineModel, navigator: Navigator = Navigator(),
        runtime: any AppRuntime, openURL: @escaping @MainActor (URL) -> Bool = { NSWorkspace.shared.open($0) },
        subscriptionAccount: UUID? = nil, sessionIsCurrent: @escaping @MainActor () -> Bool = { true },
        onSubscriptionSignedOut: @escaping @MainActor () -> Void = {}, gate: SessionGate? = nil
    ) {
        self.owner = owner
        self.feed = feed
        self.health = health
        self.navigator = navigator
        self.runtime = runtime
        // The session's own billing and hosting calls start only while its
        // gate is open, as its owner commands do (`SessionGate`).
        self.gate = gate
        #if LEVERAGE_GUEST_REHEARSAL
        self.interactions = nil
        #else
        if let account = subscriptionAccount, let gate, let sessions = runtime.hostedAccount?.openSession {
            self.interactions = InteractionSharing(account: account, parent: gate, uploadImage: { jpeg, sha256, consent in
                await HostedInteractionClient(sessions: sessions, gate: consent).uploadImage(jpeg, sha256: sha256)
            }) { data, consent in
                await HostedInteractionClient(sessions: sessions, gate: consent).upload(data)
            }
        } else {
            self.interactions = nil
        }
        #endif
        self.subscriptionService = gate.map { runtime.subscriptionService.sending(while: $0) } ?? runtime.subscriptionService
        self.hosting = gate.flatMap { gate in runtime.hosting.map { $0.sending(while: gate) } } ?? runtime.hosting
        self.board = BoardModel(api: owner, noteRead: { [feed] in feed.noteRead(asOfSeq: $0) })
        self.workspaceLabels = WorkspaceLabelsModel(api: owner)
        self.savedViews = SavedViewsModel(api: owner)
        self.inbox = InboxWatcher(
            owner: owner, notifier: runtime.notifier, cursor: runtime.inboxCursor,
            select: { [navigator] in navigator.show(.needsYou) })
        self.setup = SetupModel(
            api: owner, store: runtime.setupProgress, noteRead: { [feed] in feed.noteRead(asOfSeq: $0) })
        self.subscription = SubscriptionModel(
            store: runtime.subscriptionStore, plansStore: runtime.subscriptionPlansStore,
            service: subscriptionService, notifier: runtime.notifier, account: subscriptionAccount,
            sessionIsCurrent: sessionIsCurrent, onSignedOut: onSubscriptionSignedOut)
        self.subscriptionPage = SubscriptionPageModel(
            subscription: subscription, service: subscriptionService, openURL: openURL)
        let management = AgentManagementSwitch(api: owner, entitlements: { [subscription] in subscription.knownEntitlements })
        self.agentManagement = management
        subscription.onEntitlementsChanged = { Task { await management.planRead() } }
    }

    /// A shown page and its menu share a model and its command state. A
    /// menu opened on the Board owns the model of its selected card.
    func taskPageModel(for id: UUID) -> TaskPageModel {
        if let presentation = navigator.taskPresentation, presentation.taskID == id {
            return taskPageModel(for: presentation)
        }
        if let selectedTaskPage, selectedTaskPage.taskID == id { return selectedTaskPage }
        let page = makeTaskPageModel(for: id)
        selectedTaskPage = page
        return page
    }

    func taskPageModel(for presentation: Navigator.TaskPresentation) -> TaskPageModel {
        if let model = presentation.model {
            if selectedTaskPage === model { selectedTaskPage = nil }
            return model
        }
        let editing = presentation === navigator.taskPresentation && navigator.takeEditRequest(for: presentation.taskID)
        let model: TaskPageModel
        if !editing, let selectedTaskPage, selectedTaskPage.taskID == presentation.taskID {
            model = selectedTaskPage
        } else {
            model = makeTaskPageModel(for: presentation.taskID, editing: editing)
        }
        selectedTaskPage = nil
        presentation.model = model
        return model
    }

    private func makeTaskPageModel(for id: UUID, editing: Bool = false) -> TaskPageModel {
        TaskPageModel(
            taskID: id, api: owner, noteRead: { [feed] in feed.noteRead(asOfSeq: $0) }, editOnOpen: editing,
            hosting: hosting, copy: { Pasteboard.copy($0) }, openURL: { NSWorkspace.shared.open($0) })
    }

    func openTaskPage(_ page: TaskPageModel) {
        guard navigator.taskPresentation?.model !== page else { return }
        if selectedTaskPage === page { selectedTaskPage = nil }
        navigator.open(task: page.taskID, model: page)
    }

    func clearDelegateFromBoard(taskID: UUID) async -> ShellCopy? {
        let page = taskPageModel(for: taskID)
        await page.loadIfNeeded()
        guard page.allows(.clearDelegate) else {
            if case .failed(let failure) = page.state { return failure }
            return nil
        }
        await page.perform(.clearDelegate)
        await board.load()
        return page.actionFailure
    }

    /// A task page can be opened from search even when its card is filtered out.
    var focusedTaskID: UUID? {
        guard navigator.place == .board else { return nil }
        if let id = navigator.openTaskID { return id }
        guard let id = navigator.selectedBoardTaskID,
              boardTaskIDs.contains(id) else { return nil }
        return id
    }

    var activeSavedView: ViewWithCount? {
        guard let id = navigator.savedViewID else { return nil }
        return savedViews.selected?.view.id == id ? savedViews.selected?.view : savedViews.views.first { $0.id == id }
    }

    var activeSavedRead: ViewTasks? {
        guard let read = savedViews.selected, read.view.id == navigator.savedViewID else { return nil }
        return read
    }

    var boardLanes: [LaneContent] {
        if navigator.savedViewID == nil { return board.lanes(matching: navigator.boardFilter) }
        return board.lanes(cards: activeSavedRead.map(board.cards) ?? [],
                           includingCancelled: activeSavedView?.view.filters.states.contains(.cancelled) == true)
    }

    var boardListGroups: [BoardListGroup] {
        let cards = if navigator.savedViewID == nil { board.matchingCards(navigator.boardFilter) }
        else { activeSavedRead.map(board.cards) ?? [] }
        return BoardListGroup.make(cards: cards, grouping: navigator.boardGrouping,
                                   sorting: navigator.boardSorting, projects: paneProjects)
    }

    private var boardTaskIDs: [UUID] {
        if navigator.boardLayout == .list { return boardListGroups.flatMap(\.rows).map(\.id.task) }
        return boardLanes.flatMap(\.cards).map(\.id)
    }

    func watchSavedViews() async {
        let subscription = feed.subscribe { [weak self] events in
            guard events.contains(where: { [.labelCreated, .labelChanged, .labelRemoved].contains($0.type) }) else { return }
            Task { await self?.workspaceLabels.load() }
        }
        defer { subscription.cancel() }
        await savedViews.watch(feed: feed)
    }

    /// The Needs you tab's count: the server's open items and the app's own.
    var needsYouCount: Int { inbox.openCount + subscription.needsYouRows.count }

    /// The Subscription item's Update payment method (FR-018): opens Stripe's
    /// page for the payment method. When it cannot, the Subscription page
    /// opens and says why.
    func updateSubscriptionPaymentMethod() async {
        if await !subscriptionPage.updatePaymentMethod() { navigator.show(.subscription) }
    }

    /// Loads the email for this session without delaying the workspace.
    /// Opening the account menu can retry a failed read.
    func loadOwnerIdentity() async {
        guard ownerEmail == nil, !isReadingOwnerIdentity else { return }
        isReadingOwnerIdentity = true
        defer { isReadingOwnerIdentity = false }

        guard let identity = try? await owner.ownerIdentity(), !Task.isCancelled else { return }
        ownerEmail = identity.emailAddress
    }

    /// Reads where setup stands, then again on every batch of events, until
    /// the task is cancelled. The shell runs it while the owner is signed in.
    func watchSetup() async {
        setup.attach(to: feed)
        defer { setup.detach() }
        await setup.load()
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(3600)) } catch { return }
        }
    }

    /// Asks for permission to notify, then watches the inbox until the task
    /// is cancelled. The shell runs it while the owner is signed in.
    func startInbox() async {
        inbox.attach(to: feed)
        defer { inbox.detach() }
        await inbox.run()
    }

    /// Reads the pane's projects and Add task's work references while signed in.
    func watchProjects() async {
        let (updates, request) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let subscription = feed.subscribe { events in
            if events.contains(where: {
                switch $0.type {
                case .projectCreated, .taskCreated, .taskChanged, .taskContractChanged, .taskSubmitted, .contentDeleted:
                    true
                default: false
                }
            }) {
                request.yield()
            }
        }
        defer {
            subscription.cancel()
            request.finish()
        }

        // The project list has no log position. If no screen has started
        // the feed, seed it with a position read before the project list.
        if feed.connection == .idle, let position = try? await owner.seats().asOfSeq, !Task.isCancelled {
            feed.noteRead(asOfSeq: position)
        }
        request.yield()
        for await _ in updates {
            do {
                let list = try await owner.listProjects()
                try Task.checkCancellation()
                paneProjects = list.projects
                projectListFailure = nil
            } catch {
                if Task.isCancelled { return }
                projectListFailure = ShellCopy.sentence(for: error)
            }
        }
    }
}
