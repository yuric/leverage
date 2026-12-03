import AppKit
import ApplicationServices
import Foundation

guard CommandLine.arguments.count == 3, let pid = Int32(CommandLine.arguments[1]),
      let application = NSRunningApplication(processIdentifier: pid),
      application.bundleIdentifier == "local.leverage.privateworkspace-rehearsal" else { exit(2) }
let phase = CommandLine.arguments[2]
guard phase == "form" || phase == "board" else { exit(2) }
let root = AXUIElementCreateApplication(pid)
AXUIElementSetMessagingTimeout(root, 1)
func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var result: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else { return nil }
    return result
}
let allowed = Set(["Task board", "Add task", "Sign in", "Private workspace verification task"])
var labels = Set<String>()
var secureField = false
var nodes = 0
func visit(_ element: AXUIElement, depth: Int) {
    guard depth < 30, nodes < 1000 else { return }
    nodes += 1
    let subrole = attribute(element, kAXSubroleAttribute) as? String
    if subrole == kAXSecureTextFieldSubrole { secureField = true; return }
    // Only inspect labels, never a text input's value or free-form contents.
    for key in [kAXTitleAttribute, kAXDescriptionAttribute] {
        if let text = attribute(element, key) as? String, allowed.contains(text) { labels.insert(text) }
    }
    if attribute(element, kAXRoleAttribute) as? String == kAXStaticTextRole,
       let text = attribute(element, kAXValueAttribute) as? String, allowed.contains(text) { labels.insert(text) }
    if let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement] {
        for child in children { visit(child, depth: depth + 1) }
    }
}
visit(root, depth: 0)
print("AX phase=\(phase) pid=\(pid) bundle=\(application.bundleIdentifier!) utc=\(Date().ISO8601Format()) nodes=\(nodes) secure_field=\(secureField) labels=\(labels.sorted().joined(separator: ","))")
let matched = phase == "form" ? secureField && labels.contains("Sign in")
    : !secureField && labels.isSuperset(of: ["Task board", "Add task"])
exit(matched ? EXIT_SUCCESS : EXIT_FAILURE)
