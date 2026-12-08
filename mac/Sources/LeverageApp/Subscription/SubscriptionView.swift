import LeverageKit
import SwiftUI

/// Shared sizing constants for the Subscription page and Change plan sheet.
enum SubscriptionLayout {
    static let pageDetailsMaxWidth: CGFloat = 640
    static let pagePlansMaxWidth: CGFloat = 1020
    static let changePlanSheetWidth: CGFloat = 1020
    static let changePlanSheetHeight: CGFloat = 640
    static let changePlanSheetMaxHeight: CGFloat = 680
    static let compactSheetWidth: CGFloat = 440
    static let minimumCardWidth: CGFloat = 180
    static let cardSpacing: CGFloat = 12
}

/// The Subscription page, opened from the account menu and from the Needs
/// you item of a failed payment (FR-007 to FR-018). Built with no
/// arguments; the shell puts its `ScreenContext` in the environment.
struct SubscriptionView: View {
    @Environment(ScreenContext.self) private var context

    var body: some View {
        SubscriptionContent(model: context.subscriptionPage, email: context.ownerEmail)
    }
}

/// What the page draws from its model: the plans, or the subscription, and
/// the sheet that is open.
struct SubscriptionContent: View {
    let model: SubscriptionPageModel
    let email: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if model.sheet == nil, let failure = model.failure {
                    SubscriptionFailureLine(model: model, failure: failure)
                        .frame(maxWidth: SubscriptionLayout.pageDetailsMaxWidth, alignment: .leading)
                }
                if let status = model.restrictedStatus {
                    VStack(alignment: .leading, spacing: 14) {
                        Text(verbatim: status).font(.headline)
                        Text(SubscriptionCopy.reviewSupport.text)
                        Button(SubscriptionCopy.updatePaymentMethod.text) { Task { await model.updatePaymentMethod() } }
                        SubscriptionReceiptsSection(model: model)
                    }
                    .frame(maxWidth: SubscriptionLayout.pageDetailsMaxWidth, alignment: .leading)
                } else {
                    switch model.content {
                    case .choose:
                        SubscriptionPlansSection(model: model)
                            .frame(maxWidth: SubscriptionLayout.pagePlansMaxWidth, alignment: .leading)
                        if model.receiptsKey != nil {
                            SubscriptionReceiptsSection(model: model)
                                .frame(maxWidth: SubscriptionLayout.pageDetailsMaxWidth, alignment: .leading)
                        }
                    case .subscription(let details):
                        SubscriptionDetailsSection(model: model, details: details)
                            .frame(maxWidth: SubscriptionLayout.pageDetailsMaxWidth, alignment: .leading)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
        }
        .spotlightSheet(isPresented: Binding(get: { model.sheet != nil }, set: { if !$0 { model.dismiss() } })) {
            SubscriptionSheet(model: model, email: email)
        }
        .task { await model.loadOnOpen() }
        .task(id: isWaiting) {
            if isWaiting { await model.waitForPayment() }
        }
        .onChange(of: model.subscription.snapshot, initial: true) { _, _ in model.noteSubscription() }
        .task(id: model.receiptsKey) { await model.loadReceipts() }
    }

    private var isWaiting: Bool {
        if case .waiting = model.sheet { return true }
        return false
    }
}

/// A failure, in the stop colour, with Try again when trying again can help.
struct SubscriptionFailureLine: View {
    let model: SubscriptionPageModel
    let failure: SubscriptionCopy

