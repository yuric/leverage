import AppKit
import Foundation
import LeverageKit
import LeverageTestSupport
import SwiftUI
import Testing

@testable import LeverageApp

private typealias Fixtures = AgentFixtures

/// The Handoff tab "has no switch for any rule" (PRD, Credentials
/// acceptance). The copy tests pin the eight sentences; these tests look for
/// a switch in three places, because no single one sees everything:
///
/// - the SwiftUI structure of the real tab, from its body's type, which names
///   every control a view is built from;
/// - the AppKit views the tab is hosted in, where a native toggle, checkbox,
///   menu or segmented control would be an `NSControl`;
/// - the tab's own source files, because a row's view is private and a unit
///   test cannot read its accessibility tree: SwiftUI builds that tree only
///   for assistive technology, and an offscreen host answers an empty one.
///
/// The only control the tab may hold is the pair of move buttons in each
/// row: reordering is the one thing the owner can change.
@MainActor
@Suite("Handoff tab has no switch")
struct HandoffTabNoSwitchTests {
    private let now = Date(timeIntervalSince1970: 1_780_000_600)
    private static var windows: [NSWindow] = []

    /// SwiftUI types that put an on/off or a choice in front of the owner.
    static let choiceControls = [
        "Toggle", "Picker", "Menu", "Slider", "Stepper", "DisclosureGroup", "TextField", "SecureField",
        "TextEditor", "ColorPicker", "DatePicker", "TabView", "ControlGroup", "Gauge",
    ]

    private static let repository: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()

    private func loadedModel(accounts: Int = 2) async -> HandoffModel {
        let owner = FakeOwnerAPI()
        let list = [
            Fixtures.account(Fixtures.loginID, name: "Personal", position: 1),
            Fixtures.account(Fixtures.secondLoginID, name: "Team", provider: .codex, position: 2),
        ].prefix(accounts)
        owner.script {
            $0.credentials = { CredentialsList(credentials: Array(list), asOfSeq: 11) }
            $0.seats = { SeatsList(seats: [], asOfSeq: 12) }
        }
        let at = now
        let model = HandoffModel(
            api: owner, noteRead: { _ in }, now: { at }, calendar: Fixtures.utc, locale: Fixtures.usEnglish)
        await model.load()
        return model
    }

