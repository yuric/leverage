import AppKit
import Foundation
import LeverageKit
import LeverageTestSupport
import SwiftUI
import Testing

@testable import LeverageApp

@MainActor
@Suite("Option C credentials usage UI")
struct OptionCCredentialsTests {
    private let clock = TaskScreenFixtures.clock()
    private let now = TaskScreenFixtures.date(19, 10)

    private func flat(_ value: String) -> String { TaskScreenFixtures.flat(value) }

    private func makeRow(
        kind: CredentialKind = .login,
        provider: Provider = .claude,
        name: String = "Main",
        plan: String? = "Max",
        email: String? = "owner@example.invalid",
        state: CredentialState = .active,
        limitedSince: Date? = nil,
        limitedUntil: Date? = nil,
        reading: CredentialReading? = nil,
        model: String? = nil,
        runSpendCeiling: String? = nil
    ) -> CredentialRow {
        let credential = Credential(
            id: UUID(), kind: kind, provider: provider, name: name,
            maskedLabel: kind == .apiToken ? MaskedLabel.forToken("") : nil,
            plan: plan, accountEmail: email, state: state,
            limitedUntil: limitedUntil, limitedSince: limitedSince,
            position: 1, model: model, runSpendCeiling: runSpendCeiling)
        return CredentialRow(
            CredentialWithReading(credential: credential, reading: reading),
            now: now, calendar: clock.calendar, locale: clock.locale)
    }

    private func colorComponents(_ color: Color, dark: Bool) -> (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat)? {
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
        var resolved: NSColor?
        appearance.performAsCurrentDrawingAppearance {
            resolved = NSColor(color).usingColorSpace(.sRGB)
        }
        guard let resolved else { return nil }
        return (resolved.redComponent, resolved.greenComponent, resolved.blueComponent, resolved.alphaComponent)
    }

    private func expectColor(
        _ color: Color, dark: Bool, hex: UInt32, alpha: CGFloat = 1,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let expected = NSColor(hex: hex, alpha: alpha).usingColorSpace(.sRGB)!
        let actual = try #require(colorComponents(color, dark: dark), sourceLocation: sourceLocation)
        #expect(abs(actual.r - expected.redComponent) < 0.01, sourceLocation: sourceLocation)
        #expect(abs(actual.g - expected.greenComponent) < 0.01, sourceLocation: sourceLocation)
        #expect(abs(actual.b - expected.blueComponent) < 0.01, sourceLocation: sourceLocation)
        #expect(abs(actual.a - expected.alphaComponent) < 0.01, sourceLocation: sourceLocation)
    }

    // MARK: Compact reset times

    @Test("compact reset text drops :00 in 12-hour locales, abbreviates weekdays, and preserves full ResetTime.text")
    func compactResetTimes() {
        #expect(flat(ResetTime.compactText(for: TaskScreenFixtures.date(19, 17, 0), clock: clock)) == "5 PM")
        #expect(flat(ResetTime.compactText(for: TaskScreenFixtures.date(19, 16, 15), clock: clock)) == "4:15 PM")
        #expect(flat(ResetTime.compactText(for: TaskScreenFixtures.date(19, 0, 0), clock: clock)) == "12 AM")
        #expect(flat(ResetTime.compactText(for: TaskScreenFixtures.date(20, 9, 0), clock: clock)) == "Fri 9 AM")
        #expect(flat(ResetTime.compactText(for: TaskScreenFixtures.date(20, 9, 30), clock: clock)) == "Fri 9:30 AM")
        #expect(flat(ResetTime.compactText(for: TaskScreenFixtures.date(23, 16, 0), clock: clock)) == "Mon 4 PM")
        #expect(flat(ResetTime.compactText(for: TaskScreenFixtures.date(26, 9, 0), clock: clock)) == "Nov 26, 9 AM")
        #expect(flat(ResetTime.compactText(for: TaskScreenFixtures.date(26, 9, 30), clock: clock)) == "Nov 26, 9:30 AM")

        // 24-hour locales keep :00 so times never collapse into bare integers.
        var ukCalendar = Calendar(identifier: .gregorian)
        ukCalendar.timeZone = TimeZone(identifier: "UTC")!
        let ukClock = ResetClock(now: { now }, calendar: ukCalendar, locale: Locale(identifier: "en_GB"))
        #expect(ResetTime.compactText(for: TaskScreenFixtures.date(19, 17, 0), clock: ukClock) == "17:00")
        #expect(ResetTime.compactText(for: TaskScreenFixtures.date(23, 16, 0), clock: ukClock) == "Mon 16:00")

        // Existing ResetTime.text used by Board/Handoff/NeedsYou remains intact.
        #expect(flat(ResetTime.text(for: TaskScreenFixtures.date(20, 9, 0), clock: clock)) == "Friday 9:00 AM")
    }