    var body: some View {
        Group {
            if model.offersPaymentFix {
                VStack(alignment: .leading, spacing: 6) {
                    message
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        if model.prefersPayInvoiceFirst {
                            payInvoiceButton
                            updatePaymentMethodButton
                        } else {
                            updatePaymentMethodButton
                            payInvoiceButton
                        }
                    }
                }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    message
                    if model.canRetry {
                        Button(SubscriptionCopy.tryAgain.text) { Task { await model.retry() } }
                            .buttonStyle(.link)
                            .disabled(model.isWorking)
                    }
                }
            }
        }
        .font(.system(size: Tokens.FontSize.body))
    }

    private var message: some View {
        Text(failure.text)
            .foregroundStyle(Tokens.Tone.stop.foreground)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var updatePaymentMethodButton: some View {
        Button(SubscriptionCopy.updatePaymentMethod.text) { Task { await model.updatePaymentMethod() } }
            .buttonStyle(.link)
            .disabled(model.isWorking)
    }

    @ViewBuilder
    private var payInvoiceButton: some View {
        if model.invoiceURL != nil {
            Button(SubscriptionCopy.payOnStripe.text) { model.payInvoice() }
                .buttonStyle(.link)
                .disabled(model.isWorking)
        }
    }
}

// MARK: the plans (FR-007, FR-014)

private struct SubscriptionPlansSection: View {
    let model: SubscriptionPageModel

    var body: some View {
        if model.hasNoService {
            Text(SubscriptionCopy.noSubscriptionService.text)
                .font(.system(size: Tokens.FontSize.body))
                .foregroundStyle(Tokens.Palette.text2)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            plans
        }
    }

    private var plans: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(SubscriptionCopy.choosePlanHeading.text)
                    .font(.system(size: 17, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(SubscriptionCopy.choosePlanNote.text)
                    .font(.system(size: Tokens.FontSize.small))
                    .foregroundStyle(Tokens.Palette.text2)
            }
            if model.plansUnreadable {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(SubscriptionCopy.plansUnreadable.text)
                        .foregroundStyle(Tokens.Tone.stop.foreground)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(SubscriptionCopy.tryAgain.text) { Task { await model.loadPlans() } }
                        .buttonStyle(.link)
                }
                .font(.system(size: Tokens.FontSize.body))
            } else {
                SubscriptionPlanCards(
                    plans: model.offeredPlans, current: nil, isWorking: model.isWorking, clock: model.subscription.clock
                ) { model.choose($0) }
            }
            Text(SubscriptionCopy.payWith.text)
                .font(.system(size: Tokens.FontSize.small))
                .foregroundStyle(Tokens.Palette.text2)
        }
    }
}

