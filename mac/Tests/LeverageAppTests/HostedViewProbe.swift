import AppKit
import SwiftUI
import Testing
import Vision

/// Keeps the test process alive when the last probe window closes.
@MainActor
private final class StayOpen: NSObject, NSApplicationDelegate {
    static let shared = StayOpen()
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply { .terminateCancel }
}

/// A view hosted in an offscreen window, drawn and read back as text, and
/// operated with mouse events. SwiftUI builds no accessibility tree for an
/// offscreen host, so a test finds a control by the text beside it, or by
/// trying points, and clicks it the way a person does.
@MainActor
final class HostedViewProbe {
    struct Line {
        let text: String
        /// The line's box, in window coordinates.
        let frame: NSRect
        /// Where the text is, in window coordinates (the origin at the lower left).
        let center: NSPoint
    }

    let window: NSWindow
    let host: NSHostingView<AnyView>
    let size: NSSize

    init(_ view: some View, width: CGFloat, height: CGFloat, scheme: ColorScheme = .light) {
        if NSApplication.shared.delegate == nil { NSApplication.shared.delegate = StayOpen.shared }
        size = NSSize(width: width, height: height)
        host = NSHostingView(rootView: AnyView(
            view.frame(width: width, height: height).environment(\.colorScheme, scheme).background(Color.white)))
        host.frame.size = size
        window = HostedViewProbeWindow(
            contentRect: NSRect(x: -9000, y: -9000, width: width, height: height), styleMask: [.borderless],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        window.makeKey()
        settle()
    }

    deinit {
        // Emptying the host first lets the views disappear: their tasks stop and their key monitors come off.
        MainActor.assumeIsolated { [host, window] in
            host.rootView = AnyView(EmptyView())
            host.layoutSubtreeIfNeeded()
            window.contentView = nil
            window.close()
        }
    }

    /// Lets the layout, the tasks the views start and the redraw finish.
    func settle(_ seconds: TimeInterval = 0.4) {
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
        host.layoutSubtreeIfNeeded()
    }

    /// Every AppKit control in the hosted view, top to bottom, whose class is named `className`.
    func controls(named className: String) -> [NSControl] {
        var found: [NSControl] = []
        func walk(_ view: NSView) {
            if let control = view as? NSControl, String(describing: type(of: control)) == className { found.append(control) }
            view.subviews.forEach(walk)
        }
        walk(host)
        return found.sorted { $0.convert($0.bounds, to: nil).midY > $1.convert($1.bounds, to: nil).midY }
    }

    /// Chooses the segment of a segmented control (a tab strip) by its label, as pressing it does.
    func choose(segment label: String) throws {
        var strips: [NSSegmentedControl] = []
        func walk(_ view: NSView) {
            if let strip = view as? NSSegmentedControl { strips.append(strip) }
            view.subviews.forEach(walk)
        }
        walk(host)
        let strip = try #require(
            strips.first { strip in (0..<strip.segmentCount).contains { strip.label(forSegment: $0) == label } },
            "no tab strip with \(label)")
        strip.selectedSegment = try #require((0..<strip.segmentCount).first { strip.label(forSegment: $0) == label })
        // The action a press sends, without the press's own tracking loop, which can stop the test process's run loop.
        strip.sendAction(strip.action, to: strip.target)
        settle()
    }

    /// Every view of a type in the hosted view.
    func views<View: NSView>(ofType type: View.Type) -> [View] {
        var found: [View] = []
        func walk(_ view: NSView) {
            if let match = view as? View { found.append(match) }
            view.subviews.forEach(walk)
        }
        walk(host)
        return found
    }

    /// What the hosted view draws, as the bytes of an image, to compare one drawing with another.
    func picture() throws -> Data {
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = host.bounds.size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return try #require(bitmap.representation(using: .png, properties: [:]))
    }

    /// The text on screen, line by line, from text recognition.
    func lines() throws -> [Line] {
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = host.bounds.size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let request = VNRecognizeTextRequest()
        request.recognitionLanguages = ["en-US"]
        try VNImageRequestHandler(cgImage: try #require(bitmap.cgImage)).perform([request])
        return (request.results ?? []).compactMap { observation in
            guard let text = observation.topCandidates(1).first?.string else { return nil }
            let box = observation.boundingBox
            return Line(
                text: text,
                frame: NSRect(
                    x: box.minX * size.width, y: box.minY * size.height, width: box.width * size.width,
                    height: box.height * size.height),
                center: NSPoint(x: box.midX * size.width, y: box.midY * size.height))
        }
    }

    /// The text on screen as one lowercase string with single spaces, so a
    /// sentence that wraps still matches.
    func text() throws -> String {
        try lines().sorted { $0.center.y > $1.center.y }.map(\.text).joined(separator: " ").lowercased()
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// A press and a release at `point`, in window coordinates. A switch tracks the mouse in a loop of
    /// its own, so it is pressed with `controls(named:)` and `performClick` instead.
    func click(at point: NSPoint, settling seconds: TimeInterval = 0.15) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            window.sendEvent(event)
        }
        settle(seconds)
    }

    /// Clicks the first line that contains `label`, ignoring case.
    func click(containing label: String) throws {
        let all = try lines()
        let line = try #require(
            all.first { $0.text.lowercased().contains(label.lowercased()) },
            "no \(label) on screen: \(all.map(\.text))")
        try click(at: line.center)
    }

    /// Clicks the first line whose text is `label`, ignoring case.
    func click(text label: String) throws {
        let all = try lines()
        let line = try #require(
            all.first { $0.text.lowercased() == label.lowercased() }, "no \(label) on screen: \(all.map(\.text))")
        try click(at: line.center)
    }
}

/// A window that takes events as the key window does, also on a machine nobody is using.
private final class HostedViewProbeWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var isKeyWindow: Bool { true }
}
