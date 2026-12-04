import SwiftUI

struct ReworkSheet: View {
    @Bindable var model: NeedsYouModel
    let row: NeedsYouRow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(NeedsYouCopy.returnForRework.text).font(.headline)
            Text(NeedsYouCopy.criteriaToReopen.text)
                .foregroundStyle(Tokens.Palette.text2)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(model.reworkCriteria, id: \.id) { criterion in
                        Toggle(isOn: selection(for: criterion.id)) {
                            Text(verbatim: criterion.text)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 240)
            NeedsYouSheetButtons(model: model, row: row, confirm: .returnForRework)
        }
        .padding(20)
        .frame(width: 440)
    }

    private func selection(for id: UUID) -> Binding<Bool> {
        Binding(
            get: { model.selectedCriterionIDs.contains(id) },
            set: { selected in
                if selected {
                    model.selectedCriterionIDs.insert(id)
                } else {
                    model.selectedCriterionIDs.remove(id)
                }
            })
    }
}

/// The criteria selector of a Return for rework solution, as the numbered
/// solution's sheet in Needs you shows it: the task's build criteria to
/// reopen, prefilled with those the solution recommends (`ReworkSelection`).
struct ReworkCriteriaToggles: View {
    @Binding var selection: ReworkSelection

    var body: some View {
        Text(NeedsYouCopy.criteriaToReopen.text)
        ForEach(selection.criteria, id: \.id) { criterion in
            Toggle(criterion.text, isOn: Binding(
                get: { selection.selected.contains(criterion.id) },
                set: { selected in
                    if selected { selection.selected.insert(criterion.id) }
                    else { selection.selected.remove(criterion.id) }
                }))
                .accessibilityLabel(criterion.text)
        }
    }
}