/// A card for each plan the service offers, in its order. With `current`,
/// that plan's button reads "Your plan" and does nothing (FR-014).
struct SubscriptionPlanCards: View {
    let plans: [SubscriptionPlanDetails]
    let current: SubscriptionPlan?
    let isWorking: Bool
    let clock: SubscriptionClock
    let choose: (SubscriptionPlan) -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row
            ScrollView(.horizontal) {
                row
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var row: some View {
        SubscriptionCardRowLayout {
            ForEach(plans) { details in
                card(details)
            }
        }
    }

    private func card(_ details: SubscriptionPlanDetails) -> some View {
        let plan = details.plan
        return VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: details.name)
                .font(.system(size: Tokens.FontSize.head, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(verbatim: SubscriptionCopy.price(details, clock: clock))
                    .font(.system(size: 26, weight: .bold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Text(SubscriptionCopy.aMonth.text)
                    .font(.system(size: Tokens.FontSize.small))
                    .foregroundStyle(Tokens.Palette.text2)
                    .fixedSize()
            }
            VStack(alignment: .leading, spacing: 4) {
                // The feature lines, then the plan's own (FR-191).
                ForEach(Array(details.cardLines.enumerated()), id: \.offset) { bullet($0.element) }
                if !details.support.isEmpty { bullet(details.support) }
            }
            .frame(maxHeight: .infinity, alignment: .top)
            if plan == current {
                Button {} label: {
                    Text(SubscriptionCopy.yourPlan.text).frame(maxWidth: .infinity)
                }
                .disabled(true)
                .frame(minHeight: 36)
            } else {
                Button { choose(plan) } label: {
                    Text(SubscriptionCopy.choose(plan, plans: plans))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(isWorking)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .subscriptionPanel(highlighted: plan == current)
        .accessibilityElement(children: .contain)
    }

    private func bullet(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(verbatim: "•").accessibilityHidden(true)
            Text(verbatim: text).fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: Tokens.FontSize.small))
        .foregroundStyle(Tokens.Palette.text2)
    }
}

/// Places every plan card in a single horizontal row. Cards expand equally
/// when the available width fits all of them at `minimumWidth` or wider,
/// and keep `minimumWidth` inside the horizontal scroll fallback when the
/// container is narrower. Every card receives the tallest card's height so
/// actions stay aligned.
private struct SubscriptionCardRowLayout: Layout {
    private let minimumWidth = SubscriptionLayout.minimumCardWidth
    private let spacing = SubscriptionLayout.cardSpacing

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        let count = CGFloat(subviews.count)
        let idealWidth = count * minimumWidth + max(0, count - 1) * spacing
        let proposedWidth = proposal.width ?? idealWidth
        let width = proposedWidth.isFinite ? max(idealWidth, proposedWidth) : idealWidth
        let metrics = rowMetrics(width: width, subviews: subviews)
        return CGSize(width: width, height: metrics.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        let metrics = rowMetrics(width: bounds.width, subviews: subviews)
        var x = bounds.minX
        for card in subviews {
            card.place(at: CGPoint(x: x, y: bounds.minY), anchor: .topLeading,
                       proposal: ProposedViewSize(width: metrics.cardWidth, height: metrics.height))
            x += metrics.cardWidth + spacing
        }
    }

    private func rowMetrics(width: CGFloat, subviews: Subviews) -> (cardWidth: CGFloat, height: CGFloat) {
        let count = CGFloat(subviews.count)
        let totalSpacing = max(0, count - 1) * spacing
        let cardWidth = max(minimumWidth, (width - totalSpacing) / count)
        let proposal = ProposedViewSize(width: cardWidth, height: nil)
        let height = subviews.map { $0.sizeThatFits(proposal).height }.max() ?? 0
        return (cardWidth, height)
    }
}

// MARK: the subscription (FR-012, FR-017)

private struct SubscriptionDetailsSection: View {
    let model: SubscriptionPageModel
    let details: SubscriptionDetails

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let banner = details.banner { bannerView(banner) }
            subscriptionPanel
            if let management = model.subscription.snapshot.management,
               let funded = management.grantFundedPlan, let end = management.grantEndsAt {
                let name = model.subscription.plans.name(for: funded)
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: SubscriptionCopy.grantExplanation.filled([
                        "date": SubscriptionCopy.date(end, clock: model.subscription.clock), "plan": name
                    ]))
                    Button(SubscriptionCopy.returnToPaid.filled(["plan": name])) {
                        Task { await model.review(.returnToPaid) }
                    }
                    .disabled(model.isWorking)
                }
            }
            methodPanel
            SubscriptionReceiptsSection(model: model)
            if details.canCancel, let note = details.cancelNote {
                HStack(alignment: .center, spacing: 12) {
                    Text(verbatim: note)
                        .font(.system(size: Tokens.FontSize.small))
                        .foregroundStyle(Tokens.Palette.text2)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button(SubscriptionCopy.cancelSubscription.text) { Task { await model.reviewCancellation() } }
                        .disabled(model.isWorking)
                }
            }
        }
    }

    private func bannerView(_ body: String) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(SubscriptionCopy.bannerHeading.text).fontWeight(.semibold)
                Text(verbatim: body).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button(SubscriptionCopy.update.text) { Task { await model.updatePaymentMethod() } }
                .disabled(model.isWorking)
        }
        .font(.system(size: Tokens.FontSize.body))
        .foregroundStyle(Tokens.Tone.stop.foreground)
        .padding(14)
        .background(Tokens.Tone.stop.background, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
        .accessibilityElement(children: .combine)
    }

    private var subscriptionPanel: some View {
        VStack(spacing: 0) {
            panelHeader(SubscriptionCopy.yourSubscription.text) {
                Chip(text: details.chip.text, tone: details.chipTone)
            }
            Divider()
            row(SubscriptionCopy.plan.text) {
                Text(verbatim: details.planLine).fontWeight(.semibold)
                Spacer()
                if model.subscription.snapshot.management?.condition == "ending" {
                    Button(SubscriptionCopy.resumeSubscription.text) { Task { await model.review(.resume) } }
                        .disabled(model.isWorking)
                }
                if details.canChangePlan {
                    Button(SubscriptionCopy.changePlan.text) { model.showChangePlan() }
                        .disabled(model.isWorking)
                }
            }
            ForEach(details.rows, id: \.label) { line in
                Divider()
                row(line.label.text) {
                    Text(verbatim: line.value).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                }
            }
        }
        .subscriptionPanel()
    }

    private var methodPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            panelHeader(SubscriptionCopy.paymentMethod.text) { EmptyView() }
            Divider()
            HStack(spacing: 10) {
                Image(systemName: "creditcard").accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: details.methodTitle)
                    if let detail = details.methodDetail {
                        Text(verbatim: detail)
                            .font(.system(size: Tokens.FontSize.small, weight: details.methodDetailIsProblem ? .semibold : .regular))
                            .foregroundStyle(details.methodDetailIsProblem ? Tokens.Tone.stop.foreground : Tokens.Palette.text2)
                    }
                }
                Spacer()
                updateButton
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            Divider()
            Text(SubscriptionCopy.updateNote.text)
                .font(.system(size: Tokens.FontSize.small))
                .foregroundStyle(Tokens.Palette.text2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
        }
        .subscriptionPanel()
    }

    @ViewBuilder
    private var updateButton: some View {
        let label = Label(SubscriptionCopy.update.text, systemImage: "arrow.up.forward.square")
            .labelStyle(.titleAndIcon)
        if details.updateIsPrimary {
            Button { Task { await model.updatePaymentMethod() } } label: { label }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(model.isWorking)
        } else {
            Button { Task { await model.updatePaymentMethod() } } label: { label }
                .disabled(model.isWorking)
        }
    }

    private func panelHeader(_ title: String, @ViewBuilder trailing: () -> some View) -> some View {
        HStack {
            Text(verbatim: title)
                .fontWeight(.semibold)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            trailing()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func row(_ label: String, @ViewBuilder value: () -> some View) -> some View {
        HStack(spacing: 12) {
            Text(verbatim: label)
                .foregroundStyle(Tokens.Palette.text2)
                .frame(width: 140, alignment: .leading)
            value()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .accessibilityElement(children: .combine)
    }
}

private struct SubscriptionReceiptsSection: View {
    let model: SubscriptionPageModel

    /// The receipts, newest first (FR-012); View opens Stripe's (FR-013).
    /// When they cannot be read, View receipts opens Stripe's portal.
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(SubscriptionCopy.receipts.text).fontWeight(.semibold).accessibilityAddTraits(.isHeader)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            switch model.receipts {
            case .loading:
                Divider()
                receiptsLine(SubscriptionCopy.readingReceipts.text)
            case .loaded(let receipts) where receipts.isEmpty:
                Divider()
                receiptsLine(SubscriptionCopy.noReceipts.text)
            case .loaded(let receipts):
                ForEach(receipts) { receipt in
                    Divider()
                    receiptRow(receipt)
                }
            case .failed:
                Divider()
                HStack(spacing: 12) {
                    receiptsText(SubscriptionCopy.receiptsNote.text)
                    Spacer()
                    Button { Task { await model.viewReceipts() } } label: {
                        Label(SubscriptionCopy.viewReceipts.text, systemImage: "arrow.up.forward.square")
                            .labelStyle(.titleAndIcon)
                    }
                    .disabled(model.isWorking)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
            ForEach(model.settlements) { settlement in
                Divider()
                let clock = model.subscription.clock
                let amount = SubscriptionCopy.money(cents: settlement.amountCents, currency: settlement.currency, clock: clock)
                let status = settlement.status.replacingOccurrences(of: "_", with: " ")
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: SubscriptionCopy.refundStatus.filled(["status": status.capitalized])).fontWeight(.semibold)
                    Text(verbatim: SubscriptionCopy.date(settlement.revokedOn, clock: clock))
                    if settlement.amountVerified == false {
                        Text(SubscriptionCopy.amountUnverified.text)
                    } else {
                        Text(verbatim: SubscriptionCopy.refundDestination.filled(["amount": amount, "destination": settlement.destination]))
                    }
                    if settlement.amountVerified != false, let adjustment = settlement.adjustmentCents {
                        Text(verbatim: SubscriptionCopy.invoiceAdjustment.filled([
                            "amount": SubscriptionCopy.money(cents: adjustment, currency: settlement.currency, clock: clock)
                        ]))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
        }
        .subscriptionPanel()
    }

    private func receiptRow(_ receipt: SubscriptionReceipt) -> some View {
        let clock = model.subscription.clock
        return HStack(spacing: 12) {
            Text(verbatim: SubscriptionCopy.date(receipt.paidOn, clock: clock))
                .foregroundStyle(Tokens.Palette.text2)
                .frame(width: 140, alignment: .leading)
            Text(verbatim: SubscriptionCopy.receiptAmount(receipt, plans: model.subscription.plans, clock: clock))
            Spacer()
            Chip(text: SubscriptionCopy.paid.text, tone: .done)
            Button(SubscriptionCopy.view.text) { model.viewReceipt(receipt) }
                .buttonStyle(.link)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .accessibilityElement(children: .combine)
    }

    private func receiptsLine(_ text: String) -> some View {
        receiptsText(text)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
    }

    private func receiptsText(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: Tokens.FontSize.small))
            .foregroundStyle(Tokens.Palette.text2)
            .fixedSize(horizontal: false, vertical: true)
    }

}

// MARK: the sheets (FR-008, FR-010, FR-014, FR-015)

/// The sheet the page has open.
struct SubscriptionSheet: View {
    let model: SubscriptionPageModel
    let email: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch model.sheet {
            case .subscribe(let plan): subscribe(plan)
            case .waiting(let plan): waiting(plan)
            case .subscribed(let plan): subscribed(plan)
            case .changePlan: changePlan
            case .review(let terms) where terms.action == .cancel:
                title(SubscriptionCopy.cancelTitle.text)
                note(SubscriptionCopy.cancelBody(endsOn: terms.periodEndsAt, clock: model.subscription.clock))
            case .review(let terms) where terms.action == .returnToPaid:
                let clock = model.subscription.clock
                let name = plans.name(for: terms.plan)
                title(SubscriptionCopy.returnToPaid.filled(["plan": name]))
                note(SubscriptionCopy.reviewPrice.filled([
                    "plan": name, "price": SubscriptionCopy.recurring(terms.amountCents, terms.currency, terms.interval, terms.intervalCount, clock: clock),
                    "date": SubscriptionCopy.date(terms.effectiveAt, clock: clock)
                ]))
                if terms.equivalentArchivedPrice == true { note(SubscriptionCopy.equivalentArchivedPrice.text) }
                note((terms.wasEnding == true ? SubscriptionCopy.returnEnding : .returnRenewing)
                    .filled(["date": SubscriptionCopy.date(terms.periodEndsAt, clock: clock)]))
            case .review(let terms): review(terms)
            case .confirmCancel: confirmCancel
            case nil: EmptyView()
            }
            if let failure = model.failure {
                SubscriptionFailureLine(model: model, failure: failure)
            }
            buttons
        }
        .font(.system(size: Tokens.FontSize.body))
        .padding(Tokens.Spacing.sheet)
        .frame(
            minWidth: sheetWidth,
            idealWidth: sheetWidth,
            maxWidth: sheetWidth,
            idealHeight: model.sheet == .changePlan ? SubscriptionLayout.changePlanSheetHeight : nil,
            maxHeight: model.sheet == .changePlan ? SubscriptionLayout.changePlanSheetMaxHeight : nil
        )
        .interactiveDismissDisabled(isWaiting || model.isWorking)
    }

    private var isWaiting: Bool {
        if case .waiting = model.sheet { return true }
        return false
    }

    private var plans: [SubscriptionPlanDetails] { model.subscription.plans }

    private var sheetWidth: CGFloat {
        model.sheet == .changePlan ? SubscriptionLayout.changePlanSheetWidth : SubscriptionLayout.compactSheetWidth
    }

    private func title(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.system(size: Tokens.FontSize.head, weight: .semibold))
            .accessibilityAddTraits(.isHeader)
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text)
            .foregroundStyle(Tokens.Palette.text2)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func subscribe(_ plan: SubscriptionPlan) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                title(SubscriptionCopy.subscribeTitle(plan, plans: plans))
                note(SubscriptionCopy.startingToday(plan, plans: plans, clock: model.subscription.clock))
            }
            Text(SubscriptionCopy.youCanPayWith.text).fontWeight(.semibold)
            VStack(spacing: 0) {
                way("iphone", .applePay, .applePayDetail)
                Divider()
                way("link", .link, .linkDetail)
                Divider()
                way("creditcard", .card, .cardDetail)
            }
            .subscriptionPanel()
            note(SubscriptionCopy.checkoutNote.text)
        }
    }

    private func way(_ symbol: String, _ name: SubscriptionCopy, _ detail: SubscriptionCopy) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .frame(width: 28, height: 28)
                .background(Tokens.Palette.inset, in: RoundedRectangle(cornerRadius: Tokens.Radius.chip))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(name.text).fontWeight(.semibold)
                Text(detail.text)
                    .font(.system(size: Tokens.FontSize.small))
                    .foregroundStyle(Tokens.Palette.text2)
            }
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
    }

    private func waiting(_ plan: SubscriptionPlan) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                title(SubscriptionCopy.finishPaying.text)
            }
            note(SubscriptionCopy.waitingBody(plan, plans: plans, clock: model.subscription.clock))
        }
    }

    private func subscribed(_ plan: SubscriptionPlan) -> some View {
        var renewsOn: Date?
        if case .active(_, let day) = model.subscription.state { renewsOn = day }
        return VStack(alignment: .leading, spacing: 8) {
            Chip(text: SubscriptionCopy.subscribedChip.text, tone: .done)
            title(SubscriptionCopy.youreOn(plan, plans: plans))
            note(SubscriptionCopy.subscribedBody(
                plan, plans: plans, renewsOn: renewsOn, email: email, clock: model.subscription.clock))
        }
    }

    private var changePlan: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(SubscriptionCopy.changePlanTitle.text)
                .font(.system(size: 17, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            ViewThatFits(in: .vertical) {
                changePlanCards.fixedSize(horizontal: false, vertical: true)
                ScrollView { changePlanCards }
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private var changePlanCards: some View {
        VStack(alignment: .leading, spacing: 12) {
            SubscriptionPlanCards(
                plans: model.offeredPlans, current: model.subscription.currentPlan, isWorking: model.isWorking,
                clock: model.subscription.clock
            ) { plan in
                Task { await model.changePlan(to: plan) }
            }
            note(SubscriptionCopy.changePlanNote.text)
        }
    }

    private func review(_ terms: SubscriptionChangeReview) -> some View {
        let clock = model.subscription.clock
        let price = SubscriptionCopy.recurring(terms.amountCents, terms.currency, terms.interval, terms.intervalCount, clock: clock)
        let name = plans.name(for: terms.plan)
        return VStack(alignment: .leading, spacing: 10) {
            title(terms.action == .resume ? SubscriptionCopy.resumeSubscription.text : SubscriptionCopy.confirmPlan.text)
            note(SubscriptionCopy.reviewPrice.filled([
                "plan": name, "price": price, "date": SubscriptionCopy.date(terms.effectiveAt, clock: clock)
            ]))
            if terms.restartsRenewal {
                note(SubscriptionCopy.renewsAgain.filled(["date": SubscriptionCopy.date(terms.periodEndsAt, clock: clock)]))
            }
            let adjustment = SubscriptionCopy.money(cents: terms.adjustmentCents, currency: terms.currency, clock: clock)
            if terms.chargedNow == true {
                note(SubscriptionCopy.chargedNow.filled(["amount": adjustment]))
            } else if terms.adjustmentCents < 0 {
                let credit = SubscriptionCopy.money(cents: -terms.adjustmentCents, currency: terms.currency, clock: clock)
                note(SubscriptionCopy.creditedNextPayment.filled(["amount": credit]))
            } else {
                note(SubscriptionCopy.estimatedAdjustment.filled(["amount": adjustment]))
            }
        }
    }

    private var confirmCancel: some View {
        var endsOn: Date?
        if case .subscription(let details) = model.content { endsOn = details.endsOn }
        return VStack(alignment: .leading, spacing: 10) {
            title(SubscriptionCopy.cancelTitle.text)
            note(SubscriptionCopy.cancelBody(endsOn: endsOn, clock: model.subscription.clock))
        }
    }

    @ViewBuilder
    private var buttons: some View {
        HStack(spacing: 8) {
            Spacer()
            switch model.sheet {
            case .subscribe:
                Button(SubscriptionCopy.cancel.text) { model.dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button { Task { await model.continueToCheckout() } } label: {
                    Label(SubscriptionCopy.continueToCheckout.text, systemImage: "arrow.up.forward.square")
                        .labelStyle(.titleAndIcon)
                }
                .buttonStyle(PrimaryButtonStyle())
                .keyboardShortcut(.defaultAction)
                .disabled(model.isWorking)
            case .waiting where model.checkoutPaid:
                Button(SubscriptionCopy.done.text) { model.dismiss() }
                    .buttonStyle(PrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
            case .waiting:
                Button(SubscriptionCopy.cancel.text) { Task { await model.cancelCheckout() } }
                    .keyboardShortcut(.cancelAction)
                    .disabled(model.isWorking)
                Button(SubscriptionCopy.openCheckoutAgain.text) { Task { await model.openCheckoutAgain() } }
                    .disabled(model.isWorking)
            case .subscribed:
                Button(SubscriptionCopy.done.text) { model.dismiss() }
                    .buttonStyle(PrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
            case .review(let terms) where terms.action == .cancel:
                Button(SubscriptionCopy.keepSubscription.text) { model.dismiss() }.keyboardShortcut(.cancelAction)
                Button(SubscriptionCopy.cancelSubscription.text, role: .destructive) { Task { await model.confirmReview() } }
                    .disabled(model.isWorking)
            case .review(let terms):
                Button(SubscriptionCopy.back.text) { model.dismiss() }.keyboardShortcut(.cancelAction)
                Button(terms.restartsRenewal ? SubscriptionCopy.confirmRenewal.text : SubscriptionCopy.confirmPlan.text) {
                    Task { await model.confirmReview() }
                }
                .buttonStyle(PrimaryButtonStyle())
                .keyboardShortcut(.defaultAction)
                .disabled(model.isWorking)
            case .changePlan:
                Button(SubscriptionCopy.cancel.text) { model.dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(model.isWorking)
            case .confirmCancel:
                Button(SubscriptionCopy.keepSubscription.text) { model.dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(model.isWorking)
                Button(SubscriptionCopy.cancelSubscription.text, role: .destructive) {
                    Task { await model.confirmCancel() }
                }
                .disabled(model.isWorking)
            case nil:
                EmptyView()
            }
        }
    }
}

extension View {
    /// A white card with a thin rim, as the Subscription page's panels are drawn.
    func subscriptionPanel(highlighted: Bool = false) -> some View {
        background(Tokens.Palette.surface, in: RoundedRectangle(cornerRadius: Tokens.Radius.card))
            .overlay(
                RoundedRectangle(cornerRadius: Tokens.Radius.card)
                    .strokeBorder(highlighted ? Tokens.Palette.primary : Tokens.Palette.line,
                                  lineWidth: highlighted ? 2 : 1)
            )
    }
}
