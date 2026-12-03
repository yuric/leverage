import AppKit
import Foundation
import LeverageKit
import LeverageTestSupport
import SwiftUI
import Testing

@testable import LeverageApp
@testable import LeverageKit

/// One render per screen with no window: the view builds, lays out and draws
/// something. Clicks and focus are not covered here (they need a person).
@MainActor
@Suite("Render smoke")
struct RenderSmokeTests {
    private func render(_ view: some View, width: CGFloat = 900, height: CGFloat = 620) -> NSImage? {
        // An opaque white ground under the view: where the view draws nothing
        // the picture is one flat colour, whatever the renderer's buffer held
        // before (a clear picture was once read as drawn in a full run).
        let renderer = ImageRenderer(content: view.frame(width: width, height: height).background(Color.white))
        renderer.scale = 1
        return renderer.nsImage
    }

    /// True when the picture is not one flat colour: some pixel differs from the first.
    private func drawsSomething(_ image: NSImage?) -> Bool {
        guard let image, image.size.width > 0, image.size.height > 0,
              let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
              let data = bitmap.bitmapData
        else { return false }
        let pixel = max(1, bitmap.bitsPerPixel / 8)
        for row in 0..<bitmap.pixelsHigh {
            let line = data + row * bitmap.bytesPerRow
            for column in 0..<bitmap.pixelsWide {
                let at = line + column * pixel
                for byte in 0..<pixel where at[byte] != data[byte] { return true }
            }
        }
        return false
    }

    private func readyModel() async -> (AppModel, ScreenContext) {
        let rig = ShellRig()
        rig.scriptSignIn(ownerExists: true)
        rig.runtime.fakeSessions.token.value = "stored-made-up-token"
        let model = rig.makeModel()
        await model.start()
        return (model, model.screens!)
    }

    @Test("the check that something was drawn can tell a blank picture from a drawn one")
    func checkerWorks() {
        #expect(!drawsSomething(render(Color.clear)))
        #expect(!drawsSomething(render(Color.blue)))
        #expect(drawsSomething(render(Text(ShellCopy.appName.text).font(.largeTitle))))
        #expect(!drawsSomething(nil))
    }

    @Test("the start-up screens draw, one for each state the server can be in")
    func startupScreens() async {
        for state in [ServerState.dockerMissing, .dockerStarting, .dockerNotStarting, .imageMissing, .failed(reason: "made up"), .notStarted, .databasePasswordsMissing] {
            let rig = ShellRig()
            rig.runtime.fakeServer.afterStart.value = state
            let model = rig.makeModel()
            await model.start()
            #expect(drawsSomething(render(StartupView(model: model))), "\(state)")
        }
        let rig = ShellRig()
        rig.owner.script { $0.setupState = { throw URLError(.timedOut) } }
        let model = rig.makeModel()
        await model.start()
        #expect(model.phase == .cannotReachServer)
        #expect(drawsSomething(render(StartupView(model: model))))
    }

    @Test("the sign-in screen draws for hosted and local modes, light and dark, and with an error showing")
    func signInScreens() async {
        for mode in [SignInModel.Mode.create, .signIn, .hosted, .localPassword] {
            let model = SignInModel(mode: mode, api: FakeOwnerAPI(), onSignedIn: { _ in })
            #expect(drawsSomething(render(SignInView(model: model), height: 480)), "\(mode)")
            #expect(drawsSomething(render(SignInView(model: model).environment(\.colorScheme, .dark), height: 420)))
        }
        let failing = SignInModel(mode: .signIn, api: FakeOwnerAPI(), onSignedIn: { _ in })
        failing.email = ShellFixtures.madeUpEmail
        failing.password = ShellFixtures.madeUpPassword
        await failing.submit()
        #expect(failing.state != .idle)
        #expect(drawsSomething(render(SignInView(model: failing), height: 420)))
    }

