import AppKit
import Foundation
import LeverageKit
import Observation

/// The Add credential pop-up (MA-17, IN-23, IN-24, CR-9, CR-13): step 1
/// picks a provider, and step 2 names and checks a login or API token.
/// A failed check stays in the pop-up with one line and a Retry. A login
/// with a missing tool also shows what Leverage can install (PV-5).
///
/// Login Retry replaces the attempt with a fresh credential id. An
/// unanswered Add keeps its key. Token Retry retains the credential id.
///
/// A token whose provider has models in the catalog also carries the model
/// it runs and its per-run spend ceiling (FR-077, FR-082, ADR 0024 items 7
/// and 17). Both go in the Add request, which is what starts the token's
/// check, so the owner sets them in step 2 beside the token.
@MainActor
@Observable
final class AddCredentialModel {
    enum Step: Equatable, Sendable {
        case pickProvider
        case nameIt
        case checking
        case done
    }

    /// One provider button of step 1.
    struct ProviderChoice: Identifiable, Equatable, Sendable {
        let provider: Provider
        let name: String
        let kind: CredentialKind
        /// A provider whose descriptor declares one sign-in per Mac (`single_login: true`) and that already has a login (MA-26, FR-064).
        let isAdded: Bool
        var id: Provider { provider }
        /// Why an added provider cannot be picked again, said where a
        /// second login would be added, for any provider whose descriptor
        /// declares one login per Mac (FR-064).
        var addedNote: String? {
            isAdded ? CredentialsCopy.addedOnePerMac.filled(["provider": name]) : nil
        }
    }

    /// One line of the check list.
    struct CheckLine: Identifiable, Equatable, Sendable {
        let check: HelperCheck
        let state: HelperCheckState
        let text: String
        var id: HelperCheck { check }
    }

    /// One model a token can run, with its price per million input and output tokens.
    struct TokenModelChoice: Identifiable, Equatable, Sendable {
        let id: String
        let label: String
    }

    /// The question a missing tool asks, or the plain sentence when Leverage cannot install it.
    struct InstallAsk: Equatable, Sendable {
        let text: String
        let canInstall: Bool
        let manual: ManualInstall?
    }

    enum ManualInstall: Equatable, Sendable {
        case command(String)
        /// The vendor's own script for a tool Leverage installs another
        /// way: it may do more than Install does, and the sheet says so.
        case vendorScript(String)
        case archive(URL, program: String, executable: String)

        init?(installer: Installer, executable: String) {
            switch installer.kind {
            case .script(let shell):
                guard installer.permits(installer.url) else { return nil }
                let interpreter = Self.shellWord(URL(fileURLWithPath: shell).lastPathComponent)
                let url = Self.shellWord(installer.url.absoluteString)
                self = .command("curl -fsSL \(url) | \(interpreter)")
            case .binary(_, _, _, let script):
                // By hand the owner runs the vendor's own script, which the helper does not.
                guard installer.permits(script) else { return nil }
                self = .vendorScript("curl -fsSL \(Self.shellWord(script.absoluteString)) | bash")
            case .archive(let program):
                guard installer.permits(installer.url) else { return nil }
                self = .archive(installer.url, program: program, executable: executable)
            }
        }

        private static func shellWord(_ value: String) -> String {
            let safe = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789:/._-~"
            if value.allSatisfy({ safe.contains($0) }) { return value }
            return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }

        var text: String {
            switch self {
            case .command(let command), .vendorScript(let command): command
            case .archive(let url, _, _): url.absoluteString
            }
        }

        var copyLabel: CredentialsCopy {
            switch self {
            case .command, .vendorScript: .copyCommand
            case .archive: .copyLink
            }
        }

        var instructions: String {
            switch self {
            case .command: CredentialsCopy.manualCommand.text
            case .vendorScript: CredentialsCopy.manualVendorScript.text
            case .archive(_, let program, let executable):
                CredentialsCopy.manualArchive.filled(["program": program, "executable": executable])
            }
        }

        @MainActor
        @discardableResult
        func copy(to board: NSPasteboard = .general) -> Bool {
            Pasteboard.copy(text, to: board)
        }
    }

