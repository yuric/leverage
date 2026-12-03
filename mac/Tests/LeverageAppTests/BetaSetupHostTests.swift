import AppKit
import Foundation
import SwiftUI
import Testing
import Vision

@testable import LeverageApp

/// A view hosted in an offscreen window, read by recognizing the text it
/// draws and driven with real mouse and key events, the way the owner uses
/// it. SwiftUI builds no accessibility tree for a window nobody inspects, so
/// the controls are found by what they say, not by an accessibility query.
@MainActor
final class BetaSetupHost {
    let window: NSWindow
    let host: NSHostingView<AnyView>
    let size: NSSize

    init(_ view: some View, width: CGFloat, height: CGFloat) {
        _ = NSApplication.shared
        size = NSSize(width: width, height: height)
        host = NSHostingView(rootView: AnyView(view.frame(width: width, height: height).background(Color.white).environment(\.colorScheme, .light)))
        window = BetaSetupWindow(
            contentRect: CGRect(x: -9000, y: -9000, width: width, height: height), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
    }

    func close() {
        if let sheet = window.attachedSheet { window.endSheet(sheet) }
        window.close()
    }

    /// The text lines the view draws, with their pictures' boxes (normalised, origin at the bottom left).
    private func lines(of view: NSView) throws -> [(text: VNRecognizedText, box: CGRect)] {
        view.layoutSubtreeIfNeeded()
        view.window?.displayIfNeeded()
        CATransaction.flush()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        view.layoutSubtreeIfNeeded()
        let scale: CGFloat = 3
        let bounds = view.bounds
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(bounds.width * scale), pixelsHigh: Int(bounds.height * scale),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = bounds.size
        view.cacheDisplay(in: bounds, to: bitmap)
        let request = VNRecognizeTextRequest()
        request.recognitionLanguages = ["en-US"]
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: try #require(bitmap.cgImage)).perform([request])
        return (request.results ?? []).compactMap { observation in
            observation.topCandidates(1).first.map { ($0, observation.boundingBox) }
        }
    }

    /// Where `pattern` (a regular expression, matched without regard to case) is drawn, in the
    /// normalised box of `view`.
    private func box(matching pattern: String, in view: NSView) throws -> CGRect? {
        let expression = try NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        let seen = try lines(of: view)
        for (recognized, _) in seen {
            let string = recognized.string
            let whole = NSRange(string.startIndex..., in: string)
            guard let match = expression.firstMatch(in: string, range: whole),
                  let range = Range(match.range, in: string),
                  let found = try? recognized.boundingBox(for: range)
            else { continue }
            return found.boundingBox
        }
        return nil
    }

    /// The topmost surface: an attached sheet when one is up, else the window.
    private var surface: NSView? { window.attachedSheet?.contentView ?? host }

    /// Whether `pattern` is drawn now (in the open sheet, when there is one).
    func shows(_ pattern: String) throws -> Bool {
        guard let surface else { return false }
        return try box(matching: pattern, in: surface) != nil
    }

    /// Every line drawn now, in the open sheet when there is one, joined with newlines.
    func recognizedText() throws -> String {
        guard let surface else { return "" }
        return try lines(of: surface).map(\.text.string).joined(separator: "\n")
    }

    /// Letters and digits only, lower case: OCR may misread a bar or a dash, never the words.
    static func skeleton(_ text: String) -> String { text.lowercased().filter { $0.isLetter || $0.isNumber } }

    /// Whether `pattern` is drawn in the window itself, behind any sheet.
    func windowShows(_ pattern: String) throws -> Bool { try box(matching: pattern, in: host) != nil }

    func waitToShow(_ pattern: String, timeout: Duration = .seconds(10)) async -> Bool {
        await ShellFixtures.eventually(timeout: timeout) { (try? shows(pattern)) == true }
    }

    func waitToHide(_ pattern: String, timeout: Duration = .seconds(10)) async -> Bool {
        await ShellFixtures.eventually(timeout: timeout) { (try? shows(pattern)) == false }
    }

    /// Presses the control that draws `pattern`, with a real mouse down and up.
    func click(_ pattern: String) throws {
        let target = try #require(window.attachedSheet ?? window)
        let surface = try #require(target.contentView)
        let found = try #require(try box(matching: pattern, in: surface), "nothing draws \(pattern)")
        let bounds = surface.bounds
        let fromTop = (1 - found.midY) * bounds.height
        let point = NSPoint(x: found.midX * bounds.width, y: surface.isFlipped ? fromTop : bounds.height - fromTop)
        let location = surface.convert(point, to: nil)
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: type, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: target.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        target.sendEvent(try event(.leftMouseDown))
        target.sendEvent(try event(.leftMouseUp))
    }

    /// A key chord to the window, as the owner types it.
    @discardableResult
    func key(_ character: String, code: UInt16, modifiers: NSEvent.ModifierFlags, in target: NSWindow? = nil) throws -> Bool {
        let window = target ?? self.window
        let event = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: character, charactersIgnoringModifiers: character.lowercased(), isARepeat: false,
            keyCode: code))
        return window.performKeyEquivalent(with: event)
    }
}

/// A test window can receive events although the Mac is locked or in the background.
private final class BetaSetupWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var canBecomeKey: Bool { true }
}
