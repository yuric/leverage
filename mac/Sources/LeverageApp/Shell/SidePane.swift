import LeverageKit
import SwiftUI

/// The floating left pane: tabs, project filters, setup's progress while the
/// checklist shows, the health line, and the account menu.
struct SidePane: View {
    let context: ScreenContext
    let settingsAreOpen: Bool
    let signOut: @MainActor () async -> Void
    @State private var projectListAttempt = 0
    @Environment(AppModel.self) private var app: AppModel?
    @State private var updateNotice: ShellCopy?
    /// Set when the notice says why Update App cannot install and offers the download.
    @State private var updateOffersDownload = false
    @State private var openingUpdate = false
    @State private var editingView: ViewEditorDraft?
    @State private var removingView: ViewWithCount?

    var body: some View {
        GeometryReader { geometry in
            VStack(alignment: .leading, spacing: 14) {
                if geometry.size.height >= Self.fixedNavigationMinimumHeight {
                    VStack(alignment: .leading, spacing: 14) {
                        navigationHeader()
                        ScrollView { viewAndProjectRows() }
                            .frame(maxHeight: .infinity, alignment: .top)
                    }
                } else {
                    ScrollView { navigation() }
                }

                if SetupProgressPill.shows(context.setup) {
                    SetupProgressPill(doneCount: context.setup.facts.doneCount) {
                        SetupProgressPill.open(context.navigator)
                    }
                    .padding(.horizontal, 6)
                }

                VStack(alignment: .leading, spacing: 8) {
                    HealthLineView(model: context.health)
                        .padding(.horizontal, 6)
                    Divider().padding(.horizontal, 6)
                    if let app, let update = app.availableUpdate {
                        UpdateAppButton(release: update.tag) {
                            guard !openingUpdate else { return }
                            openingUpdate = true
                            Task {
                                defer { openingUpdate = false }
                                switch await app.activateUpdate(update) {
                                case .failed: updateNotice = .updateOpenFailed
                                case .bundleChangedOnDisk: updateNotice = .updateBundleChanged
                                case .unavailable: updateNotice = .updateNoLongerAvailable
                                case .busy: updateNotice = .updateBusy
                                case .browserFallback(let reason):
                                    updateOffersDownload = true
                                    updateNotice = reason.notice
                                case .started: break
                                }
                            }
                        }
                        .id(update.buildID)
                        .disabled(openingUpdate)
                        .padding(.horizontal, 6)
                    }
                    AccountMenu(context: context, settingsAreOpen: settingsAreOpen, signOut: signOut)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 12)
        }
        .frame(width: Tokens.sidePaneWidth)
        .frame(maxHeight: .infinity, alignment: .top)
        .glass(.nav, radius: Tokens.Radius.window - Tokens.Spacing.window)
        .alert(ShellCopy.updateApp.text, isPresented: Binding(
            get: { updateNotice != nil }, set: { if !$0 { updateNotice = nil; updateOffersDownload = false } }
        )) {
            if updateOffersDownload {
                Button(ShellCopy.updateOpenDownload.text) {
                    updateOffersDownload = false
                    if app?.openVerifiedDownload() == false { Task { updateNotice = .updateOpenFailed } }
                }
                Button(ShellCopy.updateCancel.text, role: .cancel) { updateOffersDownload = false }
            }
        } message: {
            if let updateNotice { Text(updateNotice.text) }
        }
        .task { await context.health.run() }
        .task { await context.loadOwnerIdentity() }
        .task { await context.subscription.watch() }
        .task(id: projectListAttempt) { await context.watchProjects() }
        .task { await context.watchSavedViews() }
        .sheet(item: $editingView) { draft in
            SavedViewEditor(draft: draft, projects: context.paneProjects, agents: context.board.agents,
                            labels: context.workspaceLabels, model: context.savedViews,
                            openSavedView: context.navigator.selectSavedView, dismiss: { editingView = nil })
                .task { if context.board.agents.isEmpty { await context.board.load() } }
        }
        .confirmationDialog(SavedViewsCopy.removeQuestion.filled(["view": removingView?.view.name ?? ""]),
                            isPresented: Binding(get: { removingView != nil }, set: { if !$0 { removingView = nil } }),
                            titleVisibility: .visible, presenting: removingView) { row in
            Button(SavedViewsCopy.remove.text, role: .destructive) {
                Task {
                    if await context.savedViews.remove(row.id), context.navigator.savedViewID == row.id {
                        context.navigator.selectBoard()
                    }
                }
            }
        }
    }

    /// This leaves room for the brand, nine tab rows, the Projects heading and
    /// two project rows, plus the roughly 180-point setup and account footer.
    private static let fixedNavigationMinimumHeight: CGFloat = 720

    private func navigationHeader() -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                AppIconView(size: 24)
                Text(ShellCopy.appName.text)
                    .font(.system(size: Tokens.FontSize.head, weight: .bold))
            }
            .padding(.horizontal, 6)