    /// The tab, laid out in a window, so its AppKit views exist.
    private func host(_ model: HandoffModel) -> NSHostingView<AnyView> {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: AnyView(HandoffContent(model: model).frame(width: 900, height: 900)))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 900), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        for _ in 0..<10 { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        Self.windows.append(window)
        return host
    }

    private func appKitControls(in view: NSView) -> [String] {
        var found: [String] = []
        if view is NSControl { found.append(String(describing: type(of: view))) }
        for child in view.subviews { found += appKitControls(in: child) }
        return found
    }

    /// The generic type the tab's body is built from, for example
    /// `Toggle<Text>`; the string names every view and modifier in it.
    private func structure(_ model: HandoffModel) -> String {
        String(reflecting: type(of: HandoffContent(model: model).body))
    }

    /// Whether `name` appears in `text` as a type name of its own: `Toggle` in
    /// `SwiftUI.Toggle<...>`, but not in `ToggleStyle` or `MyToggle`.
    static func names(_ text: String, type name: String) -> Bool {
        text.range(of: "(?<![A-Za-z0-9_])\(name)(?![A-Za-z0-9_])", options: .regularExpression) != nil
    }

    // MARK: structure

    @Test("the tab's structure holds the order and the rules and no toggle, picker, menu or other choice")
    func structureHasNoChoiceControl() async {
        let model = await loadedModel()
        let text = structure(model)
        // The search sees what the tab is built from.
        #expect(text.contains("HandoffRowView"), "\(text)")
        #expect(text.contains("ForEach"), "\(text)")
        // The rules are drawn by their own list, over the eight sentences of copy.
        #expect(text.contains("element: LeverageApp.HandoffCopy"), "the rules section is missing: \(text)")
        for name in Self.choiceControls {
            #expect(!Self.names(text, type: name), "the tab is built with a \(name)")
        }
        // Outside the rows of the order there is no button at all.
        #expect(!Self.names(text, type: "Button"), "a button outside a row of the order")
    }

    @Test("the name search tells a control from a longer name that contains it")
    func nameSearch() {
        #expect(Self.names("VStack<TupleView<(Text, SwiftUI.Toggle<Text>)>>", type: "Toggle"))
        #expect(!Self.names("ModifiedContent<Text, _ToggleStyleModifier>", type: "Toggle"))
        #expect(!Self.names("MyToggle", type: "Toggle"))
    }

    // MARK: what is drawn

    private static func plain(_ text: String) -> String {
        text.lowercased().filter { $0.isLetter || $0.isNumber || $0 == " " }
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    @Test("drawn, the tab shows the order and each of the eight rules, numbered, and no rule is offered to change")
    func drawsTheRules() async throws {
        let model = await loadedModel()
        let probe = HostedViewProbe(HandoffContent(model: model), width: 900, height: 1400)
        let seen = Self.plain(try probe.text())
        #expect(seen.contains("handoff order"), "\(seen)")
        #expect(seen.contains("claude personal") && seen.contains("codex team"), "\(seen)")
        #expect(seen.contains("run by code the same way every time"), "\(seen)")
        for (index, rule) in HandoffCopy.rules.enumerated() {
            // The first words of each sentence: text recognition reads a long line loosely.
            let head = Self.plain(rule.text).split(separator: " ").prefix(5).joined(separator: " ")
            #expect(seen.contains(head), "rule \(index + 1) is not drawn: \(head)")
        }
        // Each rule is a sentence; nothing in the drawn text offers to turn one off.
        for word in ["turn off", "turn on", "disable", "enable"] {
            #expect(!seen.contains(word), "\(word)")
        }
    }

    // MARK: AppKit

    @Test("hosted, the tab has no native control of its own: only its scroll bars", arguments: [0, 2])
    func hostedControls(accounts: Int) async throws {
        let model = await loadedModel(accounts: accounts)
        let controls = appKitControls(in: host(model))
        #expect(controls.allSatisfy { $0 == "NSScroller" }, "\(accounts) accounts: \(controls)")
    }

    // MARK: source

    private static func source(_ file: String) throws -> String {
        try String(
            contentsOf: repository.appending(path: "mac/Sources/LeverageApp/Handoff/\(file)"), encoding: .utf8)
    }

    /// Source with its comments taken out, so a word in a comment is not read as code.
    private static func code(_ file: String) throws -> String {
        try source(file).split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            guard let range = line.range(of: "//") else { return String(line) }
            return String(line[..<range.lowerBound])
        }.joined(separator: "\n")
    }

    @Test("the tab's source builds no choice control, and its one button kind sits in the account rows")
    func sourceHasNoSwitch() throws {
        let files = try FileManager.default.contentsOfDirectory(
            atPath: Self.repository.appending(path: "mac/Sources/LeverageApp/Handoff").path
        ).filter { $0.hasSuffix(".swift") }
        try #require(files.contains("HandoffView.swift"))
        for file in files {
            let text = try Self.code(file)
            for name in Self.choiceControls {
                #expect(!Self.names(text, type: name), "\(file) uses \(name)")
            }
            #expect(!text.contains(".toggleStyle"), "\(file)")
        }
        let view = try Self.code("HandoffView.swift")
        let rowStart = try #require(view.range(of: "struct HandoffRowView"))
        let rowEnd = try #require(view.range(of: "struct HandoffDrop"))
        let row = String(view[rowStart.lowerBound..<rowEnd.lowerBound])
        let outside = String(view[..<rowStart.lowerBound]) + String(view[rowEnd.lowerBound...])
        // The one button is the move button, made for the rows of the order.
        #expect(row.matches(of: /\bButton\s*[({]/).count == 1)
        #expect(outside.matches(of: /\bButton\s*[({]/).isEmpty, "a button outside a row of the order")
        #expect(row.contains("moveButton(.moveUp"))
        #expect(row.contains("moveButton(.moveDown"))
        #expect(!outside.contains("moveButton("), "a reorder control outside the rows")
    }

    @Test("the model has nothing a switch could set, and the rules are the eight sentences of text")
    func modelHasNoRuleState() throws {
        let model = try Self.source("HandoffModel.swift")
        for word in ["isOn", "ruleEnabled", "setRule", "toggleRule", "disableRule", "enableRule"] {
            #expect(!model.contains(word), "HandoffModel.swift has \(word)")
        }
        #expect(HandoffCopy.rules.count == 8)
    }
}
