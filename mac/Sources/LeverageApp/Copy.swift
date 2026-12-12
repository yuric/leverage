/// Every sentence the owner reads in the app is a case of one copy catalog:
/// an enum conforming to `OwnerFacingCopy`. `CopyCatalogs.all` lists every
/// catalog, so a test can check every sentence against the PRD's
/// plain-language rule.
protocol OwnerFacingCopy: CaseIterable, Sendable {
    /// The sentence as the owner reads it.
    var text: String { get }
}

extension OwnerFacingCopy {
    /// Every sentence of this catalog.
    static var allTexts: [String] { allCases.map(\.text) }
}

enum CopyCatalogs {
    /// Every copy catalog of the app, one per screen folder.
    static let all: [any OwnerFacingCopy.Type] = [
        ShellCopy.self,
        CommandMenuCopy.self,
        SignInCopy.self,
        BoardCopy.self, BoardListCopy.self, WorkspaceLabelCopy.self, SavedViewsCopy.self,
        AddTaskCopy.self,
        TaskPageCopy.self,
        RunTranscriptCopy.self,
        AgentsCopy.self,
        CredentialsCopy.self,
        AddTokenCopy.self,
        NeedsYouCopy.self,
        ChatCopy.self,
        HandoffCopy.self,
        ImaginariumCopy.self,
        RulesCopy.self,
        AppearanceSettingsCopy.self,
        ThemeProblem.self,
        AccountSettingsCopy.self,
        AppVersionCopy.self,
        DecidedCopy.self,
        ActivityCopy.self,
        ProjectsCopy.self,
        WorkspaceSettingsCopy.self,
        SetupAssistantCopy.self,
        SetupChecklistCopy.self,
        SubscriptionCopy.self,
        ExportCopy.self,
        BetaImportCopy.self,
        LiveAppCopy.self,
        AnalyticsCopy.self,
    ]
}
