enum CommandMenuCopy: String, OwnerFacingCopy {
    case menu = "Command Menu"
    case searchWorkspace = "Search Workspace"
    case searchPlaceholder = "Find a task, project, view, label, agent, screen or action"
    case noResults = "No results"
    case searching = "Searching…"
    case tasks = "Tasks"
    case projects = "Projects"
    case views = "Saved views"
    case labels = "Labels"
    case agents = "Agents"
    case screens = "Screens"
    case actions = "Actions"
    case openTask = "Open task"
    case changePriority = "Change priority"
    case moveToProject = "Move to project"
    case openInNeedsYou = "Open in Needs you"
    case backToNeedsYou = "Back to Needs you"
    case close = "Close command menu"
    case useReturn = "Return"

    var text: String { rawValue }
}
