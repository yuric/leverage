import Foundation

public struct WorkspaceLabel: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let name: String
    public let colour: LabelColour

    public init(id: UUID, name: String, colour: LabelColour) {
        self.id = id
        self.name = name
        self.colour = colour
    }

    enum CodingKeys: String, CodingKey { case id, name, colour }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeID(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(colour, forKey: .colour)
    }
}

public struct LabelsList: Codable, Equatable, Sendable {
    public let labels: [WorkspaceLabel]

    public init(labels: [WorkspaceLabel]) { self.labels = labels }
}

public struct LabelRequest: Codable, Equatable, Hashable, Sendable {
    public static let nameLimit = 32
    public let name: String
    public let colour: LabelColour

    public init(name: String, colour: LabelColour) {
        self.name = name
        self.colour = colour
    }
}

public struct LabelCreated: Codable, Equatable, Sendable {
    public let labelID: UUID

    public init(labelID: UUID) { self.labelID = labelID }

    enum CodingKeys: String, CodingKey {
        case labelID = "label_id"
    }
}

public struct SetTaskLabelsRequest: Encodable, Equatable, Sendable {
    public static let limit = 10
    public let labelIDs: [UUID]

    public init(labelIDs: [UUID]) { self.labelIDs = labelIDs }

    enum CodingKeys: String, CodingKey {
        case labelIDs = "label_ids"
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIDs(labelIDs, forKey: .labelIDs)
    }
}

public struct ViewFilters: Codable, Equatable, Hashable, Sendable {
    public var projectIDs: [UUID]
    public var agentIDs: [UUID]
    /// Null in this filter matches a task with no delegate.
    public var delegateSeatIDs: [UUID?]
    public var states: [TaskState]
    public var labelIDs: [UUID]
    public var priorities: [Priority]
    public var waitingOnYou: Bool?
    public var hasOpenBlockedTag: Bool?
    public var minimumHoursInState: Double?

    public init(
        projectIDs: [UUID] = [], agentIDs: [UUID] = [], delegateSeatIDs: [UUID?] = [],
        states: [TaskState] = [], labelIDs: [UUID] = [], priorities: [Priority] = [],
        waitingOnYou: Bool? = nil, hasOpenBlockedTag: Bool? = nil, minimumHoursInState: Double? = nil
    ) {
        self.projectIDs = projectIDs
        self.agentIDs = agentIDs
        self.delegateSeatIDs = delegateSeatIDs
        self.states = states
        self.labelIDs = labelIDs
        self.priorities = priorities
        self.waitingOnYou = waitingOnYou
        self.hasOpenBlockedTag = hasOpenBlockedTag
        self.minimumHoursInState = minimumHoursInState
    }

    enum CodingKeys: String, CodingKey {
        case projectIDs = "project_ids"
        case agentIDs = "agent_ids"
        case delegateSeatIDs = "delegate_seat_ids"
        case states, priorities
        case labelIDs = "label_ids"
        case waitingOnYou = "waiting_on_you"
        case hasOpenBlockedTag = "has_open_blocked_tag"
        case minimumHoursInState = "minimum_hours_in_state"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            projectIDs: try container.decodeIfPresent([UUID].self, forKey: .projectIDs) ?? [],
            agentIDs: try container.decodeIfPresent([UUID].self, forKey: .agentIDs) ?? [],
            delegateSeatIDs: try container.decodeIfPresent([UUID?].self, forKey: .delegateSeatIDs) ?? [],
            states: try container.decodeIfPresent([TaskState].self, forKey: .states) ?? [],
            labelIDs: try container.decodeIfPresent([UUID].self, forKey: .labelIDs) ?? [],
            priorities: try container.decodeIfPresent([Priority].self, forKey: .priorities) ?? [],
            waitingOnYou: try container.decodeIfPresent(Bool.self, forKey: .waitingOnYou),
            hasOpenBlockedTag: try container.decodeIfPresent(Bool.self, forKey: .hasOpenBlockedTag),
            minimumHoursInState: try container.decodeIfPresent(Double.self, forKey: .minimumHoursInState))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if !projectIDs.isEmpty { try container.encodeIDs(projectIDs, forKey: .projectIDs) }
        if !agentIDs.isEmpty { try container.encodeIDs(agentIDs, forKey: .agentIDs) }
        if !delegateSeatIDs.isEmpty {
            try container.encode(delegateSeatIDs.map { $0?.contractString }, forKey: .delegateSeatIDs)
        }
        if !states.isEmpty { try container.encode(states, forKey: .states) }
        if !labelIDs.isEmpty { try container.encodeIDs(labelIDs, forKey: .labelIDs) }
        if !priorities.isEmpty { try container.encode(priorities, forKey: .priorities) }
        try container.encodeIfPresent(waitingOnYou, forKey: .waitingOnYou)
        try container.encodeIfPresent(hasOpenBlockedTag, forKey: .hasOpenBlockedTag)
        try container.encodeIfPresent(minimumHoursInState, forKey: .minimumHoursInState)
    }
}

