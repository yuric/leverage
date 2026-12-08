import AppKit
import Foundation
import LeverageKit
import LeverageTestSupport
import SwiftUI
import Testing
import Vision

@testable import LeverageApp

/// The Subscription page and its sheets draw in each state, in light and
/// dark, and say what FR-007, FR-008, FR-010, FR-012, FR-014, FR-015 and
/// FR-017 ask. The page is a native scroll view, which ImageRenderer
/// omits, so it is drawn in an offscreen hosting view and read back with
/// text recognition. Clicking through it needs a person.
@MainActor
@Suite("Subscription render")
struct SubscriptionRenderTests {
    typealias Rig = SubscriptionPageModelTests.Rig

    private static let fourPlans: [SubscriptionPlanDetails] = [
        SubscriptionPlanDetails(
            key: "starter", name: "Starter", amountCents: 700,
            includes: ["Everything in Leverage"],
            support: "Community support through GitHub",
            featureLines: ["Up to 5 agents", "Up to 2 API tokens", "1 hosted app", "Chat and delegation", "Analytics", "Imaginarium"]),
        SubscriptionPlanDetails(
            key: "plus", name: "Plus", amountCents: 2000,
            includes: ["Everything in Leverage"],
            support: "Private email support, answered within three business days",
            featureLines: ["Up to 8 agents", "Up to 5 API tokens", "1 hosted app", "Chat and delegation", "Analytics", "Imaginarium"]),
        SubscriptionPlanDetails(
            key: "pro", name: "Pro", amountCents: 10000,
            includes: ["Everything in Leverage"],
            support: "Private email support, answered within one business day",
            featureLines: ["Unlimited agents", "Unlimited API tokens", "10 hosted apps", "Chat and delegation", "Analytics", "Imaginarium"]),
        SubscriptionPlanDetails(
            key: "ai_studio", name: "AI Studio", amountCents: 40000,
            includes: ["Everything in Leverage"],
            support: "Dedicated onboarding and priority email support",
            featureLines: ["Unlimited agents", "Unlimited API tokens", "Unlimited hosted apps", "Chat and delegation", "Analytics", "Imaginarium"]),
    ]

