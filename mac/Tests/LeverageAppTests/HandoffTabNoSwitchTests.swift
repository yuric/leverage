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
/// a switch in four places, because no single one sees everything:
///
/// - the SwiftUI structure of the real tab, from its body's type, which names
///   every control a view is built from;
/// - the AppKit views the tab is hosted in, where a native toggle, checkbox,
///   menu or segmented control would be an `NSControl`;
/// - the drawn tab, read back as text, with the eight rules in full and in
///   order;
/// - the rows themselves, pressed across their whole width: a rule's row
///   does nothing, and an account row only moves.
///
/// A row's view is private and SwiftUI builds no accessibility tree in an
/// offscreen host, so the rows are tested by pressing them. The only control
/// the tab may hold is the pair of move buttons in each account row:
/// reordering is the one thing the owner can change.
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
        await loaded(accounts: accounts).model
    }

    /// The model, the server's calls, and the order the server was last asked for.
    private func loaded(accounts: Int = 2) async -> (model: HandoffModel, owner: FakeOwnerAPI, asked: Locked<[UUID]>) {
        let owner = FakeOwnerAPI()
        let asked = Locked<[UUID]>([])
        let list = [
            Fixtures.account(Fixtures.loginID, name: "Personal", position: 1),
            Fixtures.account(Fixtures.secondLoginID, name: "Team", provider: .codex, position: 2),
        ].prefix(accounts)
        owner.script {
            $0.credentials = { CredentialsList(credentials: Array(list), asOfSeq: 11) }
            $0.seats = { SeatsList(seats: [], asOfSeq: 12) }
            $0.reorderCredentials = { request, key in
                asked.value = request.order
                return .completed(nil, key: key.value, command: .reorderCredentials)
            }
        }
        let at = now
        let model = HandoffModel(
            api: owner, noteRead: { _ in }, now: { at }, calendar: Fixtures.utc, locale: Fixtures.usEnglish)
        await model.load()
        return (model, owner, asked)
    }

    /// The tab, laid out in a window, so its AppKit views exist.
    private func host(_ model: HandoffModel) -> NSHostingView<AnyView> {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: AnyView(HandoffContent(model: model).frame(width: 900, height: 900)))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 900), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.contentView = host
        window.orderInWithoutAnimation(front: true)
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

    @Test("drawn, the tab shows the order and each of the eight rules whole, numbered and in order")
    func drawsTheRules() async throws {
        let model = await loadedModel()
        let probe = HostedViewProbe(HandoffContent(model: model), width: 900, height: 1400)
        let seen = Self.plain(try probe.text())
        #expect(seen.contains("handoff order"), "\(seen)")
        #expect(seen.contains("claude personal") && seen.contains("codex team"), "\(seen)")
        try #require(HandoffCopy.rules.count == 8)
        // Each rule's whole sentence, after the one before it: a shortened rule or a swapped pair fails.
        var from = seen.startIndex
        for (index, rule) in HandoffCopy.rules.enumerated() {
            let sentence = Self.plain("\(index + 1) \(rule.text)")
            let found = seen.range(of: sentence, range: from..<seen.endIndex)
            #expect(found != nil, "rule \(index + 1) is not drawn whole and in order: \(sentence) in \(seen)")
            if let found { from = found.upperBound }
        }
        // Each rule is a sentence; nothing in the drawn text offers to turn one off.
        for word in ["turn off", "turn on", "disable", "enable"] {
            #expect(!seen.contains(word), "\(word)")
        }
    }

    @Test("pressing across a rule's row does nothing, and pressing an account row only moves it")
    func rowsAct() async throws {
        let (model, owner, asked) = await loaded()
        let probe = HostedViewProbe(HandoffContent(model: model), width: 900, height: 1400)
        let before = Self.plain(try probe.text())
        let lines = try probe.lines()
        owner.forgetCalls()
        // Every rule's row, along its whole width.
        for (index, rule) in HandoffCopy.rules.enumerated() {
            let head = Self.plain(rule.text).split(separator: " ").prefix(3).joined(separator: " ")
            let line = try #require(lines.first { Self.plain($0.text).contains(head) }, "rule \(index + 1): \(head)")
            for x in stride(from: 8.0, to: 890.0, by: 60.0) {
                try probe.click(at: NSPoint(x: x, y: line.center.y), settling: 0.03)
            }
        }
        #expect(owner.calls.isEmpty, "a press on a rule's row sent \(owner.calls.map(\.operation))")
        #expect(Self.plain(try probe.text()) == before, "a press on a rule's row changed the tab")

        // The second account's row: a press on its move control moves it up, and nothing else is sent.
        let names = model.rows.map(\.name)
        try #require(names.count == 2)
        let second = try #require(lines.first { Self.plain($0.text).contains(Self.plain(names[1])) })
        // The name sits above the middle of the row, where the move controls are centered.
        scan: for dy in [-10.0, 0.0, -20.0, 10.0] {
            for x in stride(from: 880.0, to: 700.0, by: -8.0) {
                try probe.click(at: NSPoint(x: x, y: second.center.y + dy), settling: 0.03)
                if owner.calls.contains(where: { $0.operation == .reorderCredentials }) { break scan }
            }
        }
        // The rows move at once, before the server is asked, so the wait is
        // for the server's call too: the fake records the call before it runs
        // the scripted answer that notes the order.
        let moved = [Fixtures.secondLoginID, Fixtures.loginID]
        try #require(
            await ShellFixtures.eventually { model.rows.map(\.name) == [names[1], names[0]] && asked.value == moved },
            "the move control moved nothing: \(model.rows.map(\.name)), the server was asked for \(asked.value)")
        #expect(Set(owner.calls.map(\.operation)) == [.reorderCredentials], "\(owner.calls.map(\.operation))")
    }

    // MARK: AppKit

    @Test("hosted, the tab has no native control of its own: only its scroll bars", arguments: [0, 2])
    func hostedControls(accounts: Int) async throws {
        let model = await loadedModel(accounts: accounts)
        let controls = appKitControls(in: host(model))
        #expect(controls.allSatisfy { $0 == "NSScroller" }, "\(accounts) accounts: \(controls)")
    }

    // MARK: model

    private static func source(_ file: String) throws -> String {
        try String(
            contentsOf: repository.appending(path: "mac/Sources/LeverageApp/Handoff/\(file)"), encoding: .utf8)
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
