import LeverageKit
import MacInteractionKit
import SwiftUI

/// One per authenticated screen lifetime. Each consent change owns a separate
/// gate, recorder and volatile queue so stale views cannot resume an old stream.
@MainActor
@Observable
final class InteractionSharing {
    private let defaults: UserDefaults
    private let key: String
    private let parent: SessionGate
    private let upload: @Sendable (Data, SessionGate) async -> HostedInteractionClient.Result
    @ObservationIgnored private var consent: SessionGate?
    @ObservationIgnored private var delivery: InteractionDelivery?
    @ObservationIgnored private var ended = false
    private(set) var recorder: InteractionRecorder?
    private(set) var movement = false
    var enabled: Bool { recorder != nil }

    init(account: UUID, parent: SessionGate, defaults: UserDefaults = .standard,
         upload: @escaping @Sendable (Data, SessionGate) async -> HostedInteractionClient.Result) {
        self.defaults = defaults
        // A choice to share with the accounts service never opts in to this destination.
        self.key = "leverage.interactions.macinteractionkit.v1." + account.uuidString
        self.parent = parent
        self.upload = upload
        if parent.isOpen, defaults.bool(forKey: key) {
            start(movement: defaults.bool(forKey: key + ".movement"))
        }
    }

    func setEnabled(_ on: Bool) {
        guard !ended, parent.isOpen, on != enabled else { return }
        stop()
        defaults.removeObject(forKey: key + ".movement")
        defaults.set(on, forKey: key)
        if on { start(movement: false) }
    }

    func setMovement(_ on: Bool) {
        guard !ended, parent.isOpen, enabled, on != movement else { return }
        stop()
        defaults.set(on, forKey: key + ".movement")
        start(movement: on)
    }

    func end() {
        ended = true
        stop()
    }

    /// Best effort during normal quit. A withdrawal or sign-out always purges instead.
    func finish() {
        recorder?.finish()
        delivery?.flush()
        ended = true
        recorder?.cancel()
    }

    private func stop() {
        consent?.close()
        recorder?.cancel()
        delivery?.cancel()
        recorder = nil
        consent = nil
        delivery = nil
        movement = false
    }

    private func start(movement: Bool) {
        let gate = SessionGate(parent: parent)
        let queue = InteractionDelivery { [upload] events in
            guard gate.isOpen, let body = try? JSONEncoder().encode(["events": events]) else { return .discard }
            switch await upload(body, gate) {
            case .accepted: return .accepted
            case .discard: return .discard
            case .retry: return .retry
            }
        }
        self.movement = movement
        consent = gate
        delivery = queue
        recorder = InteractionRecorder(app: "leverage") { [weak queue] event in
            guard gate.isOpen else { return }
            queue?.enqueue(event)
            if event.kind == .sectionLeft { queue?.flush() }
        }
    }
}

struct InteractionSettings: View {
    let sharing: InteractionSharing

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(AccountSettingsCopy.shareUsage.text, isOn: Binding(
                get: { sharing.enabled }, set: { sharing.setEnabled($0) }))
            Text(AccountSettingsCopy.shareSummary.text)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Toggle(AccountSettingsCopy.shareMovement.text, isOn: Binding(
                get: { sharing.movement }, set: { sharing.setMovement($0) }))
                .disabled(!sharing.enabled)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .frame(width: 460, alignment: .leading)
    }
}
