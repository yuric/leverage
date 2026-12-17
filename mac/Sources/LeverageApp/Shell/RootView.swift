import LeverageKit
import MacInteractionKit
import SwiftUI

/// The window's whole content: the start-up screens, the sign-in screen, or
/// the app itself, by the model's phase.
struct RootView: View {
    let model: AppModel
    var settingsAreOpen = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            Backdrop().ignoresSafeArea()
            switch model.phase {
            case .releaseBlocked(let decision):
                ReleaseBlockedView(model: model, decision: decision)
            case .starting, .dockerMissing, .dockerStarting, .dockerNotStarting, .imageMissing, .serverFailed,
                .servicesUnavailable, .databasePasswordsMissing, .cannotReachServer, .newerWorkspaceSchema:
                StartupView(model: model)
            case .createSignIn, .signIn:
                if let signIn = model.signIn {
                    SignInView(model: signIn)
                }
            case .ready:
                if let context = model.screens {
                    VStack(spacing: 0) {
                        if let deadline = model.offlineDeadline {
                            Text(SignInCopy.offlineStatus(until: deadline))
                                .font(.callout)
                                .padding(6)
                        }
                        AppShell(context: context, settingsAreOpen: settingsAreOpen, signOut: { await model.signOut() })
                            .environment(model)
                            .task(id: scenePhase) {
                                if scenePhase == .active { await model.watchSourceUpdates() }
                            }
                    }
                }
            }
        }
        .frame(minWidth: Tokens.minimumWindowWidth, minHeight: Tokens.minimumWindowHeight)
        .foregroundStyle(Tokens.Palette.text)
    }
}

/// The signed-in window. On a new installation it is the setup assistant,
/// with no side pane (docs/onboarding/PRD.md). Otherwise it is the app: the
/// floating side pane, the toolbar, and the screen the owner is on, with
/// the Add task sheet over it, and the setup spotlight while the checklist shows.
struct AppShell: View {
    @Environment(\.themeLayout) private var layout
    let context: ScreenContext
    let settingsAreOpen: Bool
    let signOut: @MainActor () async -> Void

    var body: some View {
        @Bindable var navigator = context.navigator
        return CommandMenuHost(context: context) {
            switch context.setup.presentation {
            case .undecided:
                // Nothing until the first read says which it is, so the app
                // never shows for a moment before the assistant.
                Color.clear
            case .assistant:
                SetupAssistantView()
            case .checklist, .none:
                GeometryReader { bounds in
                    let style = layout.navigation.flatMap { FloatingNavigation.fits($0, in: bounds.size) ? $0 : nil }
                    app(style)
                        .recordInteractions(
                            context.interactions?.recorder, section: navigator.interactionSection,
                            enabled: context.interactions?.enabled == true,
                            movement: context.interactions?.movement == true,
                            paused: !context.allowsInteractionSharing)
                }
            }
        }
        .spotlightSheet(isPresented: $navigator.isAddTaskPresented) {
            AddTaskSheet().environment(context)
        }
        .environment(context)
        .task { await context.watchSetup() }
        .task { await context.startInbox() }
    }

    private func app(_ navigation: ThemeLayout.Navigation?) -> some View {
        HStack(alignment: .top, spacing: Tokens.Spacing.window) {
            SidePane(context: context, settingsAreOpen: settingsAreOpen, signOut: signOut)
            VStack(spacing: 0) {
                Toolbar(context: context)
                HStack(spacing: 0) {
                    content
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .padding(.leading, 16)
                        .padding(.trailing, 10)
                        .padding(.bottom, navigation == .bar ? 0 : 20)
                    if navigation == .rail { FloatingNavigation(context: context, style: .rail) }
                }
                if navigation == .bar { FloatingNavigation(context: context, style: .bar) }
            }
        }
        .padding(Tokens.Spacing.window)
        .overlayPreferenceValue(SpotlightAnchorKey.self) { anchors in
            SpotlightLayer(setup: context.setup, navigator: context.navigator, anchors: anchors)
        }
    }

    @ViewBuilder
    private var content: some View {
        switch context.navigator.place {
        case .board:
            if context.navigator.openTaskID != nil {
                TaskPageView()
            } else {
                BoardView()
            }
        case .needsYou: NeedsYouView()
        case .chat: unlessLocked(.chat) { ChatView() }
        case .decided: DecidedView()
        case .activity: ActivityView()
        case .agents: RosterView()
        case .credentials: CredentialsView()
        case .handoff: HandoffView()
        case .imaginarium: unlessLocked(.imaginarium) { ImaginariumView() }
        case .rules:
            @Bindable var navigator = context.navigator
            TabView(selection: $navigator.rulesTab) {
                RulesView().tabItem { Text(RulesCopy.title.text) }.tag(Navigator.RulesTab.rules)
                WorkspaceSettingsView().tabItem { Text(WorkspaceSettingsCopy.title.text) }
                    .tag(Navigator.RulesTab.workspaceSettings)
                unlessLocked(.analytics) { AnalyticsView() }.tabItem { Text(AnalyticsCopy.title.text) }
                    .tag(Navigator.RulesTab.analytics)
            }
        case .projects: ProjectsView()
        case .subscription: SubscriptionView()
        }
    }

    /// The feature's screen, or the locked panel while the owner's plan does
    /// not include it (FR-195). The tab stays where it is, and the command
    /// menu, which opens tabs through the navigator, gets the same panel.
    @ViewBuilder
    private func unlessLocked(_ feature: PlanFeature, @ViewBuilder content: () -> some View) -> some View {
        if context.subscription.entitlements.isEnabled(feature) {
            content()
        } else {
            LockedFeatureView(feature: feature)
        }
    }
}
