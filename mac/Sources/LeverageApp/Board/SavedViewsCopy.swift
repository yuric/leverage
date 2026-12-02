import LeverageKit

enum SavedViewsCopy: OwnerFacingCopy {
    case views, filters, apply, saveView, editView, name, moveUp, moveDown, remove
    case removeQuestion, loading, missingLabel, removedLabel, any, yes, no, delegates, noDelegate
    case minimumHours, waitingOnYou, openBlockedTag, stateFilters, projectFilters, agentFilters
    case invalidHours, clearFilters, nameLimit, filterLimit

    var text: String {
        switch self {
        case .views: "Views"
        case .filters: "Filters"
        case .apply: "Apply filters"
        case .saveView: "Save view"
        case .editView: "Edit view"
        case .name: "View name"
        case .moveUp: "Move up"
        case .moveDown: "Move down"
        case .remove: "Remove view"
        case .removeQuestion: "Remove “{view}”?"
        case .loading: "Loading view…"
        case .missingLabel: "This view includes a removed label. Edit its filters to show tasks again."
        case .removedLabel: "Removed label"
        case .any: "Any"
        case .yes: "Yes"
        case .no: "No"
        case .delegates: "Delegates"
        case .noDelegate: "No delegate"
        case .minimumHours: "At least these hours in state"
        case .waitingOnYou: "Waiting on you"
        case .openBlockedTag: "Has an open Blocked tag"
        case .stateFilters: "States"
        case .projectFilters: "Projects"
        case .agentFilters: "Agents"
        case .invalidHours: "Enter zero or more hours."
        case .clearFilters: "Clear filters"
        case .nameLimit: "Use up to 200 characters for the view name."
        case .filterLimit: "Choose up to 200 values per filter."
        }
    }
}