    @Test("native signup and its email confirmation screen draw in both appearances")
    func registrationScreens() async throws {
        let host = "registration-render.example.invalid"
        let session = StubURLProtocol.session(host: host, answer: .init(
            status: 202, json: #"{"message":"Check your email."}"#))
        let client = HostedSessionClient(session: session, accountEndpoint: URL(string: "https://\(host)/session")!)
        let model = SignInModel(
            hosted: { _ in throw HostedSessionError.rejected },
            adopt: { _ in throw HostedSessionError.rejected },
            client: client, allowsAccountRequest: { true }, onSignedIn: { _ in Issue.record("Unexpected session") })
        #expect(HostedSessionClient.privacyURL.absoluteString == "https://ageoflever.com/privacy.html")
        #expect(HostedSessionClient.termsURL.absoluteString == "https://ageoflever.com/terms.html")
        model.beginRegistration()
        model.email = ShellFixtures.madeUpEmail
        model.password = "a disposable passphrase"
        #expect(model.mode == .hostedRegistration)
        #expect(drawsSomething(render(SignInView(model: model), width: 460, height: 420)))
        #expect(drawsSomething(render(SignInView(model: model).environment(\.colorScheme, .dark), height: 420)))
        await model.submit()
        #expect(model.mode == .checkEmail)
        #expect(drawsSomething(render(SignInView(model: model), width: 460, height: 420)))
        #expect(drawsSomething(render(SignInView(model: model).environment(\.colorScheme, .dark), height: 420)))
    }

    @Test("the window frame draws once signed in, in both appearances")
    func rootView() async {
        let (model, _) = await readyModel()
        #expect(model.phase == .ready)
        #expect(drawsSomething(render(RootView(model: model))))
        #expect(drawsSomething(render(RootView(model: model).environment(\.colorScheme, .dark))))
    }

    @Test("the side pane and the toolbar draw for each place the owner can be")
    func paneAndToolbar() async {
        let (_, context) = await readyModel()
        for place in [Navigator.Place.board, .needsYou, .agents, .credentials, .handoff, .rules] {
            context.navigator.show(place)
            #expect(drawsSomething(render(SidePane(context: context, settingsAreOpen: false, signOut: {}))), "\(place)")
            #expect(drawsSomething(render(Toolbar(context: context), height: 80)), "\(place)")
        }
        context.navigator.open(task: UUID())
        #expect(drawsSomething(render(Toolbar(context: context), height: 80)))
        // The account row drawn selected while Settings is open (FR-002).
        #expect(drawsSomething(render(SidePane(context: context, settingsAreOpen: true, signOut: {}))))
        #expect(drawsSomething(render(
            SidePane(context: context, settingsAreOpen: true, signOut: {}).environment(\.colorScheme, .dark))))
    }

    @Test("each screen of the content area draws inside the shell's context, built with no arguments")
    func contentScreens() async {
        let (_, context) = await readyModel()
        #expect(drawsSomething(render(BoardView().environment(context))))
        #expect(drawsSomething(render(TaskPageView().environment(context))))
        #expect(drawsSomething(render(AddTaskSheet().environment(context))))
        #expect(drawsSomething(render(RosterView().environment(context))))
        #expect(drawsSomething(render(CredentialsView().environment(context))))
        #expect(drawsSomething(render(NeedsYouView().environment(context))))
        #expect(drawsSomething(render(RulesView().environment(context))))
    }

    @Test("the Needs you screen draws empty, with each kind of item, and with the notifications line, in both appearances")
    func needsYouScreen() async {
        let open = Locked([
            NeedsYouFixtures.signedOut(seq: 1), NeedsYouFixtures.limit(seq: 2), NeedsYouFixtures.pastRound(seq: 3),
            NeedsYouFixtures.item(.approval, seq: 4),
        ])
        let owner = NeedsYouFixtures.owner(open: open)
        let model = NeedsYouModel(api: owner, noteRead: { _ in }, openTask: { _, _ in })
        await model.load()
        #expect(model.rows.count == 4)
        #expect(drawsSomething(render(NeedsYouContent(model: model, notificationsAreOff: true))))
        // Without a ground, dark-mode default text can match the card in this renderer, so the
        // dark picture carries the line in its own colour, which is what separates it.
        #expect(AgentFixtures.draws(NeedsYouContent(model: model, notificationsAreOff: true).environment(\.colorScheme, .dark)))
        open.value = []
        await model.load()
        #expect(model.rows.isEmpty)
        #expect(drawsSomething(render(NeedsYouContent(model: model, notificationsAreOff: false))))
    }

    @Test("the Needs you tab shows a count when items are open, and none when nothing is")
    func needsYouBadge() async {
        let (_, context) = await readyModel()
        #expect(context.inbox.openCount == 0)
        #expect(SidePane.badge(for: 0) == nil)
        #expect(SidePane.badge(for: 3) == "3")
        #expect(drawsSomething(render(SidePane(context: context, settingsAreOpen: false, signOut: {}))))
    }

    @Test("a Make it yours field shows its label above it, also while it holds a value")
    func imaginariumFillLabel() {
        // The fields open holding their default, so a label drawn only as the
        // placeholder never shows: two labels must draw two different pictures.
        func picture(_ label: String) -> Data? {
            let fill = ImaginariumFillField(label: label, value: .constant("A made-up value"))
            return render(fill, width: 230, height: 60)?.tiffRepresentation
        }
        let short = picture("Name")
        #expect(short != nil)
        #expect(short != picture("Who the story is for"))
    }

    @Test("the design tokens carry the mockup's numbers")
    func tokens() {
        #expect(Tokens.Radius.window == 18)
        #expect(Tokens.Radius.nav == 14)
        #expect(Tokens.Radius.card == 12)
        #expect(Tokens.Radius.tab == 10)
        #expect(Tokens.Radius.control == 8)
        #expect(Tokens.Radius.chip == 6)
        #expect(Tokens.FontSize.head == 15)
        #expect(Tokens.FontSize.body == 13)
        #expect(Tokens.FontSize.small == 12)
        #expect(Tokens.FontSize.badge == 11)
        #expect(Tokens.sidePaneWidth == 188)
        #expect(Tokens.minimumWindowWidth == 860)
    }

    @Test("colours are written as hex in the tokens and read back exactly")
    func hexColours() {
        let blue = NSColor(hex: 0x0A63E0).usingColorSpace(.sRGB)
        #expect(blue != nil)
        #expect(abs((blue?.redComponent ?? 0) - 10.0 / 255.0) < 0.001)
        #expect(abs((blue?.greenComponent ?? 0) - 99.0 / 255.0) < 0.001)
        #expect(abs((blue?.blueComponent ?? 0) - 224.0 / 255.0) < 0.001)
    }
}