    private(set) var step: Step = .pickProvider
    private(set) var providers: [ProviderChoice] = []
    private(set) var selection: ProviderChoice?
    var provider: Provider? { selection?.provider }
    var isToken: Bool { selection?.kind == .apiToken }
    /// Reminder shown on step 2 (and while waiting for browser sign-in) when
    /// adding a 2nd+ login of a provider that already has a connected or other
    /// unfinished login, so the owner switches browser accounts before
    /// completing OAuth. Excludes the login currently being resumed or retried.
    var additionalLoginHint: String? {
        guard let selection, selection.kind == .login else { return nil }
        let selfIDs = Set([credentialID, currentLoginID, retryLoginID].compactMap { $0 })
        let hasOther = existingConnectedLogins.contains(selection.provider)
            || existingPendingLogins.contains { $0.provider == selection.provider && !selfIDs.contains($0.id) }
        guard hasOther else { return nil }
        return CredentialsCopy.switchBrowserAccount.filled(["provider": selection.name])
    }
    /// Kept for Retry and cleared on Back, Cancel, or a pass.
    var token = ""
    var name = "" {
        didSet { if name != oldValue { nameLine = nil } }
    }
    private(set) var nameLine: String?
    /// The token's provider's priced models that support tools; empty for a
    /// login, or for a provider the catalog lists none for.
    private(set) var tokenModels: [TokenModelChoice] = []
    /// The model the token runs, one of `tokenModels`.
    var tokenModel = ""
    /// The per-run spend ceiling as typed, in US dollars.
    var ceiling = ""
    /// Pasted authorization code for terminal-interactive sign-in; cleared
    /// immediately on submit, completion, failure, cancel, or dismiss.
    var signInCodeInput = "" {
        didSet { if signInCodeInput != oldValue { signInCodeFailure = nil } }
    }
    private(set) var showsSignInCodeInput = false
    private(set) var isSubmittingSignInCode = false
    private(set) var signInCodeFailure: String?
    private(set) var checks: [CheckLine] = []
    private(set) var signInNote: String?
    private(set) var installAsk: InstallAsk?
    private(set) var isInstalling = false
    private var isCheckingInstallStatus = false
    private var installQueued = false
    private var offerInstallRetry = false
    private var installFinished = false
    private(set) var installFailure: String?
    /// The one line a failed try leaves, shown with Retry.
    private(set) var failure: String?
    /// Bounded, redacted diagnostic detail for failed post-sign-in checks.
    private(set) var failureDetail: String?
    private(set) var isWorking = false
    /// Why Add token refused one more API token: the plan's count is
    /// reached (FR-193). The pop-up shows it with See plans.
    private(set) var planRefusal: String?

    @ObservationIgnored private let api: any OwnerAPI
    @ObservationIgnored private let helper: any HelperSupervising
    @ObservationIgnored private(set) var credentialID: UUID
    @ObservationIgnored private let onAdded: @MainActor () -> Void
    @ObservationIgnored private let timing: FollowTiming
    private var added: Set<Provider> = []
    private var existingConnectedLogins: Set<Provider> = []
    private var existingPendingLogins: [(id: UUID, provider: Provider)] = []
    @ObservationIgnored private var addKey: IdempotencyKey?
    @ObservationIgnored private var addedRequest: AddCredentialRequest?
    @ObservationIgnored private var cancelled = false
    @ObservationIgnored private(set) var currentLoginID: UUID?
    @ObservationIgnored private var currentLoginCheck: UUID?
    private var followingAdoptedLogin = false
    @ObservationIgnored private var retryLoginID: UUID?
    @ObservationIgnored private var replacementID: UUID?
    @ObservationIgnored private var pendingTokenCheck: UUID?
    @ObservationIgnored private var installKey: IdempotencyKey?
    /// Retained after the app stops polling, until the helper reports an outcome.
    private var pendingInstall: UUID?
    @ObservationIgnored private var checkTask: Task<Void, Never>?
    @ObservationIgnored private var installTask: Task<Bool, Never>?

    @ObservationIgnored private let tables: ProviderTables
    @ObservationIgnored private let locale: Locale
    @ObservationIgnored private let catalogModels: @Sendable (Provider) -> [CatalogTokenModel]
    /// Reads the plans and the subscription again and answers what the plan
    /// allows; nothing is limited where no check is given.
    @ObservationIgnored private let planCheck: @MainActor () async -> PlanEntitlements?
    /// Whether the session this pop-up was opened in is still the app's;
    /// nothing is sent once it is not.
    @ObservationIgnored private let sessionIsCurrent: @MainActor @Sendable () -> Bool
    /// The token Adds this app started whose checks have not ended, shared
    /// by every pop-up, and the one-at-a-time count (FR-193).
    @ObservationIgnored private let tokenAdds: UnfinishedTokenAdds

    /// The ceiling Add offers (ADR 0024 item 17).
    static let offeredCeiling: Decimal = 2

