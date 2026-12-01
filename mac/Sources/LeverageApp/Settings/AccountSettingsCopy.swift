/// The owner-facing sentences of Settings' Leverage account section (FR-086).
enum AccountSettingsCopy: OwnerFacingCopy {
    case heading, summary, deleteButton
    case sheetTitle, whatIsDeleted, whatStays, exportOffer, exportButton
    case passwordLabel, understood, cancel, confirm, busy
    case wrongPassword, signedOut, rateLimited, unconfirmed

    var text: String {
        switch self {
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
        case .unconfirmed:
            "Leverage couldn’t confirm the deletion. Check your connection and try again."
        }
    }
}