            VStack(spacing: 2) {
                ForEach(Self.tabs, id: \.place) { entry in
                    row(
                        entry.copy.text, symbol: entry.symbol, selected: context.navigator.place == entry.place
                            && (entry.place != .board || context.navigator.savedViewID == nil),
                        badge: entry.place == .needsYou ? Self.badge(for: context.needsYouCount) : nil,
                        rainbowOutline: entry.place == .imaginarium
                    ) {
                        if entry.place == .board { context.navigator.selectBoard() }
                        else { context.navigator.show(entry.place) }
                    }
                    .spotlightAnchor(Self.spotlightTarget(for: entry.place))
                }
            }

        }
    }

    private func navigation() -> some View {
        VStack(alignment: .leading, spacing: 14) {
            navigationHeader()
            viewAndProjectRows()
        }
    }

    private func viewAndProjectRows() -> some View {
        VStack(alignment: .leading, spacing: 14) {
            views
            projects
        }
    }

    private var views: some View {
        let model = context.savedViews
        return VStack(alignment: .leading, spacing: 4) {
            Text(SavedViewsCopy.views.text)
                .font(.system(size: Tokens.FontSize.small, weight: .semibold))
                .foregroundStyle(Tokens.Palette.text2)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 8)
            ForEach(model.views) { view in
                row(view.view.name, symbol: "line.3.horizontal.decrease.circle",
                    selected: context.navigator.place == .board && context.navigator.savedViewID == view.id,
                    badge: String(view.count)) { context.navigator.selectSavedView(view.id) }
                    .contextMenu {
                        Button(SavedViewsCopy.editView.text) { editingView = ViewEditorDraft(view: view.view) }
                        Button(SavedViewsCopy.moveUp.text) { Task { await model.move(view.id, by: -1) } }
                            .disabled(model.isBusy || !model.canMove(view.id, by: -1))
                        Button(SavedViewsCopy.moveDown.text) { Task { await model.move(view.id, by: 1) } }
                            .disabled(model.isBusy || !model.canMove(view.id, by: 1))
                        Button(SavedViewsCopy.remove.text, role: .destructive) { removingView = view }
                            .disabled(model.isBusy)
                    }
            }
            if let failure = model.writeFailure ?? model.listFailure {
                Text(failure.text).font(.caption).foregroundStyle(Tokens.Tone.stop.foreground).padding(.horizontal, 8)
                Button(ShellCopy.tryAgain.text) { Task { await model.refresh() } }.buttonStyle(.link)
            }
        }
    }

    /// One tab of the pane.
    struct Tab: Equatable {
        let place: Navigator.Place
        let copy: ShellCopy
        let symbol: String
    }

    /// The tabs, top to bottom.
    static let tabs: [Tab] = [
        Tab(place: .board, copy: .tabBoard, symbol: "square.grid.3x1.below.line.grid.1x2"),
        Tab(place: .needsYou, copy: .tabNeedsYou, symbol: "bell"),
        Tab(place: .chat, copy: .tabChat, symbol: "bubble.left.and.bubble.right"),
        Tab(place: .decided, copy: .tabDecided, symbol: "checkmark.circle"),
        Tab(place: .activity, copy: .tabActivity, symbol: "clock"),
        Tab(place: .agents, copy: .tabAgents, symbol: "person.2"),
        Tab(place: .credentials, copy: .tabCredentials, symbol: "key"),
        Tab(place: .handoff, copy: .tabHandoff, symbol: "arrow.triangle.swap"),
        Tab(place: .imaginarium, copy: .tabImaginarium, symbol: "sparkles"),
        Tab(place: .rules, copy: .tabRules, symbol: "checklist"),
    ]

    /// The tab the setup spotlight can light, if any.
    static func spotlightTarget(for place: Navigator.Place) -> SpotlightTarget? {
        switch place {
        case .credentials: .credentialsTab
        case .agents: .agentsTab
        default: nil
        }
    }

    /// The count on the Needs you tab; nil when nothing is open.
    static func badge(for count: Int) -> String? { count > 0 ? String(count) : nil }

    private var projects: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(ShellCopy.projects.text)
                    .foregroundStyle(Tokens.Palette.text2)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button(ShellCopy.manageProjects.text) { context.navigator.show(.projects) }
                    .buttonStyle(.link)
                    .accessibilityLabel(ShellCopy.manageProjectsAccessibility.text)
            }
            .font(.system(size: Tokens.FontSize.small, weight: .semibold))
            .padding(.horizontal, 8)

            if let failure = context.projectListFailure {
                VStack(alignment: .leading, spacing: 4) {
                    Text(failure.text).foregroundStyle(Tokens.Tone.stop.foreground)
                    Button(ShellCopy.tryAgain.text) { projectListAttempt += 1 }.buttonStyle(.link)
                }
                .font(.system(size: Tokens.FontSize.small))
                .padding(.horizontal, 8)
            }

            projectRows
        }
    }

    private var projectRows: some View {
        LazyVStack(spacing: 2) {
            projectRow(ShellCopy.allProjects.text, id: nil, symbol: "square.grid.2x2")
            ForEach(Self.orderedProjects(context.paneProjects), id: \.id) { project in
                projectRow(
                    project.name.isEmpty ? ProjectsCopy.deletedProject.text : project.name,
                    id: project.id, symbol: "folder",
                    tint: project.imaginarium ? Tokens.Palette.imaginariumTint : nil)
            }
        }
    }

    /// The projects in the order the pane lists them: the Imaginarium project
    /// first, the rest in the order they came.
    static func orderedProjects(_ projects: [Project]) -> [Project] {
        projects.filter(\.imaginarium) + projects.filter { !$0.imaginarium }
    }

    private func projectRow(
        _ name: String, id: UUID?, symbol: String, tint: LinearGradient? = nil
    ) -> some View {
        row(name, symbol: symbol, selected: context.navigator.savedViewID == nil
            && context.navigator.boardFilter.projectID == id, tint: tint) {
            context.navigator.selectProject(id)
        }
    }

    private func row(
        _ title: String, symbol: String, selected: Bool, badge: String? = nil, tint: LinearGradient? = nil,
        rainbowOutline: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .frame(width: 16)
                Text(verbatim: title)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if let badge {
                    Text(verbatim: badge)
                        .font(.system(size: Tokens.FontSize.badge, weight: .bold))
                        .padding(.horizontal, 6)
                        .frame(minWidth: 18, minHeight: 18)
                        .foregroundStyle(Tokens.Tone.wait.foreground)
                        .background(Tokens.Tone.wait.background, in: Capsule())
                }
            }
            .font(.system(size: Tokens.FontSize.body, weight: selected ? .semibold : .medium))
            .padding(.horizontal, 8)
            .frame(minHeight: 32)
            .foregroundStyle(selected ? Tokens.Palette.tabOnForeground : Tokens.Palette.tabForeground)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: Tokens.Radius.control, style: .continuous)
                        .fill(Tokens.Palette.tabOnBackground)
                        .shadow(color: .black.opacity(0.12), radius: 4, y: 2)
                } else if let tint {
                    RoundedRectangle(cornerRadius: Tokens.Radius.control, style: .continuous)
                        .fill(tint)
                }
            }
            .overlay {
                if rainbowOutline {
                    RoundedRectangle(cornerRadius: Tokens.Radius.control)
                        .strokeBorder(Tokens.Palette.imaginariumOutline, lineWidth: 1.5)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A soft highlight passes once when a new release appears.
struct UpdateAppButton: View {
    let release: String
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var swept = false

    var body: some View {
        Button(action: action) {
            Label(ShellCopy.updateApp.text, systemImage: "arrow.down.circle")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(PrimaryButtonStyle())
        .overlay {
            GeometryReader { geometry in
                LinearGradient(colors: [.clear, .white.opacity(0.26), .clear],
                               startPoint: .leading, endPoint: .trailing)
                    .frame(width: 44)
                    .rotationEffect(.degrees(16))
                    .offset(x: reduceMotion ? geometry.size.width * 0.72 : (swept ? geometry.size.width + 12 : -56))
            }
            .clipShape(RoundedRectangle(cornerRadius: Tokens.Radius.control))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .task(id: reduceMotion) {
                if reduceMotion {
                    swept = false
                } else {
                    withAnimation(.easeInOut(duration: 1.1)) { swept = true }
                }
            }
        }
        .help(ShellCopy.updateAppVersion.filled(["release": release]))
        .accessibilityLabel(ShellCopy.updateAppVersion.filled(["release": release]))
    }
}

/// The dot and the sentence at the foot of the pane, with Try again once the
/// helper has given up.
struct HealthLineView: View {
    let model: HealthLineModel

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 8, height: 8)
                Text(model.sentence.text)
                    .font(.system(size: Tokens.FontSize.small))
                    .foregroundStyle(Tokens.Palette.text2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.offersTryAgain {
                Button(ShellCopy.tryAgain.text) {
                    Task { await model.tryAgain() }
                }
                .font(.system(size: Tokens.FontSize.small, weight: .semibold))
                .buttonStyle(.link)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var dotColor: Color {
        switch model.tone {
        case .neutral: Tokens.Palette.field
        case .good: Tokens.Palette.ok
        case .warning: Tokens.Tone.wait.foreground
        case .bad: Tokens.Tone.stop.foreground
        }
    }
}