    // MARK: Tokens & ProviderGroup marks

    @Test("Option C palette tokens and ProviderMark tints match exact light and dark specs")
    func tokensAndProviderTints() throws {
        try expectColor(Tokens.Palette.waitBar, dark: false, hex: 0xD98218)
        try expectColor(Tokens.Palette.waitBar, dark: true, hex: 0xF5B95B)
        try expectColor(Tokens.Palette.stopBar, dark: false, hex: 0xD9532F)
        try expectColor(Tokens.Palette.stopBar, dark: true, hex: 0xF27D5B)
        try expectColor(Tokens.Palette.track, dark: false, hex: 0x1A1E29, alpha: 0.09)
        try expectColor(Tokens.Palette.track, dark: true, hex: 0xFFFFFF, alpha: 0.085)
        try expectColor(Tokens.Palette.lineSoft, dark: false, hex: 0x1A1E29, alpha: 0.07)
        try expectColor(Tokens.Palette.lineSoft, dark: true, hex: 0xFFFFFF, alpha: 0.07)
        try expectColor(Tokens.Palette.muted, dark: false, hex: 0x6B7280)
        try expectColor(Tokens.Palette.muted, dark: true, hex: 0x848DA8)

        let anthropic = Tokens.ProviderMark.tint(for: .anthropic)
        try expectColor(anthropic.background, dark: false, hex: 0xD8723E, alpha: 0.14)
        try expectColor(anthropic.foreground, dark: false, hex: 0xB44C18)
        try expectColor(anthropic.background, dark: true, hex: 0xD8895E, alpha: 0.17)
        try expectColor(anthropic.foreground, dark: true, hex: 0xFFBF9C)

        let openai = Tokens.ProviderMark.tint(for: .openai)
        try expectColor(openai.background, dark: false, hex: 0x1F6FEB, alpha: 0.11)
        try expectColor(openai.foreground, dark: false, hex: 0x1B4EA8)
        try expectColor(openai.background, dark: true, hex: 0x9CB8FF, alpha: 0.15)
        try expectColor(openai.foreground, dark: true, hex: 0xCEDBFF)

        let google = Tokens.ProviderMark.tint(for: .google)
        try expectColor(google.background, dark: false, hex: 0x5865F2, alpha: 0.13)
        try expectColor(google.foreground, dark: false, hex: 0x3B4CCA)
        try expectColor(google.background, dark: true, hex: 0x687DEA, alpha: 0.21)
        try expectColor(google.foreground, dark: true, hex: 0xA8BFFF)

        let xai = Tokens.ProviderMark.tint(for: .xai)
        try expectColor(xai.background, dark: false, hex: 0x1A1E29, alpha: 0.08)
        try expectColor(xai.foreground, dark: false, hex: 0x1A1E29)
        try expectColor(xai.background, dark: true, hex: 0xDADFFE, alpha: 0.13)
        try expectColor(xai.foreground, dark: true, hex: 0xF8F9FF)

        let router = Tokens.ProviderMark.tint(for: .openrouter)
        try expectColor(router.background, dark: false, hex: 0xEEF2FC)
        try expectColor(router.foreground, dark: false, hex: 0x444C60)
        try expectColor(router.background, dark: true, hex: 0x262A3F)
        try expectColor(router.foreground, dark: true, hex: 0xBAC1D6)
    }

