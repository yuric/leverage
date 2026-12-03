import AppKit
import Foundation
import LeverageKit
import SwiftUI
import Testing

@testable import LeverageApp

/// OB-34 of docs/onboarding/PRD.md: the spotlight steps aside while a sheet
/// is open. Every way the app presents something over the window reports
/// itself to setup through one shared modifier, so a new sheet cannot
/// forget to.
@MainActor
@Suite("Spotlight presentation")
struct SpotlightPresentationTests {
    /// Each kind of presenter the shared modifier wraps.
    enum Kind: String, CaseIterable, Sendable {
        case sheet, sheetItem, popover, confirmation, confirmationPresenting, alert
    }

    struct Item: Identifiable { let id = UUID() }

    @Observable
    final class Shown {
        var open = false
        var item: Item?
        var other = false
        /// Whether the presenter is on screen at all.
        var mounted = true
    }

    /// The presenter while it is mounted.
    struct Holder: View {
        let kind: Kind
        let shown: Shown

        var body: some View {
            if shown.mounted {
                Presenter(kind: kind, shown: shown)
            } else {
                Color.clear
            }
        }
    }

    /// One presenter of each kind, and a second sheet beside it.
    struct Presenter: View {
        let kind: Kind
        @Bindable var shown: Shown

        var body: some View {
            presented
                .spotlightSheet(isPresented: $shown.other) { Text(verbatim: "Other") }
        }

        @ViewBuilder
        private var presented: some View {
            let base = Color.clear.frame(width: 200, height: 200)
            switch kind {
            case .sheet:
                base.spotlightSheet(isPresented: $shown.open) { Text(verbatim: "Sheet") }
            case .sheetItem:
                base.spotlightSheet(item: $shown.item) { _ in Text(verbatim: "Item") }
            case .popover:
                base.spotlightPopover(isPresented: $shown.open) { Text(verbatim: "Popover") }
            case .confirmation:
                base.spotlightConfirmationDialog("Remove?", isPresented: $shown.open, titleVisibility: .visible) {
                    Button("Remove", role: .destructive) {}
                } message: {
                    Text(verbatim: "Gone")
                }
            case .confirmationPresenting:
                base.spotlightConfirmationDialog(
                    "Remove?", isPresented: Binding(get: { shown.item != nil }, set: { if !$0 { shown.item = nil } }),
                    titleVisibility: .visible, presenting: shown.item
                ) { _ in
                    Button("Remove", role: .destructive) {}
                }
            case .alert:
                base.spotlightAlert("Note", isPresented: $shown.open) {
                    Button("OK") {}
                } message: {
                    Text(verbatim: "Body")
                }
            }
        }
    }

    private func open(_ kind: Kind, _ shown: Shown, _ value: Bool) {
        switch kind {
        case .sheetItem, .confirmationPresenting: shown.item = value ? Item() : nil
        default: shown.open = value
        }
    }

    /// A shell context whose setup is on the checklist with one login, so
    /// the spotlight has a note to show.
    private func checklistContext() async -> ScreenContext {
        let rig = ShellRig()
        rig.runtime.fakeSetupProgress.stored.value = .skipped
        rig.owner.script {
            $0.credentials = { SetupFixtures.oneLogin }
            $0.seats = { SeatsList(seats: [], asOfSeq: 4) }
            $0.board = { SetupFixtures.board([], asOfSeq: 4) }
        }
        let context = ScreenContext(
            owner: rig.owner, feed: EventFeed(owner: rig.owner),
            health: HealthLineModel(owner: rig.owner, helper: rig.runtime.helper), runtime: rig.runtime)
        await context.setup.load()
        return context
    }

    private func noteShows(_ context: ScreenContext) -> Bool {
        SetupGuide.visibleNote(context.setup, navigator: context.navigator) != nil
    }