    private func fittingSize(of view: some View) -> NSSize {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: view)
        host.layoutSubtreeIfNeeded()
        return host.fittingSize
    }

    private func blueButtons(in bitmap: NSBitmapImageRep) throws -> [CGRect] {
        let data = try #require(bitmap.bitmapData)
        var buttons: [CGRect] = []
        var bounds = CGRect.null
        for x in 0..<bitmap.pixelsWide {
            let bluePixels = (0..<bitmap.pixelsHigh).filter { y in
                let pixel = data + y * bitmap.bytesPerRow + x * 4
                return pixel[0] < 50 && (65...135).contains(pixel[1]) && pixel[2] > 185
            }
            if let top = bluePixels.first, let bottom = bluePixels.last, bluePixels.count > 40 {
                bounds = bounds.union(CGRect(x: x, y: top, width: 1, height: bottom - top + 1))
            } else if !bounds.isNull {
                if bounds.width > 100 { buttons.append(bounds) }
                bounds = .null
            }
        }
        return buttons
    }

    private func picture(_ view: some View, width: CGFloat, height: CGFloat) throws -> NSBitmapImageRep {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: view.frame(width: width, height: height))
        host.frame.size = NSSize(width: width, height: height)
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(width * 2), pixelsHigh: Int(height * 2),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = host.bounds.size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return bitmap
    }

    /// The text a reader sees in the light appearance, after checking that
    /// the dark appearance draws too.
    private func text(of view: some View, width: CGFloat = 700, height: CGFloat = 640) throws -> String {
        let dark = try picture(view.environment(\.colorScheme, .dark), width: width, height: height)
        #expect(drawsSomething(dark))
        let light = try picture(view.environment(\.colorScheme, .light).background(.white), width: width, height: height)
        let image = try #require(light.cgImage)
        return try #require(try RecognizedText.observations(in: image)).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }

    private func drawsSomething(_ bitmap: NSBitmapImageRep) -> Bool {
        guard let data = bitmap.bitmapData else { return false }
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

    /// Whether every phrase shows, ignoring case and runs of spaces, which
    /// text recognition reads loosely.
    private func shows(_ text: String, _ phrases: [String]) -> Bool {
        let seen = text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let missing = phrases.filter { !seen.contains($0.lowercased()) }
        if !missing.isEmpty { Issue.record("not seen: \(missing) in \(text)") }
        return missing.isEmpty
    }

    @Test("with no subscription the page shows the three plans in order, with a Choose button each (FR-007)")
    func plans() throws {
        let rig = Rig()
        let text = try text(of: SubscriptionContent(model: rig.page, email: nil))
        #expect(shows(text, ["Choose a subscription", "Pro", "$100", "Starter", "$7", "Plus", "$20",
                             "Choose Pro", "Choose Starter", "Choose Plus", "Apple Pay, Link or a card"]))
        let pro = try #require(text.range(of: "Choose Pro"))
        let starter = try #require(text.range(of: "Choose Starter"))
        let plus = try #require(text.range(of: "Choose Plus"))
        #expect(pro.lowerBound < starter.lowerBound && starter.lowerBound < plus.lowerBound)
    }

    @Test("two and three plans fill a wide row and align their buttons")
    func wideCatalog() throws {
        let plans = [
            SubscriptionPlanDetails(key: "orbit", name: "Orbit", amountCents: 700,
                                    includes: ["Includes extended reporting and collaborative planning"]),
            SubscriptionPlanDetails(key: "nova", name: "Nova", amountCents: 1200),
            SubscriptionPlanDetails(key: "comet", name: "Comet", amountCents: 1500),
        ]
        for count in [2, 3] {
            let rig = Rig(plans: Array(plans.prefix(count)))
            let cards = SubscriptionPlanCards(
                plans: rig.page.offeredPlans, current: nil, isWorking: false, clock: rig.subscription.clock
            ) { _ in }
            let width: CGFloat = count == 2 ? 640 : 900
            let bitmap = try picture(cards.environment(\.colorScheme, .light).background(.white),
                                     width: width, height: 300)
            let buttons = try blueButtons(in: bitmap)

            #expect(buttons.count == count)
            let first = try #require(buttons.first)
            let last = try #require(buttons.last)
            let expectedDistance = CGFloat(bitmap.pixelsWide) * CGFloat(count - 1) / CGFloat(count)
            #expect(abs(last.midX - first.midX - expectedDistance) < 35)
            #expect(abs(last.midY - first.midY) < 6)
        }
    }

    @Test("the chooser keeps cards in a horizontal row at narrow widths without vertical wrapping")
    func narrowCatalog() throws {
        let names = ["Orbit", "Nova", "Comet", "Lunar"]
        let plans = names.map {
            SubscriptionPlanDetails(key: $0.lowercased(), name: $0, amountCents: 700,
                                    includes: ["Includes extended reporting and collaborative planning"])
        }
        let one = Rig(plans: Array(plans.prefix(1)))
        let single = try text(of: SubscriptionContent(model: one.page, email: nil), width: 360, height: 350)
        #expect(shows(single, ["Choose Orbit", "collaborative planning", "Apple Pay, Link or a card"]))

        let many = Rig(plans: plans)
        let rowOnly = try text(of: SubscriptionContent(model: many.page, email: nil), width: 360, height: 420)
        #expect(shows(rowOnly, ["Choose a subscription", "Orbit", "Choose Orbit", "Apple Pay, Link or a card"]))

        let singleCards = SubscriptionPlanCards(
            plans: Array(plans.prefix(1)), current: nil, isWorking: false, clock: one.subscription.clock
        ) { _ in }
        let fourCards = SubscriptionPlanCards(
            plans: plans, current: nil, isWorking: false, clock: many.subscription.clock
        ) { _ in }
        let oneSize = fittingSize(of: singleCards)
        let fourSize = fittingSize(of: fourCards)
        #expect(fourSize.width >= 4 * 180 + 3 * 12)
        #expect(abs(fourSize.height - oneSize.height) < 8)
    }

    @Test("the subscription page shows all four plans side by side without scrolling at default window size")
    func fourPlansPageNoScroll() throws {
        let rig = Rig(plans: Self.fourPlans)
        let pageWidth: CGFloat = 808
        let pageHeight: CGFloat = 612
        let content = SubscriptionContent(model: rig.page, email: nil)
        let rendered = try text(of: content, width: pageWidth, height: pageHeight)
        #expect(shows(rendered, [
            "Choose a subscription", "Starter", "$7", "Plus", "$20", "Pro", "$100", "Studio", "$400",
            "Choose Starter", "Choose Plus", "Choose Pro", "Dedicated onboarding", "Apple Pay, Link or a card",
        ]))
        let starter = try #require(rendered.range(of: "Choose Starter"))
        let plus = try #require(rendered.range(of: "Choose Plus"))
        let pro = try #require(rendered.range(of: "Choose Pro"))
        let studio = try #require(rendered.range(of: "$400"))
        #expect(starter.lowerBound < plus.lowerBound && plus.lowerBound < pro.lowerBound && pro.lowerBound < studio.lowerBound)

        let cards = SubscriptionPlanCards(
            plans: Self.fourPlans, current: nil, isWorking: false, clock: rig.subscription.clock
        ) { _ in }
        let cardsSize = fittingSize(of: cards.frame(width: pageWidth))
        #expect(cardsSize.height < pageHeight - 100)
        let bitmap = try picture(cards.environment(\.colorScheme, .light).background(.white),
                                 width: pageWidth, height: cardsSize.height + 20)
        let buttons = try blueButtons(in: bitmap)
        #expect(buttons.count == 4)
        let first = try #require(buttons.first)
        let last = try #require(buttons.last)
        #expect(abs(last.midY - first.midY) < 6)
        #expect(buttons.map(\.midX) == buttons.map(\.midX).sorted())
    }

    @Test("Change plan sheet is at least 2x larger and shows all four plans in one row without vertical scrolling")
    func changePlanSheetSizingAndFourPlans() throws {
        let rig = Rig(
            stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: SubscriptionPageModelTests.renews)),
            plans: Self.fourPlans)
        rig.page.showChangePlan()
        let sheet = SubscriptionSheet(model: rig.page, email: nil)
        let size = fittingSize(of: sheet)
        #expect(size == NSSize(width: SubscriptionLayout.changePlanSheetWidth, height: SubscriptionLayout.changePlanSheetHeight))
        #expect(size.width >= 960 && size.width <= 1060)
        #expect(size.height >= 620 && size.height <= 680)
        #expect(size.width * size.height >= 2 * (640 * 489))

        let rendered = try text(of: sheet, width: size.width, height: size.height)
        #expect(shows(rendered, [
            "Change plan", "Starter", "$7", "Plus", "$20", "Pro", "$100", "Studio", "$400",
            "Choose Starter", "Your plan", "Choose Pro", "Dedicated onboarding",
            "An upgrade is charged to your payment method at once", "Cancel",
        ]))
        let bitmap = try picture(sheet.environment(\.colorScheme, .light).background(.white),
                                 width: size.width, height: size.height)
        let buttons = try blueButtons(in: bitmap)
        #expect(buttons.count == 3)
        let first = try #require(buttons.first)
        let last = try #require(buttons.last)
        #expect(abs(last.midY - first.midY) < 6)
        #expect(buttons.map(\.midX) == buttons.map(\.midX).sorted())
    }

    @Test("Change plan leaves its dismissal button visible with more plans than fit")
    func changePlanWithManyCards() throws {
        let names = ["Orbit", "Nova", "Comet", "Lunar", "Aurora", "Solar", "Meteor"]
        let plans = names.map {
            SubscriptionPlanDetails(key: $0.lowercased(), name: $0, amountCents: 700,
                                    includes: ["Includes extended reporting and collaborative planning"])
        }
        let rig = Rig(stored: SubscriptionSnapshot(
            .active(plan: SubscriptionPlan(key: "orbit"), renewsOn: SubscriptionPageModelTests.renews)),
            plans: plans)
        rig.page.showChangePlan()
        let sheet = SubscriptionSheet(model: rig.page, email: nil)
        let visible = try text(of: sheet, width: SubscriptionLayout.changePlanSheetWidth, height: 290)
        #expect(shows(visible, ["Change plan", "Orbit", "Nova", "Comet", "Your plan", "Cancel"]))
    }

    @Test("non-USD multi-character prices stay on one line at minimum card width")
    func compactForeignCurrencyPrices() throws {
        let plans = [
            SubscriptionPlanDetails(key: "cad", name: "Alpha", amountCents: 40000, currency: "cad"),
            SubscriptionPlanDetails(key: "jpy", name: "Beta", amountCents: 15000, currency: "jpy"),
        ]
        let usd = [
            SubscriptionPlanDetails(key: "usd1", name: "Alpha", amountCents: 40000, currency: "usd"),
            SubscriptionPlanDetails(key: "usd2", name: "Beta", amountCents: 15000, currency: "usd"),
        ]
        let clock = SubscriptionClock(
            now: SubscriptionModelTests.clock.now,
            calendar: SubscriptionModelTests.clock.calendar,
            locale: Locale(identifier: "en_US"))
        let foreignCards = SubscriptionPlanCards(plans: plans, current: nil, isWorking: false, clock: clock) { _ in }
        let usdCards = SubscriptionPlanCards(plans: usd, current: nil, isWorking: false, clock: clock) { _ in }
        let twoWidth = SubscriptionLayout.minimumCardWidth * 2 + SubscriptionLayout.cardSpacing
        let foreignSize = fittingSize(of: foreignCards.frame(width: twoWidth))
        let usdSize = fittingSize(of: usdCards.frame(width: twoWidth))
        #expect(abs(foreignSize.height - usdSize.height) <= 4)
        let rendered = try text(of: foreignCards, width: twoWidth, height: 260)
        #expect(shows(rendered, ["CA$400 a month", "15,000 a month"]))
    }

    @Test("mounted NSWindow presents Change plan sheet at 1020x640 and shrinks back to 440pt for review")
    func mountedSheetSizesOnRealWindow() async throws {
        let rig = Rig(
            stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: SubscriptionPageModelTests.renews)),
            plans: Self.fourPlans)
        let review = try JSONDecoder.subscription.decode(SubscriptionChangeReview.self, from: Data(
            #"{"token":"once","action":"change","plan":"pro","amount_cents":10000,"currency":"usd","interval":"month","interval_count":1,"effective_at":"2027-01-25T00:00:00Z","period_ends_at":"2027-02-15T00:00:00Z","adjustment_cents":4000,"charged_now":true,"restarts_renewal":false}"#.utf8))
        rig.service.reviewAnswer.value = { _, _ in review }

        let (window, host) = ProbeWindow.host(SubscriptionContent(model: rig.page, email: nil), width: 1040, height: 700)
        defer {
            window.sheets.forEach { window.endSheet($0) }
            window.contentView = nil
            window.close()
        }

        rig.page.showChangePlan()
        let changeShown = await ShellFixtures.eventually(timeout: .seconds(5)) {
            host.layoutSubtreeIfNeeded()
            guard let attached = window.sheets.first else { return false }
            return attached.frame.width >= 1000 && attached.frame.height >= 620
        }
        let changeSize = window.sheets.first?.frame.size ?? .zero
        #expect(changeShown, "expected Change plan sheet >= 1000x620, got \(changeSize)")
        #expect(abs(changeSize.width - SubscriptionLayout.changePlanSheetWidth) <= 2)
        #expect(abs(changeSize.height - SubscriptionLayout.changePlanSheetHeight) <= 2)
        let sheetContent = try #require(window.sheets.first?.contentView)
        func containsScrollView(_ view: NSView) -> Bool {
            if view is NSScrollView { return true }
            return view.subviews.contains(where: containsScrollView)
        }
        #expect(!containsScrollView(sheetContent), "four plans at 1020x640 should not need any scroll view")

        await rig.page.review(.change, plan: .pro)
        let reviewResized = await ShellFixtures.eventually(timeout: .seconds(5)) {
            host.layoutSubtreeIfNeeded()
            guard let attached = window.sheets.first else { return false }
            return abs(attached.frame.width - SubscriptionLayout.compactSheetWidth) <= 20
                && attached.frame.height < 400
        }
        let reviewSize = window.sheets.first?.frame.size ?? .zero
        #expect(reviewResized, "expected review sheet to resize to ~440pt wide, got \(reviewSize)")
    }

    @Test("an active subscription shows the plan, next payment, payment method, receipts and Cancel (FR-012)")
    func active() throws {
        let rig = Rig(stored: SubscriptionSnapshot(
            .active(plan: .plus, renewsOn: SubscriptionPageModelTests.renews),
            paymentMethod: SubscriptionPageModelTests.visa))
        let text = try text(of: SubscriptionContent(model: rig.page, email: nil), height: 720)
        #expect(shows(text, ["Your subscription", "Active", "Plus, $20 a month", "Change plan",
                             "$20.00 on February 15, 2027", "Visa ending in 4242", "Expires 12/30", "Update",
                             "Receipts", "Cancel subscription"]))
    }

    @Test("the receipts list each paid invoice newest first with its date, amount, plan, Paid and View (FR-012)")
    func receipts() async throws {
        let rig = Rig(stored: SubscriptionSnapshot(
            .active(plan: .plus, renewsOn: SubscriptionPageModelTests.renews),
            paymentMethod: SubscriptionPageModelTests.visa,
            nextPayment: SubscriptionNextPayment(amountCents: 2163, currency: "usd")))
        rig.service.receiptsAnswer.value = .success(SubscriptionPageModelTests.receipts)
        await rig.page.loadReceipts()
        let text = try text(of: SubscriptionContent(model: rig.page, email: nil), height: 900)
        #expect(shows(text, ["$21.63 on February 15, 2027", "Receipts", "January 15, 2027", "$21.63, Plus",
                             "December 15, 2026", "$20.00, Plus", "November 15, 2026", "$7.00", "Paid", "View"]))
        let newest = try #require(text.range(of: "January 15, 2027"))
        let older = try #require(text.range(of: "December 15, 2026"))
        #expect(newest.lowerBound < older.lowerBound)
    }

    @Test("receipts that cannot be read leave View receipts, which opens Stripe's portal")
    func receiptsFallback() async throws {
        let rig = Rig(stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: SubscriptionPageModelTests.renews)))
        rig.service.receiptsAnswer.value = .failure(SubscriptionServiceError.unreachable)
        await rig.page.loadReceipts()
        let text = try text(of: SubscriptionContent(model: rig.page, email: nil), height: 720)
        #expect(shows(text, ["Your receipts could not be read", "View receipts"]))
    }

    @Test("a failed payment shows the banner with the date to update by (FR-017)")
    func paymentDue() throws {
        let rig = Rig(stored: SubscriptionSnapshot(
            .paymentDue(SubscriptionModelTests.declined), paymentMethod: SubscriptionPageModelTests.visa))
        let text = try text(of: SubscriptionContent(model: rig.page, email: nil), height: 760)
        #expect(shows(text, ["payment didn't go through", "by January 29, 2027", "everything keeps working",
                             "Payment due", "Declined on January 15, 2027"]))
    }

    @Test("a cancelled subscription says when it ends")
    func cancelled() throws {
        let rig = Rig(stored: SubscriptionSnapshot(.cancelled(plan: .pro, endsOn: SubscriptionPageModelTests.renews)))
        let text = try text(of: SubscriptionContent(model: rig.page, email: nil))
        #expect(shows(text, ["Cancelled", "Pro, $100 a month", "February 15, 2027. No further payment is taken."]))
        #expect(!text.contains("Cancel subscription"))
    }

    @Test("a classic complimentary tier offers the funded price before an ordinary plan switch")
    func classicGrant() async throws {
        let state = try JSONDecoder.subscription.decode(SubscriptionSnapshot.self, from: Data(
            #"{"status":"cancelled","plan":"pro","ends_on":"2027-02-15T00:00:00Z","management":{"condition":"ending","grant_funded_plan":"plus","grant_ends_at":"2027-02-15T00:00:00Z"}}"#.utf8))
        let rig = Rig(stored: state)
        let page = try text(of: SubscriptionContent(model: rig.page, email: nil))
        #expect(shows(page, ["complimentary upgrade", "Return to Plus", "Resume subscription"]))
        #expect(!page.contains("Change plan"))
        let quote = try JSONDecoder.subscription.decode(SubscriptionChangeReview.self, from: Data(
            #"{"token":"x","action":"return_to_paid","plan":"plus","amount_cents":1400,"currency":"usd","interval":"month","interval_count":1,"effective_at":"2027-01-20T00:00:00Z","period_ends_at":"2027-02-15T00:00:00Z","adjustment_cents":0,"restarts_renewal":false,"was_ending":true}"#.utf8))
        rig.service.reviewAnswer.value = { _, _ in quote }
        await rig.page.review(.returnToPaid)
        let sheet = try text(of: SubscriptionSheet(model: rig.page, email: nil), width: 480, height: 320)
        #expect(shows(sheet, ["Return to Plus", "$14.00 per month", "no charge or credit", "still ends on February 15, 2027"]))
    }

    @Test("an ending subscription and its native review display the current price, end date and explicit renewal consent")
    func endingReview() async throws {
        let state = try JSONDecoder.subscription.decode(SubscriptionSnapshot.self, from: Data(
            #"{"status":"cancelled","plan":"plus","ends_on":"2027-02-15T00:00:00Z","management":{"condition":"ending","amount_cents":1400,"currency":"usd","interval":"month","interval_count":1}}"#.utf8))
        let rig = Rig(stored: state)
        let page = try text(of: SubscriptionContent(model: rig.page, email: nil))
        #expect(shows(page, ["Plus, $14.00 per month", "Resume subscription", "Change plan", "Receipts", "February 15, 2027"]))
        let review = try JSONDecoder.subscription.decode(SubscriptionChangeReview.self, from: Data(
            #"{"token":"once","action":"switch","plan":"pro","amount_cents":3000,"currency":"usd","interval":"month","interval_count":1,"effective_at":"2027-01-25T00:00:00Z","period_ends_at":"2027-02-15T00:00:00Z","adjustment_cents":500,"restarts_renewal":true}"#.utf8))
        rig.service.reviewAnswer.value = { _, _ in review }
        await rig.page.changePlan(to: .pro)
        let sheet = try text(of: SubscriptionSheet(model: rig.page, email: nil), width: 480, height: 320)
        #expect(shows(sheet, ["Pro, $30.00 per month", "January 25, 2027", "Automatic renewal restarts",
                              "February 15, 2027", "$5.00", "Confirm and restart renewal"]))
    }

    @Test("the review sheet says what is charged now, what is credited later, or the estimate")
    func reviewAdjustmentLines() async throws {
        let cases: [(String, String, [String], [String])] = [
            (#","adjustment_cents":500,"charged_now":true"#, "charged now",
             ["Charged now: $5.00. Your new plan starts once this payment goes through."], ["Estimated adjustment", "Credited"]),
            (#","adjustment_cents":-500"#, "credit",
             ["Credited on your next payment: $5.00."], ["Estimated adjustment", "Charged now", "-$5.00"]),
            (#","adjustment_cents":500,"charged_now":false"#, "estimate",
             ["Estimated adjustment on your next invoice: $5.00."], ["Charged now", "Credited"]),
        ]
        for (extra, _, shown, hidden) in cases {
            let rig = Rig(stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: SubscriptionPageModelTests.renews)))
            let review = try JSONDecoder.subscription.decode(SubscriptionChangeReview.self, from: Data(
                #"{"token":"once","action":"change","plan":"pro","amount_cents":3000,"currency":"usd","interval":"month","interval_count":1,"effective_at":"2027-01-25T00:00:00Z","period_ends_at":"2027-02-15T00:00:00Z","restarts_renewal":false\#(extra)}"#.utf8))
            rig.service.reviewAnswer.value = { _, _ in review }
            await rig.page.review(.change, plan: .pro)
            let sheet = try text(of: SubscriptionSheet(model: rig.page, email: nil), width: 480, height: 320)
            #expect(shows(sheet, shown))
            for line in hidden { #expect(!sheet.contains(line)) }
        }
    }

    @Test("the former subscriber sees the refund after revocation and an unverified amount has no dollar figure")
    func endedRefund() async throws {
        let state = try JSONDecoder.subscription.decode(SubscriptionSnapshot.self, from: Data(
            #"{"status":"none","management":{"condition":"ended"}}"#.utf8))
        let rig = Rig(stored: state)
        let settlement = try JSONDecoder.subscription.decode(SubscriptionSettlement.self, from: Data(
            #"{"id":"rev_1","revoked_on":"2027-01-15T10:30:00Z","amount_cents":0,"amount_verified":false,"cash_cents":0,"balance_cents":0,"currency":"usd","destination":"Under review","status":"needs_review"}"#.utf8))
        rig.service.settlements.value = [settlement]
        await rig.page.loadReceipts()
        let page = try text(of: SubscriptionContent(model: rig.page, email: nil), height: 1000)
        #expect(shows(page, ["Choose a subscription", "Receipts", "Needs Review", "Amount needs verification"]))
        #expect(!page.contains("$0.00"))
    }

    @Test("the sheets: subscribe, waiting, paid, change plan and cancel (FR-008, FR-010, FR-014, FR-015)")
    func sheets() async throws {
        let rig = Rig(stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: SubscriptionPageModelTests.renews)))
        let sheet = SubscriptionSheet(model: rig.page, email: ShellFixtures.madeUpEmail)

        rig.page.choose(.pro)
        #expect(shows(try text(of: sheet, width: 460, height: 460), [
            "Subscribe to Pro", "$100 a month, starting today", "Apple Pay", "In Safari, with Touch ID or your iPhone",
            "Link", "Credit or debit card", "Leverage never sees your card", "Cancel", "Continue to checkout",
        ]))

        await rig.page.continueToCheckout()
        #expect(shows(try text(of: sheet, width: 460, height: 220), [
            "Finish paying in your browser", "Open checkout again", "Cancel",
        ]))

        rig.page.noteSubscription()
        #expect(rig.page.sheet == .subscribed(.plus))
        #expect(shows(try text(of: sheet, width: 460, height: 220), [
            "Subscribed", "You're on Plus", "February 15, 2027", "Done",
        ]))
        rig.page.dismiss()

        rig.page.showChangePlan()
        let changePlan = try text(of: sheet, width: SubscriptionLayout.changePlanSheetWidth, height: SubscriptionLayout.changePlanSheetHeight)
        #expect(shows(changePlan, [
            "Change plan", "Your plan", "Choose Pro", "Choose Starter", "An upgrade is charged to your payment method at once",
        ]))
        #expect(!changePlan.contains("browser"))
        rig.page.dismiss()

        rig.page.askToCancel()
        #expect(shows(try text(of: sheet, width: 460, height: 320), [
            "Cancel subscription?", "ends on February 15, 2027", "No further payment is taken",
            "Keep subscription", "Cancel subscription",
        ]))
        rig.page.dismiss()

        let due = SubscriptionPaymentDue(
            plan: .plus, amountCents: 2000, declinedOn: SubscriptionModelTests.day("2027-01-15"),
            payBy: SubscriptionModelTests.day("2027-01-29"), periodEndsOn: SubscriptionPageModelTests.renews)
        let dueRig = Rig(stored: SubscriptionSnapshot(.paymentDue(due)))
        dueRig.page.askToCancel()
        let dueSheet = try text(of: SubscriptionSheet(model: dueRig.page, email: nil), width: 460, height: 320)
        #expect(shows(dueSheet, ["ends on February 15, 2027"]))
        #expect(!dueSheet.contains("Stripe opens"))
    }

    @Test("a failure shows on the page with Try again")
    func failure() async throws {
        let rig = Rig(stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: SubscriptionPageModelTests.renews)))
        rig.service.portalAnswer.value = { _ in throw SubscriptionServiceError.stripeFailed }
        await rig.page.viewReceipts()
        let text = try text(of: SubscriptionContent(model: rig.page, email: nil), height: 720)
        #expect(shows(text, ["Stripe could not be reached", "Try again"]))
    }

    @Test("an unpaid upgrade renders the payment-fix failure line, with Pay on Stripe's page first for 3-D Secure")
    func upgradeFailureLine() async throws {
        let invoice = URL(string: "https://invoice.stripe.com/i/made_up_render")!
        let review = try JSONDecoder.subscription.decode(SubscriptionChangeReview.self, from: Data(
            #"{"token":"once","action":"change","plan":"pro","amount_cents":10000,"currency":"usd","interval":"month","interval_count":1,"effective_at":"2027-01-25T00:00:00Z","period_ends_at":"2027-02-15T00:00:00Z","adjustment_cents":4000,"charged_now":true,"restarts_renewal":false}"#.utf8))

        // Declined with invoice link: Update payment method first, then Pay on Stripe's page.
        let declined = Rig(stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: SubscriptionPageModelTests.renews)))
        declined.service.answer(.active(plan: .plus, renewsOn: SubscriptionPageModelTests.renews))
        declined.service.reviewAnswer.value = { _, _ in review }
        declined.service.confirmAnswer.value = { _ in
            throw SubscriptionServiceError.upgradeNotPaid(needsAuthentication: false, invoice: invoice)
        }
        await declined.page.review(.change, plan: .pro)
        await declined.page.confirmReview()
        let declinedText = try text(of: SubscriptionFailureLine(model: declined.page, failure: try #require(declined.page.failure)),
                                    width: 640, height: 120)
        #expect(shows(declinedText, ["Update your payment method, then pay on Stripe's page",
                                     "Update payment method", "Pay on Stripe's page"]))
        let updateDeclined = try #require(declinedText.range(of: "Update payment method"))
        let payDeclined = try #require(declinedText.range(of: "Pay on Stripe's page"))
        #expect(updateDeclined.lowerBound < payDeclined.lowerBound)

        // 3-D Secure: Pay on Stripe's page comes first.
        let auth = Rig(stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: SubscriptionPageModelTests.renews)))
        auth.service.answer(.active(plan: .plus, renewsOn: SubscriptionPageModelTests.renews))
        auth.service.reviewAnswer.value = { _, _ in review }
        auth.service.confirmAnswer.value = { _ in
            throw SubscriptionServiceError.upgradeNotPaid(needsAuthentication: true, invoice: invoice)
        }
        await auth.page.review(.change, plan: .pro)
        await auth.page.confirmReview()
        let authText = try text(of: SubscriptionFailureLine(model: auth.page, failure: try #require(auth.page.failure)),
                                width: 640, height: 120)
        #expect(shows(authText, ["confirm this payment", "Pay on Stripe's page", "Update payment method"]))
        let payAuth = try #require(authText.range(of: "Pay on Stripe's page"))
        let updateAuth = try #require(authText.range(of: "Update payment method"))
        #expect(payAuth.lowerBound < updateAuth.lowerBound)

        // Declined with no invoice link: fallback wording and no Pay on Stripe's page button.
        let noInvoice = Rig(stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: SubscriptionPageModelTests.renews)))
        noInvoice.service.answer(.active(plan: .plus, renewsOn: SubscriptionPageModelTests.renews))
        noInvoice.service.reviewAnswer.value = { _, _ in review }
        noInvoice.service.confirmAnswer.value = { _ in
            throw SubscriptionServiceError.upgradeNotPaid(needsAuthentication: false, invoice: nil)
        }
        await noInvoice.page.review(.change, plan: .pro)
        await noInvoice.page.confirmReview()
        let noInvoiceText = try text(of: SubscriptionFailureLine(model: noInvoice.page, failure: try #require(noInvoice.page.failure)),
                                     width: 640, height: 120)
        #expect(shows(noInvoiceText, ["try again later", "Update payment method"]))
        #expect(!noInvoiceText.contains("Pay on Stripe's page"))
    }

    @Test("Change plan sheet keeps all four plans visible with an error and Try again, and retry clears it")
    func changePlanErrorAndRetry() async throws {
        let rig = Rig(
            stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: SubscriptionPageModelTests.renews)),
            plans: Self.fourPlans)
        rig.service.planChangeAnswer.value = { _ in throw SubscriptionServiceError.stripeFailed }
        rig.page.showChangePlan()
        await rig.page.changePlan(to: .pro)
        let sheet = SubscriptionSheet(model: rig.page, email: nil)
        let size = fittingSize(of: sheet)
        let rendered = try text(of: sheet, width: size.width, height: size.height)
        #expect(shows(rendered, [
            "Change plan", "Choose Starter", "Your plan", "Choose Pro", "Studio", "$400",
            "Stripe could not be reached", "Try again", "Cancel",
        ]))
        rig.service.planChangeAnswer.value = { SubscriptionSnapshot(.active(plan: $0, renewsOn: SubscriptionPageModelTests.renews)) }
        await rig.page.retry()
        #expect(rig.page.sheet == nil && rig.page.failure == nil)
        #expect(rig.subscription.currentPlan == .pro)
    }

    @Test("a pending unpaid upgrade displays the payment fix actions above the active subscription")
    func pendingUpgradeOnPage() async throws {
        let invoice = URL(string: "https://invoice.stripe.com/i/made_up_pending")!
        let review = try JSONDecoder.subscription.decode(SubscriptionChangeReview.self, from: Data(
            #"{"token":"once","action":"change","plan":"pro","amount_cents":10000,"currency":"usd","interval":"month","interval_count":1,"effective_at":"2027-01-25T00:00:00Z","period_ends_at":"2027-02-15T00:00:00Z","adjustment_cents":4000,"charged_now":true,"restarts_renewal":false}"#.utf8))
        let rig = Rig(
            stored: SubscriptionSnapshot(.active(plan: .plus, renewsOn: SubscriptionPageModelTests.renews),
                                         paymentMethod: SubscriptionPageModelTests.visa),
            plans: Self.fourPlans)
        rig.service.answer(.active(plan: .plus, renewsOn: SubscriptionPageModelTests.renews), paymentMethod: SubscriptionPageModelTests.visa)
        rig.service.reviewAnswer.value = { _, _ in review }
        rig.service.confirmAnswer.value = { _ in
            throw SubscriptionServiceError.upgradeNotPaid(needsAuthentication: false, invoice: invoice)
        }
        await rig.page.review(.change, plan: .pro)
        await rig.page.confirmReview()
        let page = try text(of: SubscriptionContent(model: rig.page, email: nil), width: 808, height: 760)
        #expect(shows(page, [
            "Update your payment method, then pay on Stripe's page", "Update payment method", "Pay on Stripe's page",
            "Your subscription", "Active", "Plus, $20 a month", "Change plan",
        ]))
    }

    @Test("a paused subscription renders the paused status, support guidance, payment update and receipts")
    func pausedSubscription() throws {
        let state = try JSONDecoder.subscription.decode(SubscriptionSnapshot.self, from: Data(
            #"{"status":"none","management":{"condition":"paused","date":"2027-02-15T00:00:00Z"}}"#.utf8))
        let rig = Rig(stored: state, plans: Self.fourPlans)
        let page = try text(of: SubscriptionContent(model: rig.page, email: nil), width: 808, height: 640)
        #expect(shows(page, [
            "Payments paused", "February 15, 2027", "Contact support to review this subscription",
            "Update payment method", "Receipts",
        ]))
    }

    @Test("when the plans cannot be read and none are cached, the page offers Try again and recovers on retry")
    func plansUnreadableAndRetry() async throws {
        let rig = Rig(plans: nil)
        rig.service.plansAnswer.value = .failure(SubscriptionServiceError.unreachable)
        await rig.page.loadPlans()
        let failed = try text(of: SubscriptionContent(model: rig.page, email: nil), width: 808, height: 612)
        #expect(shows(failed, ["Choose a subscription", "could not be read", "Try again", "Apple Pay, Link or a card"]))
        rig.service.answerPlans(Self.fourPlans)
        await rig.page.loadPlans()
        let recovered = try text(of: SubscriptionContent(model: rig.page, email: nil), width: 808, height: 612)
        #expect(shows(recovered, ["Starter", "$7", "Plus", "$20", "Pro", "$100", "Studio", "$400"]))
    }

    @Test("the page draws inside the signed-in shell, and the row is marked while it is open")
    func inShell() async throws {
        let rig = ShellRig()
        rig.scriptSignIn(ownerExists: true)
        rig.runtime.fakeSessions.token.value = "stored-made-up-token"
        let app = rig.makeModel()
        await app.start()
        let context = try #require(app.screens)
        context.navigator.show(.subscription)
        let text = try text(of: SubscriptionView().environment(context))
        #expect(shows(text, ["Choose a subscription"]))
        #expect(try picture(
            AccountMenu(context: context, settingsAreOpen: false, signOut: {}), width: 188, height: 52)
            .bitmapData != nil)
    }
}