    @Test("ProviderMarkView renders every ProviderGroup in light and dark modes with valid vector geometry")
    func providerMarkViews() {
        for group in ProviderGroup.allCases {
            for scheme in [ColorScheme.light, .dark] {
                #expect(
                    AgentFixtures.draws(
                        ProviderMarkView(group: group).padding(4).environment(\.colorScheme, scheme),
                        width: 40, height: 40),
                    "\(group) \(scheme)")
            }
        }

        for group in [ProviderGroup.anthropic, .openai, .google, .xai] {
            let paths = ProviderMarkVector.paths(for: group, size: 15)
            #expect(!paths.isEmpty, "\(group)")
            for item in paths {
                let rect = item.path.boundingRect
                #expect(!rect.isEmpty, "\(group)")
                #expect(rect.minX >= -1 && rect.minY >= -1 && rect.maxX <= 16 && rect.maxY <= 16, "\(group): \(rect)")
            }
        }
        #expect(ProviderMarkVector.paths(for: .openrouter, size: 15).isEmpty)
    }

    // MARK: Strict row ordering, concise labels, thresholds, clamping, secondary figures

    @Test("metrics strictly order Weekly then 5-hour then other primary limits then per-model, and keep non-table figures")
    func metricOrderingAndSecondaryFigures() throws {
        let weekReset = TaskScreenFixtures.date(19, 23, 0)
        let fiveHourReset = TaskScreenFixtures.date(19, 16, 15)
        let spendReset = TaskScreenFixtures.date(26, 9, 0)
        let figures = [
            Figure(label: "Opus 4.6", kind: .limit, window: .perModel, percentUsed: 34, resetAt: weekReset, value: nil),
            Figure(label: "Lifetime tokens", kind: .activity, window: nil, percentUsed: nil, resetAt: nil, value: .number(0)),
            Figure(label: "5-hour window", kind: .limit, window: .fiveHour, percentUsed: 22, resetAt: fiveHourReset, value: nil),
            Figure(label: "Monthly cap", kind: .limit, window: .spend, percentUsed: 60, resetAt: spendReset, value: nil),
            Figure(label: "Weekly window", kind: .limit, window: .weekly, percentUsed: 46, resetAt: weekReset, value: nil),
            Figure(label: "Sonnet 4.6", kind: .limit, window: .perModel, percentUsed: 12, resetAt: weekReset, value: nil),
            Figure(label: "Allowance left", kind: .allowance, window: nil, percentUsed: nil, resetAt: nil, value: .string("12")),
            Figure(label: "Unmeasured window", kind: .limit, window: .weekly, percentUsed: nil, resetAt: weekReset, value: nil),
        ]
        let reading = CredentialReading(
            credentialID: UUID(), observedAt: now, state: .ok, toolVersion: nil,
            figures: figures, resets: [Reset(count: 2, kind: .fiveHour, expiresAt: nil)])
        let row = makeRow(reading: reading)

        #expect(row.providerGroup == .anthropic)
        #expect(row.primaryLimitMetrics.map(\.label) == ["Weekly", "5-hour", "Monthly cap"])
        #expect(row.perModelLimitMetrics.map(\.label) == ["Opus 4.6", "Sonnet 4.6"])
        #expect(row.limitMetrics.map(\.label) == ["Weekly", "5-hour", "Monthly cap", "Opus 4.6", "Sonnet 4.6"])
        #expect(row.limitMetrics.map(\.percentText) == ["46%", "22%", "60%", "34%", "12%"])
        #expect(row.limitMetrics.map { $0.resetText.map(flat) } == [
            "11 PM", "4:15 PM", "Nov 26, 9 AM", "11 PM", "11 PM",
        ])
        #expect(row.secondaryFigures.map(\.label) == ["Lifetime tokens", "Allowance left", "Unmeasured window"])
        #expect(row.secondaryFigures.map(\.value) == ["0", "12", nil])
        #expect(row.resetsBadge == "Resets: 2 5-hour")
    }

    @Test("concise labels apply only to standard Weekly/Week and 5-hour labels")
    func conciseLabels() {
        let reading = CredentialReading(
            credentialID: UUID(), observedAt: now, state: .ok, toolVersion: nil,
            figures: [
                Figure(label: "Week", kind: .limit, window: .weekly, percentUsed: 10, resetAt: nil, value: nil),
                Figure(label: "5-hour", kind: .limit, window: .fiveHour, percentUsed: 20, resetAt: nil, value: nil),
                Figure(label: "Weekly", kind: .limit, window: .weekly, percentUsed: 30, resetAt: nil, value: nil),
                Figure(label: "Custom 7-day", kind: .limit, window: .weekly, percentUsed: 40, resetAt: nil, value: nil),
                Figure(label: "Five-hour session", kind: .limit, window: .fiveHour, percentUsed: 50, resetAt: nil, value: nil),
            ],
            resets: nil)
        let row = makeRow(reading: reading)
        #expect(row.primaryLimitMetrics.map(\.label) == [
            "Weekly", "Weekly", "Custom 7-day", "5-hour", "Five-hour session",
        ])
    }

    @Test("color thresholds and NaN/infinite/out-of-range percentage clamping are safe")
    func thresholdsAndClamping() {
        #expect(UsageTone(percent: 0) == .ok)
        #expect(UsageTone(percent: 74.9) == .ok)
        #expect(UsageTone(percent: 75.0) == .warn)
        #expect(UsageTone(percent: 94.9) == .warn)
        #expect(UsageTone(percent: 95.0) == .stop)
        #expect(UsageTone(percent: 100.0) == .stop)

        let figures = [
            Figure(label: "Weekly", kind: .limit, window: .weekly, percentUsed: -12, resetAt: nil, value: nil),
            Figure(label: "5-hour", kind: .limit, window: .fiveHour, percentUsed: 135, resetAt: nil, value: nil),
            Figure(label: "Opus", kind: .limit, window: .perModel, percentUsed: .nan, resetAt: nil, value: nil),
            Figure(label: "Sonnet", kind: .limit, window: .perModel, percentUsed: .infinity, resetAt: nil, value: nil),
            Figure(label: "Haiku", kind: .limit, window: .perModel, percentUsed: -.infinity, resetAt: nil, value: nil),
        ]
        let row = makeRow(reading: CredentialReading(
            credentialID: UUID(), observedAt: now, state: .ok, toolVersion: nil, figures: figures, resets: nil))
        #expect(row.limitMetrics.map(\.clampedPercent) == [0, 100, 0, 100, 0])
        #expect(row.limitMetrics.allSatisfy { $0.clampedPercent.isFinite })
        #expect(row.limitMetrics.map(\.percentText) == ["0%", "100%", "0%", "100%", "0%"])
        #expect(row.limitMetrics.map(\.tone) == [.ok, .stop, .ok, .stop, .ok])
    }

    @Test("status dot tone, Limit pill, resets badge grouping, and accessibility strings follow spec")
    func statusToneLimitPillAndAccessibility() {
        let resetAt = TaskScreenFixtures.date(19, 15, 40)
        let limited = makeRow(
            provider: .codex,
            limitedSince: now.addingTimeInterval(-60),
            limitedUntil: resetAt,
            reading: CredentialReading(
                credentialID: UUID(), observedAt: now, state: .ok, toolVersion: nil,
                figures: [Figure(label: "Weekly window", kind: .limit, window: .weekly, percentUsed: 84, resetAt: resetAt, value: nil)],
                resets: [
                    Reset(count: 1, kind: .full, expiresAt: resetAt),
                    Reset(count: 1, kind: .full, expiresAt: resetAt.addingTimeInterval(3600)),
                ]))
        #expect(limited.isLimited)
        #expect(flat(limited.limitPill ?? "") == "Limit · 3:40 PM")
        #expect(limited.statusTone == .stop)
        #expect(limited.resetsBadge == "Resets: 2 full")

        let warning = makeRow(
            reading: CredentialReading(
                credentialID: UUID(), observedAt: now, state: .ok, toolVersion: nil,
                figures: [Figure(label: "Weekly", kind: .limit, window: .weekly, percentUsed: 80, resetAt: nil, value: nil)],
                resets: []))
        #expect(!warning.isLimited)
        #expect(warning.limitPill == nil)
        #expect(warning.statusTone == .warn)
        #expect(warning.resetsBadge == "Resets: 0")

        let noReading = makeRow(reading: nil)
        #expect(!noReading.hasReading)
        #expect(noReading.limitMetrics.isEmpty)
        #expect(noReading.statusTone == .ok)
        #expect(noReading.resetsBadge == "Resets: —")

        let token = makeRow(
            kind: .apiToken, provider: .openrouter, plan: nil, email: nil,
            reading: CredentialReading(
                credentialID: UUID(), observedAt: now, state: .ok, toolVersion: nil,
                figures: [Figure(label: "Spending limit", kind: .limit, window: .spend, percentUsed: 40, resetAt: nil, value: nil)],
                resets: []))
        #expect(token.resetsBadge == nil)
        #expect(token.providerGroup == .openrouter)

        for metric in limited.limitMetrics {
            #expect(BannedTerms.found(in: metric.accessibilityValue).isEmpty)
            #expect(metric.accessibilityValue.contains("84%"))
        }
    }

    // MARK: Rendering & HostedViewProbe verification

    @Test("Option C renders all provider cards, empty-reading fallback, and secondary figures cleanly in light and dark")
    func rendersOptionCCards() throws {
        let weekReset = TaskScreenFixtures.date(26, 23, 0)
        let fiveHourReset = TaskScreenFixtures.date(19, 16, 15)
        let rows: [CredentialRow] = [
            makeRow(
                provider: .claude, name: "Claude Main", plan: "Max", email: "owner@example.invalid",
                reading: CredentialReading(
                    credentialID: UUID(), observedAt: now, state: .ok, toolVersion: nil,
                    figures: [
                        Figure(label: "Weekly window", kind: .limit, window: .weekly, percentUsed: 46, resetAt: weekReset, value: nil),
                        Figure(label: "5-hour window", kind: .limit, window: .fiveHour, percentUsed: 22, resetAt: fiveHourReset, value: nil),
                        Figure(label: "Opus 4.6", kind: .limit, window: .perModel, percentUsed: 34, resetAt: weekReset, value: nil),
                        Figure(label: "Sonnet 4.6", kind: .limit, window: .perModel, percentUsed: 12, resetAt: weekReset, value: nil),
                    ],
                    resets: [Reset(count: 2, kind: .fiveHour, expiresAt: nil)])),
            makeRow(
                provider: .codex, name: "Codex Work", plan: "Pro", email: "owner@example.invalid",
                limitedSince: now.addingTimeInterval(-60), limitedUntil: TaskScreenFixtures.date(19, 15, 40),
                reading: CredentialReading(
                    credentialID: UUID(), observedAt: now, state: .ok, toolVersion: nil,
                    figures: [
                        Figure(label: "Weekly window", kind: .limit, window: .weekly, percentUsed: 84, resetAt: weekReset, value: nil),
                        Figure(label: "5-hour window", kind: .limit, window: .fiveHour, percentUsed: 100, resetAt: TaskScreenFixtures.date(19, 15, 40), value: nil),
                        Figure(label: "GPT-5.4-Codex", kind: .limit, window: .perModel, percentUsed: 88, resetAt: weekReset, value: nil),
                        Figure(label: "Lifetime tokens", kind: .activity, window: nil, percentUsed: nil, resetAt: nil, value: .number(0)),
                    ],
                    resets: [Reset(count: 1, kind: .weekly, expiresAt: nil)])),
            makeRow(provider: .gemini, name: "Gemini", plan: "AI Pro", reading: nil),
            makeRow(provider: .grok, name: "Grok Build", plan: "SuperGrok", state: .signedOut, reading: nil),
            makeRow(
                kind: .apiToken, provider: .openrouter, name: "Router", plan: nil, email: nil,
                reading: CredentialReading(
                    credentialID: UUID(), observedAt: now, state: .ok, toolVersion: nil,
                    figures: [
                        Figure(label: "Spending limit", kind: .limit, window: .spend, percentUsed: 52, resetAt: weekReset, value: nil),
                        Figure(label: "Left, in US dollars", kind: .allowance, window: nil, percentUsed: nil, resetAt: nil, value: .number(4.8)),
                    ],
                    resets: nil),
                model: "x-ai/grok-4.7", runSpendCeiling: "2.50"),
        ]

        let model = CredentialsModel(
            api: FakeOwnerAPI(), noteRead: { _ in }, now: { now },
            calendar: clock.calendar, locale: clock.locale, helper: FakeAppRuntime().helper)
        let list = VStack(spacing: 10) {
            ForEach(rows) { row in
                CredentialRowView(row: row, model: model, rename: {})
            }
        }
        .padding(12)

        for scheme in [ColorScheme.light, .dark] {
            #expect(AgentFixtures.draws(list.environment(\.colorScheme, scheme), width: 640, height: 960))
        }

        // Divider rule: present only when both primary and per-model rows exist.
        let modelsOnly = makeRow(reading: CredentialReading(
            credentialID: UUID(), observedAt: now, state: .ok, toolVersion: nil,
            figures: [Figure(label: "Opus 4.6", kind: .limit, window: .perModel, percentUsed: 15, resetAt: nil, value: nil)],
            resets: nil))
        #expect(modelsOnly.primaryLimitMetrics.isEmpty && !modelsOnly.perModelLimitMetrics.isEmpty)
        #expect(AgentFixtures.draws(CredentialRowView(row: modelsOnly, model: model, rename: {}), width: 560, height: 120))

        let primaryOnly = makeRow(
            provider: .grok,
            reading: CredentialReading(
                credentialID: UUID(), observedAt: now, state: .ok, toolVersion: nil,
                figures: [
                    Figure(label: "Weekly window", kind: .limit, window: .weekly, percentUsed: 18, resetAt: nil, value: nil),
                    Figure(label: "5-hour window", kind: .limit, window: .fiveHour, percentUsed: 9, resetAt: nil, value: nil),
                ],
                resets: []))
        #expect(!primaryOnly.primaryLimitMetrics.isEmpty && primaryOnly.perModelLimitMetrics.isEmpty)
        #expect(AgentFixtures.draws(CredentialRowView(row: primaryOnly, model: model, rename: {}), width: 560, height: 140))

        // Unavailable, stale age, and long-name states render cleanly.
        let staleUnavailable = CredentialRow(
            CredentialWithReading(
                credential: Credential(
                    id: UUID(), kind: .login, provider: .codex,
                    name: "Very Long Account Name That Truncates Gracefully",
                    plan: "Pro", accountEmail: "owner@example.invalid", state: .active, position: 1),
                reading: CredentialReading(
                    credentialID: UUID(), observedAt: now.addingTimeInterval(-3600),
                    state: .unavailable, toolVersion: "codex 9.8.7", figures: [], resets: nil)),
            now: now, calendar: clock.calendar, locale: clock.locale, testedVersions: ["v0.1.2"])
        #expect(staleUnavailable.ageLine != nil)
        #expect(staleUnavailable.readingLine != nil)
        #expect(AgentFixtures.draws(CredentialRowView(row: staleUnavailable, model: model, rename: {}), width: 560, height: 160))

        let probe = HostedViewProbe(
            CredentialRowView(row: rows[1], model: model, rename: {}),
            width: 560, height: 220)
        let ocr = try probe.text()
        #expect(ocr.contains("codex work"))
        #expect(ocr.contains("weekly"))
        #expect(ocr.contains("5-hour"))
        #expect(ocr.contains("84%"))
        #expect(ocr.contains("100%"))
        #expect(ocr.contains("lifetime tokens"))

        let waitingProbe = HostedViewProbe(
            CredentialRowView(row: rows[2], model: model, rename: {}),
            width: 560, height: 140)
        let waitingText = try waitingProbe.text()
        #expect(waitingText.contains("reading usage"))
        #expect(!waitingText.contains("0%"))
    }
}
