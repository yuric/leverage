# The admin page

Status: Accepted on 1 December 2026 after office hours, an eng review and a
design review with the maintainer. The requirements are in the
[main PRD](../PRD.md#admin-page) as FR-087 to FR-103; AD-1 to AD-17 here map
to them in order (AD-1 is FR-087, AD-17 is FR-103).

The admin page lets the operator of Leverage see and manage every hosted
Leverage account, and each account's [hosted apps](../hosted-apps/PRD.md),
from `accounts.ageoflever.com/admin`. It lives in the account service
(`accounts/`, [ADR 0020](../adr/0020-hosted-leverage-accounts.md),
[ADR 0021](../adr/0021-host-the-account-service-on-aws.md)) and is open only to
users with the admin role. It comes before hosted apps, which reads its
Hosted apps count of each plan's features for the live apps limit of an
account (AD-16).

## Design reference

[`wireframe.html`](wireframe.html) is a rough, self-contained sketch of the
users list, an app's detail page, the profile page and the two
confirmations, followed by the Mac card from the hosted apps proposal. The
names, emails and numbers in it are sample data.

![Wireframe of the admin users list with one user's apps expanded, an app's detail page, the profile page, and the Lock and Delete confirmations](wireframe.png)

## Why

Today nobody can see who has a Leverage account, change an account's plan
or details for support, or stop an account that misbehaves, except by
working on the production database. Hosted apps make this urgent: they put
code built for one account on Leverage's AWS, so the operator needs to see
whose apps are running and to take one down.

## Out of scope

- Admin actions inside the Mac app. The admin page is a web page on the
  account service only.
- Seeing or changing anything inside an owner's workspace. Workspaces stay
  on owners' Macs.
- Roles other than user and admin, and per-admin permissions.
- A profile page for users themselves. The profile is built so that it can
  be reused for that later.
- Bulk actions, exports and analytics across all users.

## Requirements

| ID | Requirement |
| --- | --- |
| AD-1 | Each hosted account has a role, user or admin. New accounts are users. |
| AD-2 | An operator command in the account service makes an existing account an admin from an email address given when the command runs. The address is never stored in the repository, a migration or a seed. |
| AD-3 | `/admin` and every page and action under it answer only to a signed-in, verified, unlocked admin using the browser session. Anyone else gets 403, or the sign-in page when not signed in. A request with the Mac's session (JSON or bearer) gets 406, as the account deletion page does. |
| AD-4 | The users page shows the number of accounts and of locked accounts, a case-insensitive prefix search by email, first name or last name, 40 accounts per page, newest first, and one row per account: image, name, email, role, plan, number of live apps, last sign-in and number of sign-ins. Each row has Edit, Lock (or Unlock) and Delete in v1. Apps arrives with hosted apps. |
| AD-5 | Role can be changed from the row, and plan through its own confirmation (AD-11). The plan list depends on the subscription. An ongoing subscription not set to end offers the other offered plans of the Plans page (AD-18), while it is in good standing, and End at period end unless the subscription or its collection is paused. One set to end at its ordinary period end offers Complimentary upgrade to each offered plan that costs more, in the same currency, while it is in good standing with the period end ahead. One funded by a grant that has not ended offers Return to paid plan while it is in good standing and not ending other than at its ordinary period end, and End at period end unless it is already ending or paused. Any other account offers no choice. |
| AD-6 | Apps opens, under the row, the account's apps: name, address, Private or Shared, awake or asleep, views in the last 7 days, last visit, date deployed, Details and Open. |
| AD-7 | An app's page shows its owner (linking to the profile), its Imaginarium entry and version when it has one, views in the last 7 days and all time, visitors in the last 7 days, wake-ups and server errors in the last 7 days, views per day for 14 days, its address, when it was shared, when and from which task it was deployed, its image digest, size and stack, its database's name and size, and its last visit. It offers Open, Make private, Allow share while an admin's Make private keeps the owner from sharing, Rename (AD-19) and Take down, and lists the app's earlier addresses. An admin can open any app, private ones included, and every such open is recorded (AD-17). Rename and the earlier addresses (proposed by the orchestrator under the owner's delegation, 2026-12-05). |
| AD-8 | Edit opens the account's profile: image, first name, last name, email, Set new password, role, plan, sign-in count and last sign-in, and the account's apps. Save applies every change except the plan at once; each field can also be changed on its own. The plan changes only through its own confirmation (AD-11). |
| AD-9 | Every account has a default image, drawn from its initials, until one is uploaded. Images are PNG or JPEG up to 5 MB, stored with Active Storage in an S3 bucket of the account service's AWS account, and shown only through an admin route. Use default removes an uploaded image and its stored file. |
| AD-10 | Setting a new password or a new email ends every session of that account, through the same routine password recovery uses, and a sign-in in flight with the old email cannot outlive it. A verified account stays verified after an email change, and a notice goes to the former address. If the Stripe Customer email update fails, it stays flagged as pending. The update is retried through Retry on the profile, on the next admin save, or by running `accounts:sync_stripe_emails`. |
| AD-11 | From a user’s profile, Plans shows the subscription, invoices, payment method and dated changes. An admin can change a renewing plan, grant an upgrade through an existing end date, end renewal at period end, or revoke immediately with a prorated settlement (FR-097). Every mutation requires a confirmation for that account. The [subscription changes](subscription-changes.md) requirements specify the money and access rules. |
| AD-12 | Lock asks for confirmation, then sets `disabled_at` on the account, which ends its sessions and refuses its sign-ins, workspace grants and recovery mail, as `disabled_at` does today. Once hosted apps exist, Lock also turns Share off on the account's apps, so a locked account's apps cannot be opened but are not deleted; Unlock leaves them private. Lock leaves billing as it is, and its confirmation says renewal continues and points to End at period end. A Mac signed in to the locked account locks its workspace within 15 minutes while online, and on reconnecting, through its existing hosted session check. Locked rows are shown greyed with a Locked tag. |
| AD-13 | Delete shows the account's email with a Copy button and deletes only when the admin types that email exactly. It deletes the account through the same routine as [FR-086](../PRD.md#hosted-workspace-access), so it is refused, with the same message, while Stripe would still bill the account. Once hosted apps exist it also takes down the account's apps. |
| AD-14 | The admin page refuses actions that would lock or delete the acting admin's own account or remove their admin role. The admin safeguard on owner self-deletion ([FR-086](../PRD.md#hosted-workspace-access)) refuses only the last verified, unlocked admin and returns `last_admin`. |
| AD-15 | Each account's sign-ins are counted, and its last sign-in time is kept, from the release that adds this page on. |
| AD-16 | The Hosted apps setting on each plan features card in Settings sets the live apps limit for that plan or for No subscription ([FR-190](../PRD.md#plan-features-functional-requirements)). An admin changes it without a code deploy. |
| AD-17 | Every change an admin makes, and every admin open of an app, is recorded with the acting admin's and the account's IDs, the field and the time. A password or email is never recorded. Records keep no foreign key, so they outlive the deletion of either account; a setting change has no account. |
| AD-18 | A Plans page lists the subscription plans in the order the app shows them, each with its name, key, monthly price, Offered or Retired, and the number of ongoing subscriptions on it, with Edit and New plan. A plan has a key set once and never changed, a name, a Stripe Price, what it includes (up to eight lines), a support line, a position and Offered. Saving a new Price checks with Stripe that it is an active, licensed, monthly recurring Price and takes the plan's amount and currency from it, so the price shown is what Stripe charges; the Price the plan used before still maps to the plan for existing subscribers. A retired plan is offered to nobody new and keeps its subscribers. The last offered plan cannot be retired, and plans are never deleted. The Mac app reads the plans from the service ([FR-007](../PRD.md#choosing-a-plan-and-paying-functional-requirements)). Every save is recorded (AD-17). Administrators can move rows and preview the offered cards from the list, as specified in the [admin plan catalog](plan-catalog.md). |
| AD-19 | Rename on an app's page asks for a confirmation with the new name's prefix, prefilled with the current one, and says that the old address stops working within a minute and is never used again; Leverage adds four random letters and digits ([HA-28](../hosted-apps/PRD.md#requirements)). The confirmation also offers "Allow a part of the name that starts with a brand", unticked, which lets a part of the prefix start with a brand HA-28 otherwise refuses; Leverage's own names and sign-in words stay refused. Any live app can be renamed, one an admin made private included. The change is recorded (AD-17) before it is sent, and a repeated submission renames once. Searching Apps by an address an app has left finds that app and says the address was renamed. Rename shows only while renaming is turned on. (proposed by the orchestrator under the owner's delegation, 2026-12-05; the setting proposed by the orchestrator under the owner's delegation, 2026-12-06; the brand override proposed by the orchestrator under the owner's delegation, 2026-12-07) |

## Screen design

Decided in the design review on 1 December 2026.

- **Layout and navigation.** The admin layout is up to 72rem wide. Its
  primary navigation provides Users and Settings. Detail pages show a
  back trail, such as Users › Ada Lane › Pocket to-do. The Plan
  features grid, which replaced the live apps setting, has its own
  Settings page.
- **Visual system.** The admin layout follows the Mac app's glass design,
  with a blue and lavender backdrop, a frosted toolbar, and nearly opaque
  surfaces for lists, forms, and dialogs. Its floating segmented control
  distinguishes the selected page, and the Leverage mark appears beside
  its wordmark in the toolbar. CSS custom properties define the palette
  and surfaces for the browser's light and dark appearances. Reduced
  transparency removes the backdrop and blur, leaving solid surfaces.
  Body text is 16px, headings use the system font, and counts and dates
  use tabular digits. Text contrast is at least 4.5:1 in both appearances.
  The admin page disallows inline styles and loads images only from the
  same origin. Existing regular account pages keep their current look.
- **Row actions.** In v1 each users-list row shows three buttons. They are
  Edit, Lock (Unlock on a locked row) and Delete. Apps arrives with hosted apps.
- **Narrow windows.** Below 48rem the users-list row shows the name with
  the email under it and Role and Plan as small text. The three v1 buttons
  (Edit, Lock or Unlock, and Delete) appear in a row beneath, each at least
  44px tall. Apps joins that row when hosted apps arrive. Sign-in figures
  show only on the profile. Above 48rem the full table shows.
- **Keyboard and screen readers.** Row buttons name the person, such as
  "Lock Ada Lane". The users table has real column headers. Inline role and
  plan selects are labelled. Lock and Delete confirm in a native dialog:
  focus starts on Cancel, Escape closes it, and focus returns to the button
  that opened it. The typed-email field has a label and its own error text.
  Status lines are announced, and the visible focus ring stays.
- **App page.** Under the title, one line of figures: "412 views · 38
  visitors · 21 wake-ups · 0 errors in 7 days · 1,906 views all time", with
  tabular digits and an error count above zero in the warning color. The
  owner, address, Share state and actions come next; the 14-day chart sits
  below the details. No stat tiles.
- **States.**

| Where | State | What the admin sees |
| --- | --- | --- |
| Users list | Search with no match | "No account matches ‘ad@’." and Clear search |
| Users list | Paging | Previous and Next, with "41–80 of 1,284" |
| Users list | Locked account | Grey row, a Locked tag, Unlock instead of Lock |
| Any edit | Saved | A status line at the top, "Saved Ada Lane’s profile.", until the next page |
| Any edit | Field error | The reason under the field, such as "Another account uses this email.", with the form kept as typed |
| Profile | Stripe email update still pending after a save or Retry | "Stripe didn't answer, so the Stripe email is still pending." |
| Plan | Ongoing subscription with an unrecognized Price | "Unknown plan", with the control disabled |
| Plan | Changing | The button reads "Changing plan…" and is disabled |
| Plan | Stripe failure | "Stripe could not confirm the result. Check the subscription and review again." |
| Image | Rejected | "Use a PNG or JPEG up to 5 MB." The old image stays |
| Delete | Refused while billed | "Ada still has a running subscription. Choose End at period end first, then delete the account." |

## What ships first

Version 1 of the admin page ships before hosted apps: the users list
without its Apps column, the profile without its apps, roles, Lock, Unlock,
Delete, the plan change and a live apps setting, which plan features
(AD-16) later replaced; the setting's value is not carried into the grid,
which an operator sets with each change logged. AD-6, AD-7, the apps on
the profile, Lock's Share off and Delete's take-down land with hosted apps,
which own the app records and offer the account service an admin API
([HA-19](../hosted-apps/PRD.md#requirements)).

## Done when

1. An operator runs the command with an address and that account opens
   `/admin`; a user account gets 403 and a signed-out visitor gets the
   sign-in page (AD-2, AD-3).
   (Proven: `accounts/test/models/admin_change_test.rb` "operator tasks
   promote by email and retry pending Stripe email after configuration
   returns"; `accounts/test/integration/admin_accounts_test.rb` "admin access
   requires a usable browser admin and preserves the account page policy".)
2. The users page lists accounts, and the search finds an account by name
   and by email (AD-4). With hosted apps, each account's apps open under
   its row and on their own page (AD-6, AD-7).
   (Proven: `accounts/test/integration/admin_accounts_test.rb` "users page
   searches prefixes, counts all accounts and pages newest first";
   `accounts/test/integration/admin_users_apps_test.rb` "Apps on a row points at
   the account's apps, which load on their own" and "the row's apps are the
   profile's apps, without the page around them";
   `accounts/test/integration/admin_apps_test.rb` "the profile lists the
   account's apps from the admin API" and "an app's page shows its owner and
   figures".)
3. An admin changes each profile field, uploads an image and returns to the
   default, and a password or email change signs the account out on the web
   and on the Mac (AD-8 to AD-10).
   (Proven: `accounts/test/integration/admin_accounts_test.rb` "profile saves
   all changed fields except plan and can save one field";
   `accounts/test/models/admin_change_test.rb` "profile saves audit each
   changed field without secrets and revoke credentials";
   `accounts/test/integration/admin_email_retry_test.rb` "changing the admin's
   own email revokes the signed-in browser and native sessions";
   `accounts/test/integration/admin_password_revocation_test.rb` "an admin's
   change of another account's password alone signs it out on the web and on
   the Mac";
   `accounts/test/integration/admin_profile_images_test.rb` "PNG and JPEG are
   saved from bytes and stream only to an admin browser" and "Use default
   purges the stored file and returns to the initials"; on the Mac,
   `mac/Tests/LeverageAppTests/HostedSignInTests.swift` "relaunch validates
   the hosted session, restores the workspace, and locks when the account is
   disabled".)
4. A plan change shows the price first, and Stripe's test mode shows the
   subscription on the new price. Ending at period end and revoking now
   have separate confirmations (AD-11).
   (Proven in the Stripe sandbox, not in production:
   [P18](../subscription/sandbox-acceptance.md#p18-admin-page-subscription-plan-change-plan-price-change),
   a plan change quoted before its confirmation and the subscription then
   on the new Price in Stripe, and
   [P29](../subscription/sandbox-acceptance.md#p29-admin-plan-change-and-no-plan),
   ending at period end through its own review, both of 2026-12-05.
   Revoking now was not run in the sandbox. The sandbox evidence was
   accepted by an overnight ruling of 2026-12-07 under the owner's
   delegation; the owner confirms it.)
5. A locked account cannot sign in and Unlock restores it; Delete stays
   disabled until the email is typed exactly (AD-12, AD-13).
   (Proven: `accounts/test/integration/admin_accounts_test.rb` "lock requires
   confirmation, revokes native grants and sessions, and unlock restores
   sign-in", which after Lock asserts that `UserSession.sign_in` returns nil
   for the account's address and password, and after Unlock that it issues a
   session, and "typed email must match exactly and admin deletion sends its
   own notice", whose upper-case address leaves the account in place and
   whose exact address deletes it; `accounts/test/models/admin_change_test.rb`
   "lock and deletion refuse the actor and acknowledge deletion to the former
   owner", the same sign-in, Unlock and mismatch steps on `AdminChange`;
   `accounts/test/integration/accounts_test.rb` "carrier is checked at the
   database boundary and disabled owners cannot authenticate", where a native
   sign-in of an account with `disabled_at` set answers 401;
   `accounts/test/integration/admin_markup_test.rb` "confirmations label
   dialogs and the typed email and provide separate links without
   JavaScript", where the Delete dialog's confirm button is rendered
   `disabled` for the JavaScript-enabled form, and the JavaScript-free
   confirmation page shows an enabled button (the same test requires it),
   its exact match being enforced on submission, as the typed-email test
   above shows; `accounts/test/javascript/admin_confirm_email_test.mjs`
   "Delete is disabled before anything is typed", "a partial, differently
   cased or padded email keeps Delete disabled and shows the error", "the
   exact email enables Delete, and changing it disables it again", "the
   Delete page renders an enabled button, which the script disables until
   the exact email" and "after a refused submission the page keeps Delete
   disabled and the error shown until the exact email", which run the
   shipped `public/admin.js` under `node --test` (CI runs it) against the
   real users page, Delete page and refused-submission page, parsed into
   stand-in DOM objects by `accounts/test/javascript/support/html_page.mjs`,
   with no dependency; and
   `accounts/test/integration/admin_delete_real_page_test.rb`, which reads the
   real `/admin` page and the real `/admin.js` the service serves: every Delete
   dialog's button renders `disabled` with its own account's address in
   `data-confirm-email`, the served script is the shipped file and compares
   the typed value with `===` and no trimming or case folding, the
   JavaScript-free page rejects an upper-case, padded or truncated address,
   and "the copies of the users and Delete pages in test/javascript/pages
   are what the service renders" fails when the node test's copies in
   `accounts/test/javascript/pages/` drift from the rendered pages.
   Not proven: the disabled button in a real browser (the node test's DOM
   is a stand-in that models only what `admin.js` touches), any disabled
   button without JavaScript, and the browser sign-in form's answer for a
   locked account, which the tests reach through `UserSession.sign_in` and
   the native sign-in, not the form.)
6. An admin cannot lock, delete or demote themselves (AD-14).
   (Proven: `accounts/test/integration/admin_accounts_test.rb` "own password
   change signs the operator out and self lock demotion and delete are
   forbidden"; `accounts/test/models/admin_change_test.rb` "lock and deletion
   refuse the actor and acknowledge deletion to the former owner";
   `accounts/test/models/admin_race_test.rb` "concurrent admin actions and
   owner deletions always leave a usable admin".)
7. The change log names the admin for every change in these checks, and no
   password appears in it (AD-17).
   (Proven: `accounts/test/models/admin_change_test.rb` "profile saves audit
   each changed field without secrets and revoke credentials";
   `accounts/test/integration/admin_accounts_test.rb` "lock requires
   confirmation, revokes native grants and sessions, and unlock restores
   sign-in"; `accounts/test/integration/admin_plans_test.rb` "confirmed plan
   uses the fetched price and records the attempt before Stripe changes the
   plan"; `accounts/test/integration/admin_profile_images_test.rb` "Use
   default purges the stored file and returns to the initials".)

## Build order

1. The migration: role, first and last name, image, sign-in count, last
   sign-in, the setting and the change log, with the operator command.
2. The users page and the profile, with role, names, email, password and
   image.
3. Lock, Unlock and Delete with their confirmations.
4. The plan change through Stripe.
5. The Apps sub-table and the app page, once hosted apps exist.

## Decisions from eng review

The eng review on 1 December 2026 settled the earlier open questions: a
plan cannot be started for an account with no subscription (AD-11); changes to renewing plans prorate as FR-014 does; Delete is refused while Stripe bills
(AD-13); Lock reaches the Mac through its existing 15-minute check (AD-12);
an admin's email change stays verified (AD-10); images use Active Storage on
S3 (AD-9); and `/admin` asks for the password at sign-in only.

## Source

Decided by the owner on 2026-12-01: "Keep it public". The admin page's source
stays in this public repository with the rest of the account service.

## Open questions

1. **Privacy notice.** Admins can open private apps (AD-7); the Privacy page
   should say so before hosted apps ship.
