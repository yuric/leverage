import Foundation
import LeverageKit
import SwiftUI

struct CredentialRow: Identifiable, Equatable, Sendable {
    enum Action: Hashable, CaseIterable, Sendable {
        case rename, changeCeiling, verify, signInAgain, remove
    }

    let id: UUID
    let name: String
    let kind: CredentialKind
    let kindLine: String
    let providerName: String
    let provider: Provider
    let providerGroup: ProviderGroup
    let plan: String?
    let accountEmail: String?
    let usage: String
    let isSignedOut: Bool
    let isLimited: Bool
    let limitedUntil: Date?
    let limitPill: String?
    let hasReading: Bool
    let accountDetails: [String]
    let figures: [FigureTile.Content]
    let primaryLimitMetrics: [UsageMetricRow]
    let perModelLimitMetrics: [UsageMetricRow]
    let secondaryFigures: [FigureTile.Content]
    let resetsBadge: String?
    let resetsLine: String?
    let ageLine: String?
    let readingState: ReadingState?
    let readingLine: String?
    let modelLine: String?
    let tokenLine: String?
    /// Whether work runs on it: always for a login whose provider runs
    /// work, and for a token whose provider does once it has a model.
    let runsWork: Bool
    /// A working token's per-run spend ceiling (FR-077), and its line.
    let ceiling: Decimal?
    let ceilingLine: String?
    /// For a working token whose harness does not hide the key from the
    /// commands it runs: one line that says so (FR-069, ADR 0024 item 9).
    let keyLine: String?

    var limitMetrics: [UsageMetricRow] { primaryLimitMetrics + perModelLimitMetrics }
    var highestLimitPercent: Double? { limitMetrics.map(\.clampedPercent).max() }
    var canSignInAgain: Bool { kind == .login && isSignedOut }

    var statusTone: UsageTone {
        if isSignedOut || isLimited { return .stop }
        if let maxPercent = highestLimitPercent { return UsageTone(percent: maxPercent) }
        return .ok
    }

    var statusLabel: String {
        if isSignedOut { return CredentialsCopy.statusSignedOut.text }
        if isLimited { return CredentialsCopy.statusLimited.text }
        return CredentialsCopy.active.text
    }

    /// A token never signs in again; only a working token's ceiling can be changed.
    var actions: [Action] {
        Action.allCases.filter { action in
            switch action {
            case .signInAgain: kind == .login
            case .changeCeiling: kind == .apiToken && runsWork
            case .rename, .verify, .remove: true
            }
        }
    }

    init(
        _ entry: CredentialWithReading, now: Date, calendar: Calendar = .current, locale: Locale = .current,
        testedVersions: [String]? = nil, tables: ProviderTables = .generated
    ) {
        let credential = entry.credential
        let clock = ResetClock(now: { now }, calendar: calendar, locale: locale)
        id = credential.id
        name = credential.name
        kind = credential.kind
        provider = credential.provider
        providerGroup = credential.provider.group
        providerName = ProviderNames.name(credential.provider)
        kindLine = (credential.kind == .login ? CredentialsCopy.kindLogin : .kindToken).text
        plan = credential.plan
        accountEmail = credential.accountEmail
        isSignedOut = credential.state == .signedOut
        isLimited = credential.state != .signedOut && credential.isLimited(at: now)
        limitedUntil = credential.limitedUntil
        accountDetails = [credential.plan, credential.accountEmail].compactMap { $0 }
        hasReading = entry.reading != nil
        readingState = entry.reading?.state
        let versions = testedVersions ?? credential.provider.testedToolVersions
        readingLine = Self.readingLine(entry.reading, credential: credential, testedVersions: versions)
        if credential.state == .signedOut {
            usage = (credential.kind == .login ? CredentialsCopy.usageSignedOut : .tokenStopped).text
            limitPill = nil
        } else if credential.isLimited(at: now) {
            if let until = credential.limitedUntil {
                usage = CredentialsCopy.usageLimitUntil.filled(["time": ResetTime.text(for: until, clock: clock)])
                limitPill = CredentialsCopy.limitPillUntil.filled(["time": ResetTime.compactText(for: until, clock: clock)])
            } else {
                usage = CredentialsCopy.usageLimitNoTime.filled(["provider": providerName])
                limitPill = CredentialsCopy.limitPill.text
            }
        } else {
            usage = credential.kind == .login && readingLine == nil ? CredentialsCopy.usageReady.text : ""
            limitPill = nil
        }

        let rawFigures = entry.reading?.figures ?? []
        figures = rawFigures.map { FigureTile.Content($0, clock: clock) }
        let partitioned = Self.partitionFigures(rawFigures, clock: clock)
        primaryLimitMetrics = partitioned.primary
        perModelLimitMetrics = partitioned.perModel
        secondaryFigures = partitioned.secondary
        ageLine = entry.reading.flatMap { Self.ageLine(observedAt: $0.observedAt, now: now, locale: locale) }
        runsWork = credential.runsWork(tables)
        if credential.kind == .login {
            resetsBadge = Self.resetsBadge(entry.reading?.resets, locale: locale)
            resetsLine = Self.resetsLine(entry.reading?.resets, clock: clock)
            modelLine = credential.model.map { CredentialsCopy.handoffModel.filled(["model": $0]) }
            tokenLine = nil
            ceiling = nil
            ceilingLine = nil
            keyLine = nil
        } else if runsWork, let model = credential.model {
            resetsBadge = nil
            resetsLine = nil
            modelLine = CredentialsCopy.tokenModel.filled(["model": model])
            tokenLine = nil
            ceiling = credential.runSpendCeiling.flatMap { Decimal(string: $0, locale: Locale(identifier: "en_US_POSIX")) }
            ceilingLine = ceiling.map { CredentialsCopy.tokenCeiling.filled(["amount": Self.dollars($0)]) }
            let hidden = tables.harness(for: credential.provider)?.keyHiddenFromCommands?.value
            keyLine = hidden == false ? CredentialsCopy.tokenKeyReadable.text : nil
        } else {
            resetsBadge = nil
            resetsLine = nil
            modelLine = nil
            // A token runs no work while its provider does not (FR-071), or
            // while it has no model (ADR 0024 item 7).
            tokenLine = (tables.runsWork(credential.provider) ? CredentialsCopy.tokenNoModel : .tokenUse).text
            ceiling = nil
            ceilingLine = nil
            keyLine = nil
        }
    }

