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
    private let legacyKey: String
    private let parent: SessionGate
    private let upload: @Sendable (Data, SessionGate) async -> HostedInteractionClient.Result
    private let uploadImage: @Sendable (Data, String, SessionGate) async -> HostedInteractionClient.Result
    @ObservationIgnored private var consent: SessionGate?
    @ObservationIgnored private var delivery: InteractionDelivery?
    @ObservationIgnored private var images: InteractionFrameDelivery?
    @ObservationIgnored private var ended = false
    private(set) var recorder: InteractionRecorder?
    private(set) var movement = false
    private(set) var screenshots = false
    var enabled: Bool { recorder != nil }

    init(account: UUID, parent: SessionGate, defaults: UserDefaults = .standard,
         uploadImage: @escaping @Sendable (Data, String, SessionGate) async -> HostedInteractionClient.Result
             = { _, _, _ in .discard },
         upload: @escaping @Sendable (Data, SessionGate) async -> HostedInteractionClient.Result) {
        self.defaults = defaults
        self.legacyKey = "leverage.interactions.v1." + account.uuidString
        self.key = "leverage.interactions.macinteractionkit.v1." + account.uuidString
        self.parent = parent
        self.upload = upload
        self.uploadImage = uploadImage
        if parent.isOpen, preference() { start(movement: preference(".movement"), screenshots: screenshotChoice) }
    }

    // Missing and explicitly disabled preferences must remain distinguishable.
    // A newer choice for this destination takes priority over a legacy opt-out.
    private func preference(_ suffix: String = "") -> Bool {
        if defaults.object(forKey: key + suffix) != nil { return defaults.bool(forKey: key + suffix) }
        let previous = legacyKey + suffix
        return defaults.object(forKey: previous) == nil || defaults.bool(forKey: previous)
    }

    // Screenshots start off and have no legacy preference: only a saved on switch counts.
    private var screenshotChoice: Bool { defaults.bool(forKey: key + ".screenshots") }

    func setEnabled(_ on: Bool) {
        guard !ended, parent.isOpen, on != enabled else { return }
        stop()
        defaults.set(on, forKey: key)
        if on { start(movement: preference(".movement"), screenshots: screenshotChoice) }
    }

    func setMovement(_ on: Bool) {
        guard !ended, parent.isOpen, enabled, on != movement else { return }
        let pictures = screenshots
        stop()
        defaults.set(on, forKey: key + ".movement")
        start(movement: on, screenshots: pictures)
    }

    func setScreenshots(_ on: Bool) {
        guard !ended, parent.isOpen, enabled, on != screenshots else { return }
        let moving = movement
        stop()
        defaults.set(on, forKey: key + ".screenshots")
        start(movement: moving, screenshots: on)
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

    /// Let normal shutdown overlap the last upload. Never hold quit past the deadline.
    func waitForDelivery(until deadline: ContinuousClock.Instant) async {
        while let delivery, delivery.pendingCount > 0, !Task.isCancelled, .now < deadline {
            do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
        }
    }

    private func stop() {
        consent?.close()
        recorder?.cancel()
        delivery?.cancel()
        images?.cancel()
        recorder = nil
        consent = nil
        delivery = nil
        images = nil
        movement = false
        screenshots = false
    }

    private func start(movement: Bool, screenshots: Bool) {
        let gate = SessionGate(parent: parent)
        let sender = HostedBatchSender { [upload] body in
            guard gate.isOpen else { return .discard }
            switch await upload(body, gate) {
            case .accepted: return .accepted
            case .discard: return .discard
            case .retry: return .retry
            case .invalidBatch: return .invalidBatch
            }
        }
        // Hosted ingestion deduplicates by recording and sequence. Keep the head
        // batch during temporary outages until delivery, withdrawal or teardown.
        let queue = InteractionDelivery(
            capacity: 4096, flushInterval: .seconds(2), retryPolicy: .untilCancelled
        ) { events in
            await sender.send(events)
        }
        self.movement = movement
        self.screenshots = screenshots
        consent = gate
        delivery = queue
        // This is the sole root of the eligible main window. Its SwiftUI
        // background can have a smaller frame than the window's content.
        let recorder = InteractionRecorder(
            app: "leverage", captureArea: .windowContent, checkpointInterval: .seconds(5), visualReplay: true,
            screenshots: screenshots
        ) { [weak queue] event in
            guard gate.isOpen else { return }
            queue?.enqueue(event)
            if event.kind == .sectionLeft { queue?.flush() }
        }
        // Pictures upload beside the ordered events. The SDK renders none without this handler,
        // and the screens that pause recording are never pictured.
        if screenshots {
            let images = InteractionFrameDelivery { [uploadImage] frame in
                guard gate.isOpen else { return .discard }
                switch await uploadImage(frame.jpeg, frame.sha256, gate) {
                case .accepted: return .accepted
                case .retry: return .retry
                case .discard, .invalidBatch: return .discard
                }
            }
            recorder.frames = { [weak images] frame in
                guard gate.isOpen else { return }
                images?.enqueue(frame)
            }
            self.images = images
        }
        self.recorder = recorder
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
            Toggle(AccountSettingsCopy.shareScreenshots.text, isOn: Binding(
                get: { sharing.screenshots }, set: { sharing.setScreenshots($0) }))
                .disabled(!sharing.enabled)
            Text(AccountSettingsCopy.screenshotsSummary.text)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .frame(width: 460, alignment: .leading)
    }
}