    init(
        api: any OwnerAPI, credentialID: UUID = UUID(), onAdded: @escaping @MainActor () -> Void,
        timing: FollowTiming = .normal, helper: any HelperSupervising, tables: ProviderTables = .generated,
        locale: Locale = .current,
        tokenModels: @escaping @Sendable (Provider) -> [CatalogTokenModel] = {
            ModelCatalog.tokenEntry(for: $0)?.models ?? []
        },
        planCheck: @escaping @MainActor () async -> PlanEntitlements? = { .unlimited },
        sessionIsCurrent: @escaping @MainActor @Sendable () -> Bool = { true },
        tokenAdds: UnfinishedTokenAdds? = nil
    ) {
        self.api = api
        self.planCheck = planCheck
        self.sessionIsCurrent = sessionIsCurrent
        self.tokenAdds = tokenAdds ?? UnfinishedTokenAdds()
        self.tables = tables
        self.locale = locale
        self.catalogModels = tokenModels
        self.helper = helper
        self.credentialID = credentialID
        self.onAdded = onAdded
        self.timing = timing
        rebuildProviders()
    }

    // MARK: step 1

    /// Reads the logins already added, to mark the providers that can have only one.
    func load() async {
        do {
            let list = try await api.credentials()
            added = Set(list.credentials.map(\.credential.provider))
            existingConnectedLogins = Set(
                list.credentials.filter { $0.credential.kind == .login }.map(\.credential.provider)
            )
            existingPendingLogins = list.pendingLogins.map { ($0.id, $0.provider) }
            rebuildProviders()
        } catch is CancellationError {
            return
        } catch {
            failure = ShellCopy.sentence(for: error).text
        }
    }

    private func rebuildProviders() {
        providers = ProviderNames.logins.map {
            ProviderChoice(
                provider: $0, name: ProviderNames.name($0), kind: .login,
                // A provider whose descriptor sets `single_login: true` takes one login per workspace (CL-20, CL-21, FR-064).
                isAdded: tables.singleLogin($0) && added.contains($0))
        } + ProviderNames.tokens.map {
            ProviderChoice(provider: $0, name: ProviderNames.name($0), kind: .apiToken, isAdded: false)
        }
    }

    func pick(_ choice: Provider) {
        guard step == .pickProvider,
              let selected = providers.first(where: { $0.provider == choice }), !selected.isAdded else { return }
        if selection?.provider != selected.provider {
            pendingInstall = nil
            installKey = nil
            offerInstallRetry = false
        }
        selection = selected
        failure = nil
        failureDetail = nil
        planRefusal = nil
        resetChecks()
        offerTokenModels()
        step = .nameIt
    }

    /// The models a seat may run on the picked token: priced in the catalog
    /// and able to use tools (ADR 0024 item 14). The first is picked, and
    /// $2.00 is offered as the ceiling.
    private func offerTokenModels() {
        guard let selection, selection.kind == .apiToken else {
            tokenModels = []
            tokenModel = ""
            return
        }
        let price = { (amount: Decimal) in amount.formatted(.currency(code: "USD").locale(Locale(identifier: "en_US"))) }
        tokenModels = catalogModels(selection.provider).filter(\.supportsTools).map { model in
            TokenModelChoice(id: model.id, label: AddTokenCopy.modelPrice.filled([
                "model": model.id, "input": price(model.price.rates.input), "output": price(model.price.rates.output),
            ]))
        }
        tokenModel = tokenModels.first?.id ?? ""
        ceiling = SpendingAmount.fieldText(Self.offeredCeiling, locale: locale)
    }

    /// Whether step 2 asks for the token's model and ceiling.
    var offersTokenModel: Bool { isToken && !tokenModels.isEmpty }

    private var enteredCeiling: Decimal? {
        let typed = ceiling.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let amount = SpendingAmount.parse(typed, locale: locale), amount > 0 else { return nil }
        return amount
    }

    /// The line under the ceiling while it is not an amount more than 0.
    var ceilingLine: String? {
        offersTokenModel && enteredCeiling == nil ? AddTokenCopy.ceilingInvalid.text : nil
    }

    /// The ceiling as the request carries it: a decimal string with two places.
    private var ceilingValue: String? {
        enteredCeiling.map { SpendingAmount.fieldText($0, locale: Locale(identifier: "en_US_POSIX")) }
    }

    private var tokenSettingsAreValid: Bool {
        !offersTokenModel || (tokenModels.contains { $0.id == tokenModel } && enteredCeiling != nil)
    }

    func back() {
        guard step == .nameIt, !isWorking else { return }
        planRefusal = nil
        failureDetail = nil
        discardTokenInput()
        step = .pickProvider
    }

