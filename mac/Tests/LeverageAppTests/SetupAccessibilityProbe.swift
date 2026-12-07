import AppKit
import SwiftUI

/// Reads what a hosted SwiftUI view shows through the accessibility tree, and
/// presses its controls, so a test sees what the owner sees and can click.
/// SwiftUI's nodes are plain `NSObject`s that answer the accessibility
/// selectors, so they are read through key-value coding.
@MainActor
enum AXProbe {
    /// SwiftUI builds its accessibility tree only for an assistive client.
    static func enableAccessibility() {
        _ = NSApplication.shared
        NSApp.accessibilitySetValue(true as NSNumber, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
        NSApp.accessibilitySetValue(true as NSNumber, forAttribute: NSAccessibility.Attribute(rawValue: "AXManualAccessibility"))
    }

    private static func value(_ key: String, of object: NSObject) -> Any? {
        guard object.responds(to: Selector(key)) else { return nil }
        return object.value(forKey: key)
    }

    /// Every element under `root`, depth first.
    static func all(in root: NSObject, depth: Int = 0) -> [NSObject] {
        guard depth < 40 else { return [] }
        var children = (value("accessibilityChildren", of: root) as? [Any] ?? []).compactMap { $0 as? NSObject }
        if let view = root as? NSView {
            children += view.subviews.filter { sub in !children.contains { $0 === sub } }
        }
        return children.flatMap { [$0] + all(in: $0, depth: depth + 1) }
    }

    static func label(_ element: NSObject) -> String? { value("accessibilityLabel", of: element) as? String }
    static func title(_ element: NSObject) -> String? { value("accessibilityTitle", of: element) as? String }
    static func stringValue(_ element: NSObject) -> String? { value("accessibilityValue", of: element) as? String }
    static func role(_ element: NSObject) -> String? { value("accessibilityRole", of: element) as? String }

    static func text(of element: NSObject) -> String {
        [label(element), title(element), value("accessibilityValue", of: element) as? String]
            .compactMap { $0 }.joined(separator: " | ")
    }

    static func texts(in root: NSObject) -> [String] { all(in: root).map(text(of:)).filter { !$0.isEmpty } }

    /// A button or link whose label or title is exactly `label`.
    static func control(_ label: String, in root: NSObject) -> NSObject? {
        all(in: root).first {
            (Self.label($0) == label || title($0) == label)
                && ([NSAccessibility.Role.button.rawValue, NSAccessibility.Role.link.rawValue].contains(role($0) ?? ""))
        }
    }

    static func contains(_ text: String, in root: NSObject) -> Bool {
        texts(in: root).contains { $0.contains(text) }
    }

    static func isEnabled(_ element: NSObject) -> Bool { (value("isAccessibilityEnabled", of: element) as? Bool) ?? true }

    @discardableResult
    static func press(_ element: NSObject) -> Bool {
        guard element.responds(to: Selector(("accessibilityPerformPress"))) else { return false }
        return element.perform(Selector(("accessibilityPerformPress"))) != nil
    }
}

/// A window that is key for the test, over a hosted view.
@MainActor
final class ProbeWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var canBecomeKey: Bool { true }

    static func host<Content: View>(_ content: Content, width: CGFloat = 1000, height: CGFloat = 720)
        -> (ProbeWindow, NSHostingView<Content>) {
        AXProbe.enableAccessibility()
        let host = NSHostingView(rootView: content)
        let window = ProbeWindow(
            contentRect: NSRect(x: -9000, y: -9000, width: width, height: height), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderInWithoutAnimation()
        host.layoutSubtreeIfNeeded()
        return (window, host)
    }
}
