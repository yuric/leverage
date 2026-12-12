import AppKit
import LeverageKit
import LeverageTestSupport
import SwiftUI
import Testing

@testable import LeverageApp

@MainActor
@Suite("Floating workspace Chat (FR-005)")
struct FloatingChatTests {
    private func control(_ title: String, in host: NSView) async throws -> NSObject {
        let found = await ShellFixtures.eventually(timeout: .seconds(2)) {
            host.layoutSubtreeIfNeeded()
            return AXProbe.control(title, in: host) != nil
        }
        try #require(found, "\(AXProbe.texts(in: host))")
        return try #require(AXProbe.control(title, in: host))
    }

    @Test("Selecting an agent leaves the workspace audience and sends zero mentions")
    func audience() async throws {
        let rig = ShellRig()
        rig.owner.script {
            $0.postChatMessage = { _, key in
                .completed(ChatPosted(messageID: UUID(), mentionIDs: []), key: key.value, command: .postChatMessage)
            }
            $0.ownerChat = { _ in OwnerChatPage(messages: []) }
        }
        let context = rig.context(subscriptionAccount: nil)
        context.navigator.open(seat: UUID())
        context.chat.draft.text = "Hello everyone"
        let (window, host) = ProbeWindow.host(FloatingChat(context: context), width: 740, height: 280)
        defer { window.close() }
        let send = try await control("Send", in: host)
        #expect(AXProbe.contains("Every connected agent can read this chat.", in: host))
        #expect(AXProbe.contains("Workspace chat", in: host))
        #expect(rig.owner.calls.isEmpty)
        AXProbe.press(send)
        #expect(await ShellFixtures.eventually(timeout: .seconds(2)) { context.chat.draft == MentionDraft() })
        let posts = rig.owner.calls.filter { $0.operation == .postChatMessage }
        try #require(posts.count == 1)
        #expect(posts[0].body == .object([
            "text": .string("Hello everyone"), "mentioned_seat_ids": .array([]), "delegate": .bool(false)
        ]))
    }

    @Test("A short or narrow panel and a locked plan offer Open Chat with the same draft")
    func openChat() async throws {
        for (width, height, locked) in [(800, 90, false), (320, 360, false), (800, 360, true)] {
            let rig = ShellRig()
            rig.runtime.fakeSubscriptionPlansStore.stored.value = PlanFeaturesAppTests.list(chat: !locked)
            let context = rig.context(subscriptionAccount: FakeSubscriptionStore.account)
            context.navigator.show(.agents)
            var draft = MentionDraft()
            draft.text = "Please review"
            draft.pickAgent(id: UUID(), name: "Atlas")
            draft.pickTask(id: UUID(), title: "New invitations")
            draft.delegate = true
            draft.requestsTask = true
            draft.project = .project(UUID())
            context.chat.draft = draft
            let (window, host) = ProbeWindow.host(
                FloatingChat(context: context), width: CGFloat(width), height: CGFloat(height))
            defer { window.close() }
            let open = try await control("Open Chat", in: host)
            #expect(AXProbe.control("Send", in: host) == nil)
            AXProbe.press(open)
            #expect(await ShellFixtures.eventually(timeout: .seconds(2)) { context.navigator.place == .chat })
            #expect(context.subscription.entitlements.isEnabled(.chat) == !locked)
            #expect(context.chat.draft == draft)
            #expect(rig.owner.calls.isEmpty)
            #expect(rig.context(subscriptionAccount: UUID()).chat.draft == MentionDraft())
        }
    }

    @Test("Restoring the field never searches an unfinished query on its own", arguments: ["@Atlas", "#invites"])
    func noReadsOnMount(_ query: String) async throws {
        let rig = ShellRig()
        let context = rig.context(subscriptionAccount: nil)
        context.chat.draft.text = query
        let (window, host) = ProbeWindow.host(FloatingChat(context: context))
        defer { window.close() }
        _ = try await control("Send", in: host)
        try await Task.sleep(for: .milliseconds(250))
        #expect(rig.owner.calls.isEmpty)
    }

    @Test("Removing and restoring the field preserves a pending post and its eventual failure")
    func pendingSend() async throws {
        let rig = ShellRig()
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        rig.owner.script {
            $0.postChatMessage = { _, _ in
                for await _ in gate {}
                throw URLError(.timedOut)
            }
        }
        let context = rig.context(subscriptionAccount: nil)
        context.chat.draft.text = "Check this"
        context.chat.draft.pickAgent(id: UUID(), name: "Atlas")
        let draft = context.chat.draft
        let (window, host) = ProbeWindow.host(FloatingChat(context: context))
        defer { window.close() }
        AXProbe.press(try await control("Send", in: host))
        try #require(await ShellFixtures.eventually(timeout: .seconds(2)) { context.chat.sending == .post })
        window.contentView = nil
        let (nextWindow, nextHost) = ProbeWindow.host(
            FloatingChat(context: context).frame(width: 780, height: 340))
        defer { nextWindow.close() }
        let send = try await control("Send", in: nextHost)
        #expect(!AXProbe.isEnabled(send))
        #expect(AXProbe.contains(ChatCopy.notice.text, in: nextHost))
        release.finish()
        try #require(await ShellFixtures.eventually(timeout: .seconds(2)) { context.chat.commandFailure != nil })
        let error = try #require(context.chat.commandFailure)
        #expect(await ShellFixtures.eventually(timeout: .seconds(2)) {
            nextHost.layoutSubtreeIfNeeded()
            return AXProbe.contains(error.text, in: nextHost)
        }, "\(nextHost.bounds): \(AXProbe.texts(in: nextHost))")
        #expect(AXProbe.control("Send", in: nextHost) != nil)
        #expect(context.chat.draft == draft)
        #expect(rig.owner.calls.map(\.operation) == [.postChatMessage])
    }

    @Test("Draft actions remain available on a wide floor and use Chat’s project validation")
    func actions() async throws {
        let rig = ShellRig()
        let context = rig.context(subscriptionAccount: nil)
        context.chat.draft.text = "Review this task"
        context.chat.draft.pickAgent(id: UUID(), name: "Atlas")
        context.chat.draft.pickTask(id: UUID(), title: "Invitations")
        context.chat.draft.delegate = true
        context.chat.draft.requestsTask = true
        let (window, host) = ProbeWindow.host(FloatingChat(context: context), width: 820, height: 350)
        defer { window.close() }
        let send = try await control("Send", in: host)
        #expect(!AXProbe.isEnabled(send))
        for label in ["@Atlas", "Invitations", "Delegate", "New task", "Project for the new task"] {
            #expect(AXProbe.contains(label, in: host))
        }
        context.chat.draft.project = .noProject
        #expect(await ShellFixtures.eventually(timeout: .seconds(2)) {
            AXProbe.control("Send", in: host).map(AXProbe.isEnabled) == true
        })
        #expect(rig.owner.calls.isEmpty)
    }
}
