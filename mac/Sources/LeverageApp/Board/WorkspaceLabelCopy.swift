import LeverageKit

enum WorkspaceLabelCopy: OwnerFacingCopy {
    case manage, setLabels, add, edit, remove, removeQuestion, removeExplanation, names, colour
    case empty, choose, limit, nameLimit, loading, saveLabel, saveLabels, close

    var text: String {
        switch self {
        case .manage: "Manage labels"
        case .setLabels: "Set labels"
        case .add: "Add label"
        case .edit: "Edit label"
        case .remove: "Remove label"
        case .removeQuestion: "Remove “{label}”?"
        case .removeExplanation: "The label will come off every task that has it."
        case .names: "Name"
        case .colour: "Colour"
        case .empty: "No labels yet"
        case .choose: "Choose labels"
        case .limit: "Choose up to 10 labels."
        case .nameLimit: "Use up to 32 characters."
        case .loading: "Loading labels…"
        case .saveLabel: "Save label"
        case .saveLabels: "Save labels"
        case .close: "Close"
        }
    }

    static func colour(_ value: LabelColour) -> String {
        switch value {
        case .red: "Red"
        case .orange: "Orange"
        case .yellow: "Yellow"
        case .green: "Green"
        case .teal: "Teal"
        case .blue: "Blue"
        case .purple: "Purple"
        case .grey: "Grey"
        }
    }
}
