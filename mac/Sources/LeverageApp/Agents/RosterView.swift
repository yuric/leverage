import LeverageKit
import SwiftUI

/// The live Agents floor, with Connect agent above it (FR-121).
/// Built with no arguments; the shell puts its `ScreenContext` in the
/// environment. It draws its own Connect sheet, the Change sheet of an agent
/// and the confirmation before Remove.
struct RosterView: View {
    @Environment(ScreenContext.self) private var context
    @Environment(\.themeLayout) private var layout
    @State private var rosterBox = ScreenModelBox<RosterModel>()
    @State private var floorBox = ScreenModelBox<AgentFloorModel>()
    @State private var isConnecting = false
    @State private var addingLoginAfterConnect = false

    var body: some View {
        let model = rosterBox.model {
            RosterModel(
                api: context.owner, noteRead: { [feed = context.feed] in feed.noteRead(asOfSeq: $0) },
                agentManagement: { [management = context.agentManagement] in await management.read() })
        }
        let floor = floorBox.model { AgentFloorModel(api: context.owner) }
        VStack(spacing: 12) {
            AgentFloorContent(
                floor: floor, roster: model, needsYou: context.needsYou, selectedSeatID: context.navigator.selectedSeatID,
                connect: { isConnecting = true }, openCredentials: { context.navigator.show(.credentials) },
                openTask: { context.navigator.open(task: $0) }, openItem: { context.navigator.open(inboxItem: $0) },
                didRevealAgent: { context.navigator.clearSeatSelection($0) },
                overPlanCount: floor.floor.flatMap {
                    // Every agent not removed, enabled or not (FR-194).
                    context.subscription.entitlements.overCount(.agents, count: $0.cards.count + $0.disabledSeats.count)
                }
            )
            .frame(minHeight: layout.floatingChat ? 220 : nil, maxHeight: .infinity, alignment: .topLeading)
            if layout.floatingChat {
                FloatingChat(context: context)
                    .layoutPriority(1)
            }
        }
        .needsYouSolutionSheets(model: context.needsYou)
        .task { await floor.keepCurrent() }
        .spotlightSheet(isPresented: changing(model)) {
            if let change = model.changing {
                ChangeAgentForm(model: change, cancel: { model.cancelChange() })
            }
        }
        .spotlightSheet(isPresented: $isConnecting, onDismiss: {
            if addingLoginAfterConnect {
                addingLoginAfterConnect = false
                context.navigator.presentAddCredential()
            }
        }) {
            let existingNames = floor.floor.map {
                $0.cards.map(\.seat.name) + $0.disabledSeats.map(\.name)
            } ?? []
            ConnectAgentSheet(
                boardReadOffered: model.boardReadOffered,
                agentActionsEnabled: model.agentActionsEnabled == true,
                existingAgentNames: existingNames,
                connected: {},
                finish: { isConnecting = false },
                addLogin: {
                    addingLoginAfterConnect = true
                    isConnecting = false
                }
            )
            .environment(context)
        }
    }
}

extension RosterView {
    /// The Change sheet shows while the roster model has one open.
    @MainActor
    fileprivate func changing(_ model: RosterModel) -> Binding<Bool> {
        Binding(get: { model.changing != nil }, set: { if !$0 { model.cancelChange() } })
    }
}