public struct SavedView: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let name: String
    public let position: Int
    public let filters: ViewFilters
    public let layout: ViewLayout
    public let grouping: ViewGrouping
    public let sorting: ViewSorting
    public let defaultKey: String?

    public init(
        id: UUID, name: String, position: Int, filters: ViewFilters, layout: ViewLayout,
        grouping: ViewGrouping, sorting: ViewSorting, defaultKey: String? = nil
    ) {
        self.id = id
        self.name = name
        self.position = position
        self.filters = filters
        self.layout = layout
        self.grouping = grouping
        self.sorting = sorting
        self.defaultKey = defaultKey
    }

    enum CodingKeys: String, CodingKey {
        case id, name, position, filters, layout, grouping, sorting
        case defaultKey = "default_key"
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeID(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(position, forKey: .position)
        try container.encode(filters, forKey: .filters)
        try container.encode(layout, forKey: .layout)
        try container.encode(grouping, forKey: .grouping)
        try container.encode(sorting, forKey: .sorting)
        try container.encode(defaultKey, forKey: .defaultKey)
    }
}

public struct ViewWithCount: Codable, Equatable, Identifiable, Sendable {
    public let view: SavedView
    public let count: Int
    public let missingLabelIDs: [UUID]
    public var id: UUID { view.id }

    public init(view: SavedView, count: Int, missingLabelIDs: [UUID] = []) {
        self.view = view
        self.count = count
        self.missingLabelIDs = missingLabelIDs
    }

    enum CodingKeys: String, CodingKey {
        case view, count
        case missingLabelIDs = "missing_label_ids"
    }
}

public struct ViewsList: Codable, Equatable, Sendable {
    public let views: [ViewWithCount]

    public init(views: [ViewWithCount]) { self.views = views }
}

public struct ViewTasks: Codable, Equatable, Sendable {
    public let view: ViewWithCount
    public let tasks: [BoardTask]
    public let asOf: Date

    public init(view: ViewWithCount, tasks: [BoardTask], asOf: Date) {
        self.view = view
        self.tasks = tasks
        self.asOf = asOf
    }

    enum CodingKeys: String, CodingKey {
        case view, tasks
        case asOf = "as_of"
    }
}

public struct SaveViewRequest: Codable, Equatable, Hashable, Sendable {
    public static let nameLimit = 200
    public static let filterIDLimit = 200

    public let id: UUID?
    public let name: String
    public let position: Int
    public let filters: ViewFilters
    public let layout: ViewLayout
    public let grouping: ViewGrouping
    public let sorting: ViewSorting

    public init(
        id: UUID? = nil, name: String, position: Int, filters: ViewFilters, layout: ViewLayout,
        grouping: ViewGrouping, sorting: ViewSorting
    ) {
        self.id = id
        self.name = name
        self.position = position
        self.filters = filters
        self.layout = layout
        self.grouping = grouping
        self.sorting = sorting
    }

    enum CodingKeys: String, CodingKey {
        case id, name, position, filters, layout, grouping, sorting
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if let id { try container.encodeID(id, forKey: .id) }
        try container.encode(name, forKey: .name)
        try container.encode(position, forKey: .position)
        try container.encode(filters, forKey: .filters)
        try container.encode(layout, forKey: .layout)
        try container.encode(grouping, forKey: .grouping)
        try container.encode(sorting, forKey: .sorting)
    }
}

public struct ViewSaved: Codable, Equatable, Sendable {
    public let viewID: UUID

    public init(viewID: UUID) { self.viewID = viewID }

    enum CodingKeys: String, CodingKey {
        case viewID = "view_id"
    }
}
