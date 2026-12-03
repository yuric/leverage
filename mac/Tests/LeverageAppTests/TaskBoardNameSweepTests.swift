import Foundation
import Testing

@testable import LeverageApp

/// OB-50: the first tab is the Task board, and the app's sentences never use
/// the PRD's older word for it. The checklist's own test covers only its
/// catalog; this sweeps every registered copy catalog.
@Suite("Task board name")
struct TaskBoardNameSweepTests {
    /// The PRD row exempts nothing, so there is no allow-list.
    static let oldName = "kanban"

    @Test("no copy catalog sentence uses the old name of the Task board")
    func noCatalogSaysKanban() {
        #expect(!CopyCatalogs.all.isEmpty)
        for catalog in CopyCatalogs.all {
            for text in catalog.allTexts {
                #expect(
                    !text.lowercased().contains(Self.oldName),
                    "\(String(describing: catalog)) says the old name: \(text)")
            }
        }
    }

    @Test("the sweep is not vacuous: the shell still names the tab Task board")
    func shellNamesTheTab() {
        let shell = ShellCopy.allTexts
        #expect(shell.contains("Task board"))
    }
}
