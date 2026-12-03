import LeverageKit
import SwiftUI

/// What a tab or section shows in place of a feature the owner's plan does
/// not include (FR-195): the feature's name, that the plan does not include
/// it, and See plans, which opens the Subscription page. The tab stays in the
/// side pane, and nothing the feature made is deleted; it shows again at the
/// read that turns the feature back on (FR-197). The shell puts its
/// `ScreenContext` in the environment.
struct LockedFeatureView: View {
    let feature: PlanFeature
    @Environment(ScreenContext.self) private var context

    var body: some View {
        LockedFeaturePanel(
            name: context.subscription.featureName(feature),
            seePlans: { context.navigator.show(.subscription) })
    }
}

/// The locked panel itself, drawn from the feature's name.
struct LockedFeaturePanel: View {
    let name: String
    let seePlans: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "lock.fill")
                .font(.system(size: 28))
                .foregroundStyle(Tokens.Palette.text2)
                .accessibilityHidden(true)
            Text(verbatim: name)
                .font(.system(size: Tokens.FontSize.head, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            Text(verbatim: SubscriptionCopy.locked(name))
                .font(.system(size: Tokens.FontSize.body))
            Text(SubscriptionCopy.featureLockedNote.text)
                .font(.system(size: Tokens.FontSize.small))
                .foregroundStyle(Tokens.Palette.text2)
                .multilineTextAlignment(.center)
            Button(SubscriptionCopy.seePlans.text, action: seePlans)
                .buttonStyle(PrimaryButtonStyle())
                .padding(.top, 4)
        }
        .frame(maxWidth: 420)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// How many agents or API tokens there are, with "Over your plan's N"
/// beside that number while it is above the plan's count (FR-194), drawn in
/// the wait colour. Nothing is removed, paused or stopped.
struct OverPlanCountNote: View {
    let feature: PlanFeature
    let over: PlanOverCount

    var countText: String { SubscriptionCopy.held(feature, count: over.count) }
    var overText: String { SubscriptionCopy.over(over.limit) }
    var spokenText: String { "\(countText). \(overText)" }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(verbatim: countText)
                .foregroundStyle(Tokens.Palette.text2)
            Text(verbatim: overText)
                .foregroundStyle(Tokens.Tone.wait.foreground)
        }
        .font(.system(size: Tokens.FontSize.small, weight: .medium))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: spokenText))
    }
}