    /// "$2.00": US dollars, as the spending screens show them.
    static func dollars(_ amount: Decimal) -> String {
        amount.formatted(.currency(code: "USD").locale(Locale(identifier: "en_US")))
    }

    private static func partitionFigures(
        _ rawFigures: [Figure], clock: ResetClock
    ) -> (primary: [UsageMetricRow], perModel: [UsageMetricRow], secondary: [FigureTile.Content]) {
        var weekly: [UsageMetricRow] = []
        var fiveHour: [UsageMetricRow] = []
        var otherPrimary: [UsageMetricRow] = []
        var perModel: [UsageMetricRow] = []
        var secondary: [FigureTile.Content] = []

        for (index, figure) in rawFigures.enumerated() {
            if figure.kind == .limit, let percent = figure.percentUsed {
                let row = UsageMetricRow(id: index, figure: figure, rawPercent: percent, clock: clock)
                switch figure.window {
                case .weekly: weekly.append(row)
                case .fiveHour: fiveHour.append(row)
                case .spend, nil: otherPrimary.append(row)
                case .perModel: perModel.append(row)
                }
            } else {
                secondary.append(FigureTile.Content(figure, clock: clock))
            }
        }
        return (weekly + fiveHour + otherPrimary, perModel, secondary)
    }

    private static func readingLine(
        _ reading: CredentialReading?, credential: Credential, testedVersions: [String]
    ) -> String? {
        guard let reading else { return nil }
        switch reading.state {
        case .ok:
            return nil
        case .signedOut:
            return (credential.kind == .login ? CredentialsCopy.lookedSignedOut : .tokenStopped).text
        case .unavailable:
            guard credential.kind == .login else { return CredentialsCopy.unavailable.text }
            guard !testedVersions.isEmpty else {
                return CredentialsCopy.noReader.filled(["provider": ProviderNames.name(credential.provider)])
            }
            if let rawVersion = reading.toolVersion,
               let version = ToolVersionGate.versionNumber(in: rawVersion),
               !ToolVersionGate.accepts(rawVersion, testedVersions: testedVersions) {
                return CredentialsCopy.untestedVersion.filled([
                    "tool": ProviderNames.tool(credential.provider), "version": version,
                ])
            }
            return CredentialsCopy.unavailable.text
        }
    }

    private static func ageLine(observedAt: Date, now: Date, locale: Locale) -> String? {
        guard now.timeIntervalSince(observedAt) > 600 else { return nil }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = locale
        let age = formatter.localizedString(for: observedAt, relativeTo: now)
        return CredentialsCopy.readAge.filled(["age": age])
    }

    private static func resetKindCopy(_ kind: ResetKind) -> CredentialsCopy {
        switch kind {
        case .fiveHour: .resetFiveHour
        case .weekly: .resetWeekly
        case .perModel: .resetPerModel
        case .full: .resetFull
        }
    }

