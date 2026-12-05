#if LEVERAGE_PUBLIC_RELEASE && canImport(LeverageAppServices)
import AppKit
import LeverageAppServices

/// The dialogs ManagedGuestServer shows while it imports a Docker beta
/// workspace. Cancel answers nil: decide later.
@MainActor
enum BetaImportFlow {
    static func choose() -> Bool? {
        switch ask(.openBeta, .chooseBetaBody, [.importWorkspace, .freshWorkspace, .cancel]) {
        case 0: true
        case 1: false
        default: nil
        }
    }

    static func resume() -> BetaImportResume? {
        switch ask(.resumeBeta, .resumeBody, [.resumeImport, .freshWorkspace, .reopenOriginal, .cancel]) {
        case 0: .finish
        case 1: .startNew
        case 2: .reopenBeta
        default: nil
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