    @Test("OB-34 the spotlight steps aside while a presenter of each kind is open and returns once it closes",
          arguments: Kind.allCases)
    func eachPresenterHidesTheSpotlight(kind: Kind) async throws {
        let context = await checklistContext()
        try #require(context.setup.presentation == .checklist)
        #expect(noteShows(context), "the note shows before anything is open")
        let shown = Shown()
        let (window, host) = ProbeWindow.host(Holder(kind: kind, shown: shown).environment(context))
        defer { window.close() }
        host.layoutSubtreeIfNeeded()

        open(kind, shown, true)
        #expect(await ShellFixtures.eventually(timeout: .seconds(3)) { context.setup.isSheetOpen }, "\(kind) reported open")
        #expect(!noteShows(context), "\(kind): no note while it is open")

        open(kind, shown, false)
        #expect(await ShellFixtures.eventually(timeout: .seconds(3)) { !context.setup.isSheetOpen }, "\(kind) reported closed")
        #expect(noteShows(context), "\(kind): the note returns once it closes")
    }

    @Test("OB-34 one presenter closing while another is still open keeps the spotlight aside")
    func twoPresenters() async throws {
        let context = await checklistContext()
        let shown = Shown()
        let (window, host) = ProbeWindow.host(Holder(kind: .confirmation, shown: shown).environment(context))
        defer { window.close() }
        host.layoutSubtreeIfNeeded()

        shown.other = true
        shown.open = true
        #expect(await ShellFixtures.eventually(timeout: .seconds(3)) { context.setup.isSheetOpen })
        shown.open = false
        try? await Task.sleep(for: .milliseconds(300))
        #expect(context.setup.isSheetOpen, "the other sheet is still open")
        shown.other = false
        #expect(await ShellFixtures.eventually(timeout: .seconds(3)) { !context.setup.isSheetOpen })
    }

    @Test("OB-34 a presenter that leaves the screen while open no longer holds the spotlight")
    func disappearingPresenter() async throws {
        let context = await checklistContext()
        let shown = Shown()
        let (window, host) = ProbeWindow.host(Holder(kind: .sheet, shown: shown).environment(context))
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        shown.open = true
        #expect(await ShellFixtures.eventually(timeout: .seconds(3)) { context.setup.isSheetOpen })
        shown.mounted = false
        #expect(await ShellFixtures.eventually(timeout: .seconds(3)) { !context.setup.isSheetOpen })
        #expect(noteShows(context))
    }

    // MARK: every presenter goes through the shared modifier

    private static let sources: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Sources/LeverageApp")

    /// Folders another track owns, whose presenters report with
    /// `setupSheetOpen` or sit on a task's page, where the spotlight is
    /// already aside. Each is listed with the reason it may present directly.
    private static let exempt: [String: String] = [
        "Credentials/": "reports with setupSheetOpen; owned by the Credentials track",
        "TaskPage/": "a task's page hides the spotlight (OB-34)",
        "Setup/Spotlight/SpotlightPresentation.swift": "the shared modifier itself",
    ]

    @Test("OB-34 no view in the app presents a sheet, popover, dialog or alert except through the shared modifier")
    func noPresenterBypassesTheModifier() throws {
        let pattern = try NSRegularExpression(
            pattern: #"\.(sheet|popover|confirmationDialog|alert|fullScreenCover|inspector)\s*\("#)
        let files = FileManager.default.enumerator(at: Self.sources, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []
        #expect(files.count > 50)
        var offenders: [String] = []
        for file in files {
            let relative = String(file.path.dropFirst(Self.sources.path.count + 1))
            if Self.exempt.keys.contains(where: { relative.hasPrefix($0) }) { continue }
            let code = LiteralScanner.code(of: try String(contentsOf: file, encoding: .utf8))
            let lines = code.components(separatedBy: "\n")
            for (number, line) in lines.enumerated()
            where pattern.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil {
                offenders.append("\(relative):\(number + 1): \(line.trimmingCharacters(in: .whitespaces))")
            }
        }
        #expect(offenders.isEmpty, "present through spotlightSheet and its siblings:\n\(offenders.joined(separator: "\n"))")
    }
}
