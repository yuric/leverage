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

    @Test("the toolbar's title on the board with no saved view is Task board, and a saved view's name replaces it")
    @MainActor func toolbarTitle() {
        #expect(Toolbar.titleText(place: .board, savedViewName: nil) == "Task board")
        #expect(Toolbar.titleText(place: .board, savedViewName: "Mine") == "Mine")
        #expect(Toolbar.titleText(place: .projects, savedViewName: "Mine") == ShellCopy.projects.text)
        for place in [Navigator.Place.board] {
            #expect(!Toolbar.titleText(place: place, savedViewName: nil).lowercased().contains(Self.oldName))
        }
    }
}
