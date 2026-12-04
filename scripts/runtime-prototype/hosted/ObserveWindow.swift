import AppKit
import ApplicationServices
import Foundation

guard CommandLine.arguments.count == 3, let pid = Int32(CommandLine.arguments[1]),
      let app = NSRunningApplication(processIdentifier: pid),
      app.bundleIdentifier == "local.leverage.privateworkspace-rehearsal" else { exit(2) }
let phase = CommandLine.arguments[2]
if phase == "quit" { exit(app.terminate() ? EXIT_SUCCESS : EXIT_FAILURE) }
guard phase == "form" || phase == "board" else { exit(2) }
AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 1)
let root = AXUIElementCreateApplication(pid)
let title = "Private workspace verification task"
let allowed = Set(["Task board", "Add task", "Sign in"])
var labels = Set<String>()
var secureField = false
var fixtureCard = false
var nodes = 0
var errors = 0
var cutoffs = 0

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var result: CFTypeRef?
    switch AXUIElementCopyAttributeValue(element, name as CFString, &result) {
    case .success: return result
    case .attributeUnsupported, .noValue: return nil
    default: errors += 1; return nil
    }
}

func record(_ text: String) {
    if allowed.contains(text) { labels.insert(text) }
    // SwiftUI combines the task title with other card properties.
    if text.contains(title) { fixtureCard = true }
}

func visit(_ element: AXUIElement, depth: Int) {
    guard depth < 45, nodes < 2_000 else { cutoffs += 1; return }
    nodes += 1
    if attribute(element, kAXSubroleAttribute) as? String == kAXSecureTextFieldSubrole {
        secureField = true
        return
    }
    for key in [kAXTitleAttribute, kAXDescriptionAttribute] {
        if let text = attribute(element, key) as? String { record(text) }
    }
    // Text input values are never read or printed.
    if attribute(element, kAXRoleAttribute) as? String == kAXStaticTextRole,
       let text = attribute(element, kAXValueAttribute) as? String { record(text) }
    if let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement] {
        for child in children { visit(child, depth: depth + 1) }
    }
}

guard let windows = attribute(root, kAXWindowsAttribute) as? [AXUIElement], !windows.isEmpty else { exit(1) }
for window in windows { visit(window, depth: 0) }
let matched = phase == "form"
    ? secureField && labels.contains("Sign in") && labels.isDisjoint(with: ["Task board", "Add task"]) && !fixtureCard
    : !secureField && labels.isSuperset(of: ["Task board", "Add task"]) && fixtureCard
print("AX phase=\(phase) pid=\(pid) bundle=\(app.bundleIdentifier!) utc=\(Date().ISO8601Format()) windows=\(windows.count) nodes=\(nodes) secure_field=\(secureField) fixture_card=\(fixtureCard) errors=\(errors) cutoffs=\(cutoffs) labels=\(labels.sorted().joined(separator: ","))")
exit(matched && errors == 0 && cutoffs == 0 ? EXIT_SUCCESS : EXIT_FAILURE)