    // MARK: step 2 and the checks

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedToken: String { token.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedSignInCode: String { signInCodeInput.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var nameContainsToken: Bool { !trimmedToken.isEmpty && name.contains(trimmedToken) }
    private var canStartChecks: Bool { !isWorking && (step == .nameIt || canRetry) }

    /// Whether Submit can be pressed for a pasted authorization code.
    var canSubmitSignInCode: Bool {
        showsSignInCodeInput && !isSubmittingSignInCode
            && LocalHelperMessage.isValidSignInCode(trimmedSignInCode)
    }

    /// Whether Sign in (or Retry) can be pressed.
    var canSignIn: Bool {
        provider != nil && !isToken && !trimmedName.isEmpty && canStartChecks
    }

    var canResumeLogin: Bool { !isWorking && canRetry && !isToken && currentLoginCheck != nil }

    var canAddToken: Bool {
        isToken && !trimmedName.isEmpty && !trimmedToken.isEmpty && tokenSettingsAreValid && canStartChecks
    }

    /// A failed check can be retried. An adopted live login may also be explicitly replaced.
    var canRetry: Bool {
        guard step == .checking, !isInstalling, !isCheckingInstallStatus else { return false }
        if isWorking { return followingAdoptedLogin && currentLoginCheck != nil }
        return failure != nil && (!isToken || !trimmedToken.isEmpty)
    }

    var installNote: String? {
        if isCheckingInstallStatus { return CredentialsCopy.installCheckingStatus.text }
        guard let provider else { return nil }
        if isInstalling {
            return installQueued ? CredentialsCopy.installQueued.text
                : CredentialsCopy.installing.filled(["tool": ProviderNames.tool(provider)])
        }
        return installFinished ? CredentialsCopy.installRechecking.filled(["tool": ProviderNames.tool(provider)]) : nil
    }

    var installButton: CredentialsCopy {
        if pendingInstall != nil { return offerInstallRetry ? .installRetry : .installCheckStatus }
        return installFailure == nil ? .installButton : .installRetry
    }

    private func resetChecks() {
        guard let provider else { checks = []; return }
        if isToken {
            checks = [CheckLine(check: .tokenWorks, state: .waiting, text: AddTokenCopy.checkWorks.text)]
            // A token whose provider carries out work runs on opencode, which
            // is checked first, as a login's own tool is (ADR 0024).
            if tables.runsWork(provider) {
                let tool = ["tool": ProviderNames.tool(provider)]
                checks.insert(
                    CheckLine(check: .toolInstalled, state: .waiting, text: CredentialsCopy.checkInstalled.filled(tool)),
                    at: 0)
            }
        } else {
            let tool = ["tool": ProviderNames.tool(provider)]
            checks = [
                CheckLine(check: .toolInstalled, state: .waiting, text: CredentialsCopy.checkInstalled.filled(tool)),
                CheckLine(check: .signedIn, state: .waiting, text: CredentialsCopy.checkSignedIn.filled(tool)),
                CheckLine(check: .testPrompt, state: .waiting, text: CredentialsCopy.checkAnswers.filled(tool)),
            ]
        }
        signInNote = nil
        showsSignInCodeInput = false
        discardSignInCodeInput()
        installAsk = nil
        installFinished = false
        installFailure = nil
        failureDetail = nil
    }

    /// Sign in for a login: Add credential, then follow the helper's checks.
    /// Returns when the checks ended, failed, or were cancelled.
    func signIn() async {
        guard canStartChecks, !isToken else { return }
        await submitLogin()
    }

    private func submitLogin() async {
        guard let provider else { return }
        let typed = trimmedName
        guard !typed.isEmpty else {
            nameLine = CredentialsCopy.nameRequired.text
            return
        }

        // The login uses the tool's default model and the agents' default rank (HE-5).
        let request = AddCredentialRequest(
            credentialID: replacementID ?? credentialID, kind: .login, provider: provider, name: typed,
            model: ProviderNames.defaultModel(provider), strengthRank: 1, retryLoginID: retryLoginID)
        await startChecks(request)
    }

    func addToken() async {
        guard canAddToken, let provider else { return }
        guard !nameContainsToken else {
            name = ""
            nameLine = AddTokenCopy.nameContainsToken.text
            return
        }
        let request = AddCredentialRequest(
            credentialID: credentialID, kind: .apiToken, provider: provider, name: trimmedName,
            maskedLabel: MaskedLabel.forToken(trimmedToken), model: offersTokenModel ? tokenModel : nil,
            runSpendCeiling: offersTokenModel ? ceilingValue : nil)
        // A token the server already took is following its check, and is
        // not counted again.
        if pendingTokenCheck == nil {
            let typed = (name: name, token: token, step: step, model: tokenModel, ceiling: ceiling)
            isWorking = true
            planRefusal = nil
            // Counted one token at a time: the slot is held before the next
            // pop-up counts (FR-193).
            let admitted = await tokenAdds.oneAtATime { () async -> Bool in
                if let refusal = await refusalByPlan() {
                    planRefusal = refusal
                    return false
                }
                // The session can end while the tokens are counted, before
                // the app has revoked it: nothing is sent after.
                guard sessionIsCurrent() else {
                    planRefusal = SubscriptionCopy.signedOut.text
                    return false
                }
                // What was checked is what is sent: a field changed, or the
                // pop-up cancelled, while the count was read sends nothing.
                guard name == typed.name, token == typed.token, self.provider == provider, step == typed.step,
                      tokenModel == typed.model, ceiling == typed.ceiling, !cancelled, !Task.isCancelled else { return false }
                tokenAdds.reserve(credentialID)
                return true
            }
            isWorking = false
            guard admitted else { return }
        }
        await startChecks(request)
    }

    /// The plan's refusal when the API tokens of every provider, with the
    /// ones this app started to add whose checks have not ended, already
    /// reach its count (FR-193). This pop-up's own credential, there after a
    /// failed check, is not counted. A list that cannot be read refuses
    /// nothing: Add says what failed.
    private func refusalByPlan() async -> String? {
        // A session that ended during the check refuses: nothing is sent.
        guard let plan = await planCheck() else { return SubscriptionCopy.signedOut.text }
        guard let limit = plan.limit(.apiTokens) else { return nil }
        // The unfinished Adds are read first: one whose check passes before
        // the list is read is in the list.
        let checking = await tokenAdds.unfinished(excluding: credentialID, api: api, isCurrent: sessionIsCurrent)
        guard let list = try? await api.credentials() else { return nil }
        let added = Set(list.credentials.filter { $0.credential.kind == .apiToken }.map(\.credential.id))
        let current = added.union(checking).subtracting([credentialID]).count
        guard !plan.allowsAdding(.apiTokens, current: current) else { return nil }
        return SubscriptionCopy.countRefusal(.apiTokens, limit: limit, planName: plan.planName)
    }

    private func startChecks(_ request: AddCredentialRequest) async {
        guard !cancelled, !Task.isCancelled else {
            if request.kind == .apiToken && pendingTokenCheck == nil { tokenAdds.notTaken(request.credentialID) }
            return
        }
        isWorking = true
        failure = nil
        failureDetail = nil
        nameLine = nil
        resetChecks()
        step = .checking
        let task = Task { await self.runChecks(request) }
        checkTask = task
        await task.value
        guard checkTask == task else { return }
        checkTask = nil
        isWorking = false
        let recheck = installFinished && installAsk != nil && !task.isCancelled && !Task.isCancelled
        installFinished = false
        if recheck && canRetry { await retry() }
    }

    private func runChecks(_ request: AddCredentialRequest) async {
        let provider = request.provider
        let isToken = request.kind == .apiToken
        let tokenCheck = isToken ? pendingTokenCheck : nil
        // The slot addToken reserved is given back unless the server may
        // have taken Add; once it has, the check holds it (FR-193).
        var holdsReservedSlot = isToken && tokenCheck == nil
        defer {
            if holdsReservedSlot { tokenAdds.notTaken(request.credentialID) }
            if !isToken {
                showsSignInCodeInput = false
                signInNote = nil
                discardSignInCodeInput()
            }
        }
        // Retry sends the same Add under the same key while it is unsettled.
        var addUnsettled = false
        if isToken && tokenCheck == nil {
            // The pasted token goes to the helper only while the session
            // that counted it is still the app's.
            guard sessionIsCurrent() else {
                planRefusal = SubscriptionCopy.signedOut.text
                return
            }
            do {
                try Task.checkCancellation()
                try await helper.send(.token(credentialID: credentialID, provider: provider, token: trimmedToken))
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled { failure = AddTokenCopy.helperNotRunning.text }
                return
            }
        }

        do {
            try Task.checkCancellation()
            let requestID: UUID
            if !isToken, let currentLoginCheck {
                requestID = currentLoginCheck
            } else if let tokenCheck {
                // The server already accepted Add. Keep following its check.
                requestID = tokenCheck
            } else {
                let key = (addedRequest == request ? addKey : nil) ?? IdempotencyKey()
                addKey = key
                addedRequest = request
                let result: AddCredentialResult
                if isToken {
                    // A token's Add, once sent, is answered even if the
                    // pop-up closes, so that its slot is known. Nothing is
                    // sent for a session that ended meanwhile: the session's
                    // client starts each of its attempts only while the
                    // session's gate is open (`SessionGate`).
                    let api = self.api
                    let isCurrent = sessionIsCurrent
                    do {
                        let outcome = try await Task { @MainActor in
                            guard isCurrent() else { throw HTTPTransport.SendNotAllowed() }
                            return try await api.addCredential(request, key: key)
                        }.value
                        guard let answered = try outcome.completedResult() else { throw LeverageClientError.invalidBody }
                        result = answered
                    } catch is HTTPTransport.SendNotAllowed {
                        // Not sent: the reserved slot is given back.
                        throw CancellationError()
                    } catch {
                        // An Add whose answer does not say whether the server
                        // took it keeps its key and its slot until a count
                        // settles it (UnfinishedTokenAdds).
                        if !UnfinishedTokenAdds.notTaken(by: error) {
                            tokenAdds.unsettled(request, key: key)
                            holdsReservedSlot = false
                            addUnsettled = true
                        }
                        throw error
                    }
                } else {
                    guard let answered = try await api.addCredential(request, key: key).completedResult() else {
                        throw LeverageClientError.invalidBody
                    }
                    if cancelled || Task.isCancelled {
                        let reqID = answered.helperRequestID
                        Task { [helper] in try? await helper.send(.cancelRequest(requestID: reqID)) }
                        throw CancellationError()
                    }
                    result = answered
                }
                addKey = nil
                requestID = result.helperRequestID
                if isToken {
                    pendingTokenCheck = requestID
                    tokenAdds.checking(request.credentialID, check: requestID)
                    holdsReservedSlot = false
                } else {
                    if let retired = request.retryLoginID, retired != result.credentialID {
                        // Confirmed supersession makes the old id safe to forget.
                        // The helper journals this before trying to deliver it.
                        try? await helper.send(.forget(credentialID: retired))
                    }
                    followingAdoptedLogin = result.credentialID != request.credentialID
                    currentLoginID = result.credentialID
                    currentLoginCheck = requestID
                    retryLoginID = nil
                    replacementID = nil
                }
            }
            let follower = HelperRequestFollower(api: api, timing: timing)
            let end = try await follower.follow(requestID, giveUpAfter: timing.giveUpAfter) { [weak self] in
                if !Task.isCancelled { self?.apply($0) }
            }
            try Task.checkCancellation()
            let providerName = selection?.name ?? ProviderNames.name(provider)
            guard let end else {
                failure = isToken ? AddTokenCopy.failureLine(for: .timedOut, provider: providerName)
                    : CredentialsCopy.failTimedOut.filled(["tool": ProviderNames.tool(provider)])
                failureDetail = nil
                return
            }
            if isToken {
                pendingTokenCheck = nil
                // Added, it is in the credential list; failed, its slot is free.
                tokenAdds.release(request.credentialID)
            } else {
                currentLoginCheck = nil
            }
            if end.succeeded {
                if isToken { discardTokenInput() }
                failureDetail = nil
                step = .done
                onAdded()
            } else {
                failure = isToken && end.failedCheck?.failure != .notInstalled
                    ? AddTokenCopy.failureLine(for: end.failedCheck?.failure, provider: providerName)
                    : CredentialsCopy.failureLine(for: end, provider: provider)
                failureDetail = end.postSignInFailureDetail
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            if CommandKey.wasAnswered(error) && !addUnsettled { addKey = nil }
            if let retired = request.retryLoginID, retryLoginID == retired,
               let transport = error as? TransportError, transport.code == .notFound {
                await recoverChangedLogin(request, retired: retired)
            } else if case LeverageClientError.refused(let refusal) = error, refusal.code == .duplicateName {
                returnToName(ShellCopy.refusalDuplicateName.text)
            } else if !isToken, let transport = error as? TransportError, transport.code == .invalid,
                      tables.singleLogin(provider),
                      let unfinished = try? await api.credentials().pendingLogins.first(where: { $0.provider == provider }) {
                returnToName(CredentialsCopy.unfinishedSlot.filled(["name": unfinished.name, "provider": ProviderNames.name(provider)]))
            } else {
                failure = ShellCopy.sentence(for: error).text
            }
        }
    }

    private func returnToName(_ line: String) {
        // A new name or provider after a refused replacement starts a fresh Add.
        // The original id may still belong to the interrupted login.
        if currentLoginID != nil || replacementID != nil {
            credentialID = UUID()
            currentLoginID = nil
            currentLoginCheck = nil
            retryLoginID = nil
            replacementID = nil
        }
        step = .nameIt
        nameLine = line
    }

    /// Reconcile a Retry that lost the race with another sheet or the helper.
    private func recoverChangedLogin(_ request: AddCredentialRequest, retired: UUID) async {
        do {
            let list = try await api.credentials()
            guard !cancelled, !Task.isCancelled else { return }
            currentLoginID = nil
            currentLoginCheck = nil
            retryLoginID = nil
            replacementID = nil
            let verified = list.credentials.map(\.credential)
            let connected = verified.first { $0.id == retired } ?? verified.first { login in
                login.kind == request.kind && login.provider == request.provider &&
                    login.name.trimmingCharacters(in: .whitespacesAndNewlines) == request.name
            }
            if let connected {
                currentLoginID = connected.id
                step = .done
                onAdded()
                return
            }
            let matching = list.pendingLogins.first { login in
                login.id == retired || (login.provider == request.provider &&
                    login.name.trimmingCharacters(in: .whitespacesAndNewlines) == request.name)
            }
            guard let matching else {
                // A stale Retry cannot undo another sheet's explicit Remove.
                // The next Sign in is a new owner action with its own id.
                credentialID = UUID()
                failure = nil
                failureDetail = nil
                returnToName(CredentialsCopy.setupEnded.text)
                return
            }
            followingAdoptedLogin = true
            name = matching.name
            currentLoginID = matching.id
            currentLoginCheck = matching.state.ongoing ? matching.helperRequestID : nil
            if currentLoginCheck != nil {
                await runChecks(request)
            } else {
                failure = CredentialsCopy.retrySetup.text
                failureDetail = nil
            }
        } catch {
            if !Task.isCancelled {
                failure = ShellCopy.sentence(for: error).text
                failureDetail = nil
            }
        }
    }

    func resume(_ login: PendingLogin, retryImmediately: Bool = false) async {
        guard !cancelled, !Task.isCancelled else { return }
        pick(login.provider)
        guard selection?.provider == login.provider else { return }
        followingAdoptedLogin = true
        name = login.name
        currentLoginID = login.id
        currentLoginCheck = login.state.ongoing ? login.helperRequestID : nil
        if retryImmediately {
            await replaceLogin()
        } else if currentLoginCheck != nil {
            await signIn()
        } else {
            step = .checking
            failure = CredentialsCopy.retrySetup.text
        }
    }

    func retry() async {
        guard canRetry else { return }
        if isToken {
            await addToken()
        } else {
            await replaceLogin()
        }
    }

    private func replaceLogin() async {
        checkTask?.cancel()
        followingAdoptedLogin = false
        if let currentLoginID, retryLoginID == nil {
            retryLoginID = currentLoginID
            replacementID = UUID()
            currentLoginCheck = nil
        }
        await submitLogin()
    }

    /// Takes in what the helper has reported so far.
    private func apply(_ request: HelperRequest) {
        guard let provider else { return }
        checks = checks.map { line in
            guard let reported = request.progress.last(where: { $0.check == line.check }) else { return line }
            return CheckLine(check: line.check, state: reported.state, text: line.text)
        }
        if !isToken {
            let waitingForSignIn = request.progress.last(where: { $0.check == .signedIn })?.state == .waitingForSignIn
            let readsCode = tables.readsSignInCodeFromTerminal(provider)
            showsSignInCodeInput = waitingForSignIn && readsCode
            if !showsSignInCodeInput {
                discardSignInCodeInput()
            }
            if waitingForSignIn {
                signInNote = readsCode
                    ? CredentialsCopy.waitingSignInCode.filled(["tool": ProviderNames.tool(provider)])
                    : CredentialsCopy.waitingSignIn.text
            } else {
                signInNote = nil
            }
        }

        guard let installed = request.progress.last(where: { $0.check == .toolInstalled }) else { return }
        if installed.state == .passed { installFinished = false }
        guard installed.state == .waitingForInstall ||
                (installed.state == .failed && installed.failure == .notInstalled) else {
            installAsk = nil
            return
        }
        let tool = ProviderNames.tool(provider)
        let cannotInstall: CredentialsCopy = installed.state == .failed ? .installCantAfterFailure : .installCant
        if let entry = ProviderCatalog.entry(for: provider.rawValue), let installer = entry.installer.value,
           installer.permits(installer.url) {
            let canInstall = installed.install?.installable == true
            let text = canInstall
                ? CredentialsCopy.installAsk.filled(["tool": tool, "source": installer.url.host ?? ""])
                : cannotInstall.filled(["tool": tool])
            installAsk = InstallAsk(
                text: text, canInstall: canInstall, manual: ManualInstall(installer: installer, executable: entry.toolName))
        } else {
            installAsk = InstallAsk(
                text: cannotInstall.filled(["tool": tool]), canInstall: false, manual: nil)
        }
    }

    // MARK: install

    /// Start a confirmed install, or check the existing request without a long poll.
    func install() async {
        guard let provider, installAsk?.canInstall == true, installTask == nil, !installFinished else { return }
        let retryPending = offerInstallRetry
        installFailure = nil
        offerInstallRetry = false
        installQueued = false
        isCheckingInstallStatus = pendingInstall != nil
        isInstalling = !isCheckingInstallStatus
        let task = Task { await self.runInstall(provider: provider, retryPending: retryPending) }
        installTask = task
        let installed = await task.value
        installTask = nil
        isInstalling = false
        isCheckingInstallStatus = false
        guard installed, !task.isCancelled, !Task.isCancelled else { return }
        if !isWorking, canRetry {
            await retry()
        } else {
            installFinished = isWorking && installAsk != nil
        }
    }

    private func runInstall(provider: Provider, retryPending: Bool) async -> Bool {
        let previous = pendingInstall
        do {
            try Task.checkCancellation()
            // Replay an unanswered submission with its original key and body. A
            // replacement may already exist even if the old request has ended.
            if let previous, installKey == nil {
                let request = try await api.helperRequest(id: previous, wait: 0, changedAfter: nil).request
                try Task.checkCancellation()
                if !retryPending || request.state == .finished || request.state == .failed {
                    return showInstallResult(request)
                }
            }
            let key = installKey ?? IdempotencyKey()
            installKey = key
            let id: UUID
            do {
                let outcome = try await api.installTool(provider: provider, previousRequestID: previous, key: key)
                _ = try outcome.completedResult()
                guard let requestID = outcome.helperRequestID else { throw LeverageClientError.invalidBody }
                id = requestID
                installKey = nil
            } catch {
                if CommandKey.wasAnswered(error) { installKey = nil }
                throw error
            }
            try Task.checkCancellation()
            pendingInstall = id
            if id == previous {
                let request = try await api.helperRequest(id: id, wait: 0, changedAfter: nil).request
                try Task.checkCancellation()
                return showInstallResult(request)
            }

            isCheckingInstallStatus = false
            isInstalling = true
            let follower = HelperRequestFollower(api: api, timing: timing)
            let answer = try await follower.follow(id, giveUpAfter: timing.quickGiveUpAfter) { [weak self] request in
                if !Task.isCancelled { self?.installQueued = request.state == .queued }
            }
            try Task.checkCancellation()
            guard let answer else {
                installFailure = (installQueued ? CredentialsCopy.installQueuedCheckStatus : .installStillWaiting).text
                return false
            }
            return showInstallResult(answer)
        } catch is CancellationError {
            return false
        } catch {
            guard !Task.isCancelled else { return false }
            if let transport = error as? TransportError, transport.code == .notFound, pendingInstall != nil {
                pendingInstall = nil
                installFailure = CredentialsCopy.installRequestMissing.text
            } else {
                offerInstallRetry = isCheckingInstallStatus && pendingInstall != nil
                installFailure = pendingInstall == nil
                    ? ShellCopy.sentence(for: error).text
                    : (offerInstallRetry ? CredentialsCopy.installStatusRetry : .installStatusUnavailable).text
            }
            return false
        }
    }

    private func showInstallResult(_ request: HelperRequest) -> Bool {
        switch request.state {
        case .queued, .pickedUp:
            offerInstallRetry = true
            installFailure = (request.state == .queued ? CredentialsCopy.installQueuedRetry : .installPendingRetry).text
            return false
        case .finished, .failed:
            pendingInstall = nil
            if request.succeeded { return true }
            installFailure = Self.installFailureLine(for: request)
            return false
        }
    }

    private static func installFailureLine(for request: HelperRequest) -> String {
        switch request.failedCheck?.failure {
        case .rejected: CredentialsCopy.installAddressRejected.text
        case .unreachable: CredentialsCopy.installDownloadFailed.text
        case .notInstalled: CredentialsCopy.installExecutableMissing.text
        case .noAnswer: CredentialsCopy.installVersionFailed.text
        case .timedOut: CredentialsCopy.installExecutionTimedOut.text
        case nil where request.failedCheck != nil: CredentialsCopy.installExecutionFailed.text
        default: CredentialsCopy.installFailed.text
        }
    }

    /// Sends the pasted OAuth authorization code locally to the helper and
    /// clears the input buffer immediately.
    func submitSignInCode() async {
        guard canSubmitSignInCode else { return }
        let targetCredentialID = currentLoginID ?? replacementID ?? credentialID
        let code = trimmedSignInCode
        isSubmittingSignInCode = true
        discardSignInCodeInput()
        defer { isSubmittingSignInCode = false }
        do {
            try await helper.send(.signInCode(credentialID: targetCredentialID, code: code))
        } catch {
            if !Task.isCancelled {
                signInCodeFailure = CredentialsCopy.signInCodeHelperDown.text
            }
        }
    }

    func discardSignInCodeInput() {
        signInCodeInput = ""
        signInCodeFailure = nil
    }

    /// Cancel: stops following and notifies the helper to cancel the active
    /// check request without forgetting the credential for Resume/Retry.
    func cancel() {
        let activeRequestID = currentLoginCheck ?? pendingTokenCheck
        currentLoginCheck = nil
        pendingTokenCheck = nil
        cancelled = true
        checkTask?.cancel()
        installTask?.cancel()
        showsSignInCodeInput = false
        discardTokenInput()
        discardSignInCodeInput()
        if let activeRequestID {
            Task { [helper] in try? await helper.send(.cancelRequest(requestID: activeRequestID)) }
        }
    }

    private func discardTokenInput() {
        if nameContainsToken { name = "" }
        token = ""
    }
}
