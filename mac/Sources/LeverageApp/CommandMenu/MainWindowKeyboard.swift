import AppKit
import Carbon.HIToolbox
import SwiftUI

enum MainWindowShortcut: String {
    case menu = "k"
    case find = "f"
    case addTask = "n"

    var key: KeyEquivalent { KeyEquivalent(Character(rawValue)) }
    var label: String { "⌘" + rawValue.uppercased() }

    static func isAvailable(in window: NSWindow) -> Bool {
        window.isKeyWindow && window.attachedSheet == nil
    }
}

/// Receives shortcuts before an editor can consume Command-F, and leaves
/// navigation keys to text fields, sheets and other windows.
struct MainWindowKeyboard: NSViewRepresentable {
    let handle: (NSEvent, NSWindow) -> Bool
    let availabilityChanged: (Bool) -> Void

    func makeNSView(context: Context) -> MainWindowKeyMonitor {
        let view = MainWindowKeyMonitor()
        view.availabilityChanged = availabilityChanged
        return view
    }

    func updateNSView(_ view: MainWindowKeyMonitor, context: Context) {
        view.handle = handle
        view.availabilityChanged = availabilityChanged
    }

    static func dismantleNSView(_ view: MainWindowKeyMonitor, coordinator: ()) {
        view.stop()
    }
}

final class MainWindowKeyMonitor: NSView {
    var handle: ((NSEvent, NSWindow) -> Bool)?
    var availabilityChanged: ((Bool) -> Void)?
    private(set) var shortcutsAreAvailable = false
    private var monitor: Any?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stop()
        if let window {
            let notifications = NotificationCenter.default
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                         NSWindow.willBeginSheetNotification, NSWindow.didEndSheetNotification] {
                notifications.addObserver(self, selector: #selector(refreshAvailability), name: name, object: window)
            }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                self?.route(event) == true ? nil : event
            }
        }
        refreshAvailability()
    }

    func route(_ event: NSEvent) -> Bool {
        guard let window, event.window === window, MainWindowShortcut.isAvailable(in: window) else { return false }
        return handle?(event, window) == true
    }

    @objc private func refreshAvailability() {
        // A sheet notification can arrive while AppKit is still changing the
        // window, and view attachment can happen during a SwiftUI update.
        Task { [weak self] in
            guard let self else { return }
            let available = window.map(MainWindowShortcut.isAvailable(in:)) ?? false
            guard available != shortcutsAreAvailable else { return }
            shortcutsAreAvailable = available
            availabilityChanged?(available)
        }
    }

    func stop() {
        NotificationCenter.default.removeObserver(self)
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}

/// The arrows in a screen use its actual visible row order.
extension ScreenContext {
    func navigateRows(keyCode: Int) -> Bool {
        let movement: Int
        switch keyCode {
        case kVK_UpArrow: movement = -1
        case kVK_DownArrow: movement = 1
        case kVK_Return, kVK_ANSI_KeypadEnter: movement = 0
        default: return false
        }
        switch navigator.place {
        case .board where navigator.openTaskID == nil:
            if navigator.boardLayout == .list {
                let ids = boardListGroups.flatMap(\.rows).map(\.id)
                if movement == 0 {
                    guard let id = navigator.selectedListRowID, ids.contains(id) else { return false }
                    navigator.open(task: id.task)
                } else {
                    guard !ids.isEmpty else { return false }
                    navigator.selectListRow(KeyboardSelection.moving(from: navigator.selectedListRowID,
                                                                     by: movement, among: ids))
                }
                return true
            }
            let ids = board.visibleTaskIDs(matching: navigator.boardFilter)
            if movement == 0 {
                guard let id = navigator.selectedBoardTaskID, ids.contains(id) else { return false }
                navigator.open(task: id)
            } else {
                guard !ids.isEmpty else { return false }
                navigator.selectedBoardTaskID = KeyboardSelection.moving(
                    from: navigator.selectedBoardTaskID, by: movement, among: ids)
            }
            return true
        case .needsYou:
            let ids = needsYou.rows.map(\.id)
            if movement == 0 {
                guard let id = navigator.selectedInboxID, ids.contains(id) else { return false }
                navigator.open(inboxItem: id)
            } else {
                guard !ids.isEmpty else { return false }
                navigator.closeInboxItem()
                navigator.selectedInboxID = KeyboardSelection.moving(from: navigator.selectedInboxID, by: movement, among: ids)
            }
            return true
        default:
            return false
        }
    }
}
