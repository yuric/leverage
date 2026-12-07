import AppKit
import Foundation
import Testing
import Vision

/// The app tests order windows in and read text only through
/// `TestWindowRendering.swift`, whose header says why a full run hangs
/// otherwise.
@Suite("Test window rendering")
@MainActor
struct TestWindowRenderingTests {
    private static let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    private static let helper = "TestWindowRendering.swift"

    /// Calls that order a window in with its animation, or run Vision with no
    /// time limit, with or without a receiver. Split so this file does not
    /// match itself. A line is matched even inside a comment, so the guard
    /// errs toward failing. Sheets are left out: attaching one starts no
    /// animation that keeps a worker.
    private static let unguarded = [
        "order" + "Back(", "order" + "Front(", "make" + "KeyAndOrderFront(", "orderFront" + "Regardless(",
        "order" + "Window(", "set" + "IsVisible(", "VNImage" + "RequestHandler(", "VNSequence" + "RequestHandler(",
    ]

    @Test("no app test orders a window in with its animation or runs text recognition without a time limit")
    func everyWindowAndRecognitionGoesThroughTheHelper() throws {
        let walker = try #require(FileManager.default.enumerator(at: Self.folder, includingPropertiesForKeys: nil))
        let files = walker.compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" && $0.lastPathComponent != Self.helper }
        #expect(files.count > 10)
        var found: [String] = []
        for file in files {
            let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false)
            for (index, line) in lines.enumerated() where Self.unguarded.contains(where: line.contains) {
                found.append("\(file.lastPathComponent):\(index + 1): \(line.trimmingCharacters(in: .whitespaces))")
            }
        }
        #expect(found.isEmpty, "use orderInWithoutAnimation() and RecognizedText.observations(in:): \(found)")
    }

    @Test("a window ordered in through the helper has no appearance animation")
    func helperTurnsTheAnimationOff() {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: -9000, y: -9000, width: 40, height: 40), styleMask: [.borderless],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.orderInWithoutAnimation()
        #expect(window.animationBehavior == .none)
        #expect(window.isVisible)
    }

    @Test("work that outlasts its limit is cancelled and fails instead of waiting, and its thread ends")
    func recognitionTimesOut() {
        let released = DispatchSemaphore(value: 0)
        let ended = DispatchSemaphore(value: 0)
        var cancelled = false
        #expect(throws: RecognizedText.TimedOut.self) {
            try RecognizedText.withTimeLimit(0.05, cancel: {
                cancelled = true
                released.signal()
            }) {
                // Stands in for a recognition that cannot get a worker; only the cancel lets it go.
                _ = released.wait(timeout: .now() + 30)
                ended.signal()
            }
        }
        #expect(cancelled)
        #expect(ended.wait(timeout: .now() + 10) == .success)
    }

    @Test("work that finishes within its limit returns its value and is not cancelled")
    func workWithinTheLimitReturns() throws {
        var cancelled = false
        #expect(try RecognizedText.withTimeLimit(10, cancel: { cancelled = true }) { 7 } == 7)
        #expect(!cancelled)
    }

    @Test("text recognition reads a drawn word")
    func recognitionReadsAWord() throws {
        let size = NSSize(width: 240, height: 80)
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSColor.white.setFill()
        NSRect(origin: .zero, size: size).fill()
        ("Leverage" as NSString).draw(at: NSPoint(x: 20, y: 20), withAttributes: [
            .font: NSFont.systemFont(ofSize: 32), .foregroundColor: NSColor.black,
        ])
        NSGraphicsContext.restoreGraphicsState()
        let image = try #require(bitmap.cgImage)
        let observations = try #require(try RecognizedText.observations(in: image))
        let words = observations.compactMap { $0.topCandidates(1).first?.string }
        #expect(words.contains("Leverage"), "recognized: \(words)")
    }
}
