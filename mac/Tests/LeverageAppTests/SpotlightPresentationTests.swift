import AppKit
import Carbon.HIToolbox
import Foundation
import LeverageKit
import LeverageTestSupport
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

    /// Whether the presenter is really on screen: a popover's own window,
    /// or a sheet, dialog or alert attached to the window.
    private func isDisplayed(_ kind: Kind, over window: NSWindow) -> Bool {
        if kind == .popover {
            return NSApp.windows.contains { $0.isVisible && String(describing: type(of: $0)).contains("Popover") }
        }
        return window.attachedSheet != nil
    }

    @Test("OB-34 the spotlight steps aside while a presenter of each kind is shown and returns once it closes",
          arguments: Kind.allCases)
    func eachPresenterHidesTheSpotlight(kind: Kind) async throws {
        let context = await checklistContext()
        try #require(context.setup.presentation == .checklist)
        #expect(noteShows(context), "the note shows before anything is open")
        let shown = Shown()
        let (window, host) = ProbeWindow.host(Holder(kind: kind, shown: shown).environment(context))
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        #expect(!isDisplayed(kind, over: window))

        open(kind, shown, true)
        #expect(await ShellFixtures.eventually(timeout: .seconds(3)) { isDisplayed(kind, over: window) }, "\(kind) is shown")
        #expect(context.setup.isSheetOpen, "\(kind) reported open")
        #expect(!noteShows(context), "\(kind): no note while it is open")

        open(kind, shown, false)
        #expect(await ShellFixtures.eventually(timeout: .seconds(3)) {
            !isDisplayed(kind, over: window) && !context.setup.isSheetOpen
        }, "\(kind) closed and reported closed")
        #expect(noteShows(context), "\(kind): the note returns once it closes")
    }

    /// A sheet that asks to remove something before it closes.
    struct NestedSheet: View {
        let context: ScreenContext
        @Bindable var shown: Shown

        var body: some View {
            Color.clear.frame(width: 200, height: 200)
                .spotlightSheet(isPresented: $shown.other) {
                    Text(verbatim: "Outer")
                        .frame(width: 240, height: 160)
                        .spotlightConfirmationDialog("Remove?", isPresented: $shown.open, titleVisibility: .visible) {
                            Button("Remove", role: .destructive) {}
                            Button("Keep", role: .cancel) {}
                        }
                        .environment(context)
                }
        }
    }

    /// The first button titled `title` in `window`'s views.
    private func button(_ title: String, in window: NSWindow) -> NSButton? {
        func find(_ view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.title == title { return button }
            return view.subviews.lazy.compactMap(find).first
        }
        return window.contentView.flatMap(find)
    }

    @Test("OB-34 a confirmation inside a sheet: closing the confirmation keeps the spotlight aside until the sheet closes")
    func confirmationInsideASheet() async throws {
        let context = await checklistContext()
        let shown = Shown()
        let (window, host) = ProbeWindow.host(NestedSheet(context: context, shown: shown).environment(context))
        defer { window.close() }
        host.layoutSubtreeIfNeeded()

        shown.other = true
        #expect(await ShellFixtures.eventually(timeout: .seconds(3)) { window.attachedSheet != nil }, "the sheet is shown")
        let outer = try #require(window.attachedSheet)
        shown.open = true
        #expect(await ShellFixtures.eventually(timeout: .seconds(3)) { outer.attachedSheet != nil },
                "the confirmation is shown over the sheet")
        #expect(await ShellFixtures.eventually(timeout: .seconds(3)) { context.setup.openSheets.count == 2 },
                "both presenters report open: \(context.setup.openSheets.count)")
        #expect(!noteShows(context))

        // Keep, pressed as the owner presses it.
        let dialog = try #require(outer.attachedSheet)
        let keep = try #require(button("Keep", in: dialog), "the confirmation's Keep button")
        keep.performClick(nil)
        #expect(await ShellFixtures.eventually(timeout: .seconds(3)) { outer.attachedSheet == nil && !shown.open },
                "the confirmation closed through its button")
        #expect(await ShellFixtures.eventually(timeout: .seconds(3)) { context.setup.openSheets.count == 1 })
        #expect(window.attachedSheet != nil, "the sheet is still shown")
        #expect(!noteShows(context), "no note while the sheet is still open")

        shown.other = false
        #expect(await ShellFixtures.eventually(timeout: .seconds(3)) {
            window.attachedSheet == nil && !context.setup.isSheetOpen
        })
        #expect(noteShows(context), "the note returns once the sheet closes")
    }

    @Test("OB-34 the command menu hides the spotlight when Command-K opens it, and Escape brings it back")
    func commandMenuHidesTheSpotlight() async throws {
        let context = await checklistContext()
        let (window, host) = ProbeWindow.host(
            CommandMenuHost(context: context) { Color.clear.frame(width: 880, height: 580) }.environment(context),
            width: 880, height: 580)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        let monitor = try #require(descendant(MainWindowKeyMonitor.self, in: host))
        let handle = try #require(monitor.handle)
        #expect(noteShows(context))

        _ = handle(try key("k", code: kVK_ANSI_K, modifiers: .command, in: window), window)
        #expect(await ShellFixtures.eventually(timeout: .seconds(3)) { context.setup.isSheetOpen }, "the menu reported open")
        #expect(!noteShows(context))

        #expect(handle(try key("\u{1b}", code: kVK_Escape, in: window), window))
        #expect(await ShellFixtures.eventually(timeout: .seconds(3)) { !context.setup.isSheetOpen }, "the menu reported closed")
        #expect(noteShows(context))
    }

    enum ExportEnd: String, CaseIterable, Sendable {
        case cancelled, saved, failed
    }

    @Test("OB-34 Export Workspace's folder chooser and its alert hold the spotlight only while each is shown",
          arguments: ExportEnd.allCases)
    func exportModalsHoldTheSpotlight(end: ExportEnd) async throws {
        let context = await checklistContext()
        let parent = FileManager.default.temporaryDirectory.appending(path: "spotlight-export-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        let api = FakeOwnerAPI()
        api.script {
            if end == .failed {
                $0.workspaceExport = { throw TransportError(code: .unauthenticated, message: "made up") }
            } else {
                $0.workspaceExport = { WorkspaceExportTests.sample }
            }
        }
        var seen: [String] = []
        let setup = context.setup
        let modals = WorkspaceExportModals(
            chooseFolder: {
                seen.append("chooser open: \(setup.isSheetOpen)")
                return end == .cancelled ? nil : parent
            },
            reveal: { _ in seen.append("reveal") },
            show: { title, _, _ in seen.append("\(title) open: \(setup.isSheetOpen)") })
        #expect(noteShows(context))
        await WorkspaceExportFlow.run(api: api, setup: setup, modals: modals)

        switch end {
        case .cancelled:
            #expect(seen == ["chooser open: true"])
        case .saved:
            #expect(seen == ["chooser open: true", "reveal", "\(ExportCopy.savedTitle.text) open: true"])
        case .failed:
            #expect(seen == ["chooser open: true", "\(ExportCopy.failedTitle.text) open: true"])
        }
        #expect(!setup.isSheetOpen, "nothing holds the spotlight once the flow ends")
        #expect(noteShows(context))
    }

    private func descendant<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        (view as? T) ?? view.subviews.lazy.compactMap { descendant(type, in: $0) }.first
    }

    private func key(
        _ character: String, code: Int, modifiers: NSEvent.ModifierFlags = [], in window: NSWindow
    ) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: character, charactersIgnoringModifiers: character,
            isARepeat: false, keyCode: UInt16(code)))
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