    private static func resetsBadge(_ resets: [Reset]?, locale: Locale) -> String {
        guard let resets else {
            return CredentialsCopy.resetsBadge.filled(["resets": "—"])
        }
        var countsByKind: [(kind: ResetKind, count: Int)] = []
        for reset in resets where reset.count > 0 {
            if let index = countsByKind.firstIndex(where: { $0.kind == reset.kind }) {
                countsByKind[index].count += reset.count
            } else {
                countsByKind.append((reset.kind, reset.count))
            }
        }
        let shown: String
        if countsByKind.isEmpty {
            shown = 0.formatted(.number.locale(locale))
        } else {
            shown = countsByKind.map { entry in
                let count = entry.count.formatted(.number.locale(locale))
                return CredentialsCopy.resetCount.filled(["count": count, "kind": resetKindCopy(entry.kind).text])
            }.joined(separator: " · ")
        }
        return CredentialsCopy.resetsBadge.filled(["resets": shown])
    }

    private static func resetsLine(_ resets: [Reset]?, clock: ResetClock) -> String {
        let values = resets?.map { reset -> String in
            let count = reset.count.formatted(.number.locale(clock.locale))
            guard reset.count > 0 else { return count }
            let quantity = CredentialsCopy.resetCount.filled([
                "count": count, "kind": resetKindCopy(reset.kind).text,
            ])
            guard let expiry = reset.expiresAt else { return quantity }
            return CredentialsCopy.resetExpiry.filled(["reset": quantity, "time": ResetTime.text(for: expiry, clock: clock)])
        }
        let shown = values.map { $0.isEmpty ? 0.formatted(.number.locale(clock.locale)) : $0.joined(separator: " · ") } ?? "—"
        return CredentialsCopy.resetsAvailable.filled(["resets": shown])
    }
}

