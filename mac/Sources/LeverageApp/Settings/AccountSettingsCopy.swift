/// The owner-facing sentences of Settings' Leverage account section (FR-086).
enum AccountSettingsCopy: OwnerFacingCopy {
    case heading, summary, deleteButton
    case shareUsage, shareSummary, shareMovement, shareScreenshots, screenshotsSummary, sharing, paused, stopSharing
    case sheetTitle, whatIsDeleted, whatStays, subscription, exportOffer, exportButton
    case passwordLabel, understood, cancel, confirm, busy
    case wrongPassword, signedOut, rateLimited, subscriptionRunning, billingUnavailable, lastAdmin, unconfirmed

    var text: String {
        switch self {
        case .shareUsage: "Share how I use Leverage on this Mac"
        case .shareSummary:
            "Sharing starts on. MacInteractionKit receives tabs, timing, clicks, pointer paths, task-save results "
                + "and control layouts. We keep these schematic replays for 14 days, even if you delete your account. "
                + "Recordings omit account IDs, video, labels and text. They include pictures of this window only "
                + "if you also share screenshots."
        case .shareMovement: "Also share pointer movement"
        case .shareScreenshots: "Also share screenshots"
        case .screenshotsSummary:
            "Off unless you turn it on. After each click or tab change, sends a picture of this window. It can "
                + "show your email address, tasks, chats and project names. Credentials, billing and sign-in codes "
                + "are never pictured."
        case .sharing: "Recording · Stop"
        case .paused: "Sharing paused"
        case .stopSharing: "Stop sharing on this Mac"
        case .heading: "Leverage account"
        case .summary: "Delete your Leverage account and sign out of it everywhere."
        case .deleteButton: "Delete Account…"
        case .sheetTitle: "Delete your Leverage account?"
        case .whatIsDeleted:
            "Leverage deletes your account with its email address and password, and signs out every browser "
                + "and Mac that uses it. You can’t undo this."
        case .whatStays:
            "This Mac keeps the workspace with its projects, tasks and files, and anything you exported. "
                + "Leverage locks the workspace on this Mac at once. A new account with the same email can’t open it."
        case .subscription:
            "If you have a Leverage subscription that Stripe still charges, cancel it first in Subscription. "
                + "A subscription already set to end doesn’t stop the deletion, but the rest of the paid period is lost."
        case .exportOffer: "Export the workspace first to keep a copy you can read without Leverage."
        case .exportButton: "Export Workspace…"
        case .passwordLabel: "Current password"
        case .understood: "I understand that this deletes my Leverage account."
        case .cancel: "Cancel"
        case .confirm: "Delete Account"
        case .busy: "Deleting…"
        case .wrongPassword: "That password is not right. Nothing was deleted."
        case .signedOut: "Your sign-in ended before the account was deleted. Sign in again, then delete it."
        case .rateLimited: "Too many attempts. Wait a few minutes and try again."
        case .subscriptionRunning:
            "Your subscription is still running, so nothing was deleted. Open Subscription and choose "
                + "Cancel subscription, then delete your account. If a payment is due, pay it or wait until "
                + "the subscription ends."
        case .billingUnavailable:
            "Leverage couldn’t close your open checkout with Stripe, so nothing was deleted. Try again in a few minutes."
        case .lastAdmin:
            "You are the only admin. Make another account an admin before deleting yours."
        case .unconfirmed:
            "Leverage couldn’t confirm the deletion. Check your connection and try again."
        }
    }
}
