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
var cardRoles: [String] = []
var cardFrame: CGRect?
var ideaHeaders: [CGRect] = []
var windowFrame = CGRect.zero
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

func frame(_ element: AXUIElement) -> CGRect? {
    guard let origin = attribute(element, kAXPositionAttribute),
          let extent = attribute(element, kAXSizeAttribute),
          CFGetTypeID(origin) == AXValueGetTypeID(), CFGetTypeID(extent) == AXValueGetTypeID() else { return nil }
    var point = CGPoint.zero
    var size = CGSize.zero
    guard AXValueGetValue(origin as! AXValue, .cgPoint, &point),
          AXValueGetValue(extent as! AXValue, .cgSize, &size) else { return nil }
    return CGRect(origin: point, size: size)
}

func visit(_ element: AXUIElement, roles: [String]) {
    guard roles.count < 45, nodes < 2_000 else { cutoffs += 1; return }
    nodes += 1
    let role = attribute(element, kAXRoleAttribute) as? String ?? "unknown"
    let chain = roles + [role]
    func record(_ text: String) {
        if allowed.contains(text) { labels.insert(text) }
        if text.split(whereSeparator: { !$0.isLetter }).first == "Ideas",
           let header = frame(element), windowFrame.contains(header) {
            ideaHeaders.append(header)
        }
        if text.contains(title), chain.contains(kAXButtonRole as String),
           let rect = frame(element), !rect.isEmpty, windowFrame.contains(rect) {
            cardFrame = rect
            cardRoles = chain
        }
    }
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
        for child in children { visit(child, roles: chain) }
    }
}

guard let windows = attribute(root, kAXWindowsAttribute) as? [AXUIElement], windows.count == 1, let window = windows.first,
      attribute(window, kAXMinimizedAttribute) as? Bool == false,
      let bounds = frame(window), !bounds.isEmpty else { exit(1) }
windowFrame = bounds
visit(window, roles: [])
if let card = cardFrame {
    fixtureCard = ideaHeaders.contains { heading in
        heading.maxY <= card.minY && heading.maxX >= card.minX && heading.minX <= card.maxX
    }
}
let matched = phase == "form"
    ? secureField && labels.contains("Sign in") && labels.isDisjoint(with: ["Task board", "Add task"]) && !fixtureCard
    : !secureField && labels.isSuperset(of: ["Task board", "Add task"]) && fixtureCard
print("AX phase=\(phase) pid=\(pid) bundle=\(app.bundleIdentifier!) utc=\(Date().ISO8601Format()) windows=\(windows.count) nodes=\(nodes) secure_field=\(secureField) fixture_card=\(fixtureCard) visible_title_button=\(cardFrame != nil) ideas_headings=\(ideaHeaders.count) card_roles=\(cardRoles.joined(separator: "/")) window_frame=\(NSStringFromRect(bounds)) errors=\(errors) cutoffs=\(cutoffs) labels=\(labels.sorted().joined(separator: ","))")
exit(matched && errors == 0 && cutoffs == 0 ? EXIT_SUCCESS : EXIT_FAILURE)
