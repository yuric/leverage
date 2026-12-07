import AppKit
import Foundation
import Testing

/// The app tests order windows in and read text only through
/// `TestWindowRendering.swift`, whose header says why a full run hangs
/// otherwise.
@Suite("Test window rendering")
@MainActor
struct TestWindowRenderingTests {
    private static let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    private static let helper = "TestWindowRendering.swift"

    /// Calls that order a window in with its animation, or run Vision with no
    /// time limit. Split so this file does not match itself.
    private static let unguarded = [
        "." + "orderBack(", "." + "orderFront(", "make" + "KeyAndOrderFront(", "orderFront" + "Regardless(",
        "VNImage" + "RequestHandler(",
    ]

    @Test("no app test orders a window in with its animation or runs text recognition without a time limit")
    func everyWindowAndRecognitionGoesThroughTheHelper() throws {
        let files = try FileManager.default.contentsOfDirectory(at: Self.folder, includingPropertiesForKeys: nil)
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

    @Test("text recognition that outlasts its limit fails instead of waiting")
    func recognitionTimesOut() throws {
        let image = try #require(CGContext(
            data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage())
        #expect(throws: RecognizedText.TimedOut.self) {
            try RecognizedText.observations(in: image, limit: 0)
        }
    }
}