struct CredentialRowView: View {
    let row: CredentialRow
    let model: CredentialsModel
    let rename: () -> Void
    var changeCeiling: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if !row.limitMetrics.isEmpty {
                UsageMetricTableView(
                    primaryMetrics: row.primaryLimitMetrics,
                    perModelMetrics: row.perModelLimitMetrics)
            }
            if !row.secondaryFigures.isEmpty {
                SecondaryFiguresStrip(figures: row.secondaryFigures)
            }
            statusAndMetadata
            if model.isWaitingForSignInCode(row.id) {
                SignInCodeEntryView(
                    code: Binding(
                        get: { model.signInCodeInput(for: row.id) },
                        set: { model.setSignInCodeInput($0, for: row.id) }),
                    canSubmit: model.canSubmitSignInCode(row.id),
                    error: model.signInCodeFailure(for: row.id),
                    onSubmit: { Task { await model.submitSignInCode(for: row.id) } },
                    onDisappearDiscard: { model.discardSignInCodeInput(for: row.id) }
                )
            }
            if let line = model.failure(for: row.id), line != row.readingLine, line != row.usage,
               !(line == CredentialsCopy.unavailable.text && row.readingState == .unavailable) {
                Text(verbatim: line)
                    .font(.system(size: Tokens.FontSize.small, weight: .medium))
                    .foregroundStyle(Tokens.Tone.stop.foreground)
            }
            if let detail = model.failureDetail(for: row.id) {
                FailureDetailsDisclosure(detail: detail)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Tokens.Palette.surface, in: RoundedRectangle(cornerRadius: Tokens.Radius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Tokens.Radius.card, style: .continuous)
                .strokeBorder(Tokens.Palette.line, lineWidth: 1))
        .accessibilityElement(children: .contain)
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            ProviderMarkView(group: row.providerGroup)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 7) {
                    statusDot
                    Text(verbatim: row.name)
                        .font(.system(size: Tokens.FontSize.body, weight: .semibold))
                        .foregroundStyle(Tokens.Palette.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .accessibilityValue(row.kindLine)
                    if let plan = row.plan {
                        planPill(plan)
                            .layoutPriority(1)
                    }
                    if let limitPill = row.limitPill {
                        limitStatusPill(limitPill)
                            .layoutPriority(1)
                    }
                    if row.kind == .apiToken {
                        Text(verbatim: MaskedLabel.forToken(""))
                            .font(.system(size: Tokens.FontSize.small))
                            .foregroundStyle(Tokens.Palette.muted)
                            .layoutPriority(1)
                            .accessibilityHidden(true)
                    }
                }
                if let email = row.accountEmail {
                    Text(verbatim: email)
                        .font(.system(size: 11.5))
                        .foregroundStyle(Tokens.Palette.muted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let badge = row.resetsBadge {
                resetsPill(badge)
                    .layoutPriority(1)
            }
            menu
        }
    }

    @ViewBuilder
    private var statusAndMetadata: some View {
        let lines = metadataLines
        if !lines.isEmpty || model.progress(for: row.id) != nil {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(lines.indices, id: \.self) { index in
                    let item = lines[index]
                    Text(verbatim: item.text)
                        .font(.system(size: item.size))
                        .foregroundStyle(item.color)
                }
                if let line = model.progress(for: row.id) {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        detail(line)
                    }
                    if let hint = model.signInAccountSwitchHint(for: row.id) {
                        detail(hint)
                    }
                }
            }
        }
    }

    private var metadataLines: [(text: String, size: CGFloat, color: Color)] {
        var result: [(text: String, size: CGFloat, color: Color)] = []
        if row.isSignedOut {
            result.append((row.usage, Tokens.FontSize.small, Tokens.Tone.stop.foreground))
        } else if row.isLimited {
            if row.limitedUntil == nil || row.limitMetrics.isEmpty {
                result.append((row.usage, Tokens.FontSize.small, Tokens.Palette.text2))
            }
        } else if row.kind == .login && !row.hasReading && row.readingLine == nil {
            result.append((CredentialsCopy.readingUsage.text, 11.5, Tokens.Palette.muted))
        } else if row.kind == .login && row.limitMetrics.isEmpty && row.secondaryFigures.isEmpty
                    && row.readingLine == nil && !row.usage.isEmpty {
            result.append((row.usage, 11.5, Tokens.Palette.muted))
        }
        if let line = row.readingLine, line != row.usage {
            result.append((line, Tokens.FontSize.small, Tokens.Palette.text2))
        }
        if let line = row.ageLine {
            result.append((line, 11.5, Tokens.Palette.muted))
        }
        if let line = row.modelLine {
            result.append((line, Tokens.FontSize.small, Tokens.Palette.text2))
        }
        if let line = row.ceilingLine {
            result.append((line, Tokens.FontSize.small, Tokens.Palette.text2))
        }
        if let line = row.keyLine {
            result.append((line, Tokens.FontSize.small, Tokens.Palette.text2))
        }
        if let line = row.tokenLine {
            result.append((line, Tokens.FontSize.small, Tokens.Palette.text2))
        }
        if let warning = model.duplicateEmailWarning(for: row.id) {
            result.append((warning, Tokens.FontSize.small, Tokens.Tone.wait.foreground))
        }
        return result
    }

    private var statusDot: some View {
        Circle()
            .fill(row.statusTone.dotColor)
            .frame(width: 7, height: 7)
            .accessibilityLabel(row.statusLabel)
    }

    private func planPill(_ plan: String) -> some View {
        Text(verbatim: plan)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(Tokens.Palette.text2)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(Tokens.Palette.inset, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(Tokens.Palette.lineSoft, lineWidth: 1))
    }

    private func limitStatusPill(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(Tokens.Tone.stop.foreground)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(Tokens.Tone.stop.background, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
    }

    private func resetsPill(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: 10.5))
            .foregroundStyle(Tokens.Palette.muted)
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Tokens.Palette.inset, in: Capsule())
            .overlay(Capsule().strokeBorder(Tokens.Palette.lineSoft, lineWidth: 1))
            .help(row.resetsLine ?? text)
            .accessibilityLabel(row.resetsLine ?? text)
    }

    private var menu: some View {
        Menu {
            ForEach(row.actions, id: \.self) { action in
                switch action {
                case .rename:
                    Button(CredentialsCopy.rename.text, action: rename)
                case .changeCeiling:
                    Button(CredentialsCopy.changeCeiling.text, action: changeCeiling)
                case .verify:
                    Button(CredentialsCopy.verify.text) { Task { await model.verify(row.id) } }
                        .disabled(!model.canVerify(row.id))
                case .signInAgain:
                    Button(CredentialsCopy.signInAgain.text) { Task { await model.signInAgain(row.id) } }
                        .disabled(!row.canSignInAgain || !model.canVerify(row.id))
                case .remove:
                    Button(CredentialsCopy.remove.text, role: .destructive) { model.askToRemove(row.id) }
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .foregroundStyle(Tokens.Palette.muted)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel(CredentialsCopy.rowActions.filled(["name": row.name]))
    }

    private func detail(_ line: String) -> some View {
        Text(verbatim: line)
            .font(.system(size: Tokens.FontSize.small))
            .foregroundStyle(Tokens.Palette.text2)
    }
}
