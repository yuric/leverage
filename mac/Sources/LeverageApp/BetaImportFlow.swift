#if LEVERAGE_PUBLIC_RELEASE && canImport(LeverageAppServices)
import AppKit

/// The dialogs ManagedGuestServer shows while it imports a Docker beta workspace.
@MainActor
enum BetaImportFlow {
    static func choose() throws -> Bool {
        switch ask(.openBeta, .chooseBetaBody, [.importWorkspace, .freshWorkspace, .cancel]) {
        case 0: return true
        case 1: return false
        default: throw CocoaError(.userCancelled)
        }
    }

    static func resume() throws -> Bool {
        switch ask(.resumeBeta, .resumeBody, [.resumeImport, .reopenOriginal, .cancel]) {
        case 0: return true
        case 1: return false
        default: throw CocoaError(.userCancelled)
        }
    }

    /// The reason is the import's own wording, such as opening Docker Desktop.
    static func report(_ reason: String) {
        let alert = NSAlert()
        alert.messageText = BetaImportCopy.importStopped.text
        alert.informativeText = reason
        alert.runModal()
    }

    private static func ask(_ title: BetaImportCopy, _ body: BetaImportCopy, _ buttons: [BetaImportCopy]) -> Int {
        let alert = NSAlert()
        alert.messageText = title.text
        alert.informativeText = body.text
        for button in buttons { alert.addButton(withTitle: button.text) }
        return alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
    }
}
#endif
