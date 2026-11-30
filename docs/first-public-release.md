# Leverage first public Mac release

Product requirements · November 29, 2026

## Outcome

A first-time visitor goes to ageoflever.com, downloads Leverage in one click, creates one Leverage account, and opens their board on a supported Mac. They can start with signup or download. The first invitation contains the public website URL. Everything else the user needs must be reachable from there.

**Launch decision.** The release owner sends that invitation only after a tester completes the live journey below and the owner records the result. A local build, a successful deployment, and an email sent by the identity service each prove only one part of that journey.

## What the visitor sees

| Entry point | Required behavior |
| --- | --- |
| Sticky header | Show **Download for Mac** and **Sign up** together. Keep both reachable while scrolling, on a narrow screen, with keyboard navigation and at increased text size. Preserve access to the existing navigation and visible keyboard focus. |
| Below the Leverage screenshot | Repeat **Download for Mac** immediately below the preview. Both Download buttons fetch the same file directly, including for signed-out visitors. |
| Before download | Show Apple Silicon, the exact macOS and Docker Desktop versions tested for this release, and internet access for setup. Link to short install instructions. Before the rehearsal, confirm the intended first user’s Mac matches the test configuration. Expand the compatibility claim only as additional combinations pass. On Intel, Windows or mobile, keep requirements and signup readable. |
| Website signup | **Sign up** opens Leverage’s hosted registration. Existing users can sign in. After email verification and sign-in, return to an HTTPS page on Age of Lever that confirms success and offers the same Download action and installation instructions. Refreshing this page must work on the deployed static site. |
| Mac first launch | **Sign in with Leverage** opens the system browser, with signup and recovery available. The callback returns the user to the app and opens their board. If the browser is closed or the attempt expires, the Mac offers **Try again**. |
| Help | From install instructions and first-run errors, offer setup help and a working support route. Use the repository’s issue tracker for ordinary problems and private reporting for security issues. Tell users which app/macOS/Docker versions to include and to omit credentials, codes and personal workspace content. |

Keep the existing blue-and-gold page, board preview, Handoff section above Imaginarium, and interactive marketing demo. Its simulated workflow stays labeled as a preview.

## One Leverage account

- Use one production identity directory for web and Mac. The proposed implementation is Amazon Cognito managed login with one user pool, verified email, and separate public OAuth clients for the website and native app. Both clients identify a person by the same issuer and subject. Reuse an existing production Leverage directory if one is identified before provisioning.
- Website and app both support signup, sign-in, verification resend, password recovery and sign-out. A repeat signup points the person toward sign-in or recovery. Expired codes, cancellations, missing mail and temporary service outages have a retry path. Verify delivery to an ordinary external address eligible for public signup.
- Use authorization code flow with PKCE S256, state, nonce and explicit registered callbacks. Bind each callback to the initiating session and client, validate signature, issuer, audience, expiration and verified email, and consume each transaction once. Use an app-owned browser callback for Mac and a dedicated HTTPS callback on the canonical web host. Both site domains must enter the flow successfully. Keep credentials out of the static bundle, callback history, analytics and logs. Store persistent app session material in macOS Keychain.
- The local service also enforces the verified identity before it creates or opens the workspace. Bind first ownership atomically and preserve it across retries, relaunch, reinstall over the same data, password reset and verified email changes. Production builds replace the development password setup. An empty installation creates one workspace on first sign-in. A different subject sees a prompt to sign in as its owner and cannot read or overwrite its data.
- The signed-in owner can reopen local work offline while the local session is valid. Allow up to seven days after the last successful online owner validation. Show when an internet connection is required again. Validate at launch and on reconnection when online. Lock immediately on a definitive rejection, and require online reauthentication when the seven days expire. Verify the boundary with a controlled clock. Signing out locks local access immediately, clears local authentication material, and preserves the workspace. Permanent account deletion or disabling blocks online access at the next identity check. A disconnected Mac locks by the same seven-day deadline. Local data stays on disk. Re-registering an email never grants access to that data. Explain this consequence before deletion. Web and app use the same credentials and manage their sessions separately.
- Keep boards, files and AI-provider credentials on the Mac. Explain what is sent to the identity service during signup and to the selected AI provider when a user runs a task. The user can sign up, install and open their board without billing or AI-provider setup.

## Installer and first use

1. Build the Apple Silicon disk image from a tagged commit on checked, merged `main`. Integrate the local packaging work with the current app and production sign-in. Include the runnable app, required helpers and matching local API image. Pin dependencies fetched on first launch, including PostgreSQL. A new user can install without a GitHub login, source checkout, Xcode, Homebrew, terminal commands or a developer’s configuration.
2. Developer ID sign the app and its nested executables with hardened runtime and timestamp. Sign the DMG, obtain Apple notarization and staple as appropriate. Verify signatures, the stapled ticket and Gatekeeper against the exact artifact to be distributed. Record the SHA-256 after final packaging.
3. Show Finder instructions to open the DMG, drag Leverage into Applications and launch it. Detect missing or stopped Docker Desktop. Offer its official installer or an action to start Docker, then **Retry** in place. Show progress for first-run downloads and server startup. A missing network, interrupted download or restart can be retried without resetting the workspace or duplicating setup.
4. On the board, the user can pick an Imaginarium item and send it to their board, or add a task. Verify a named example survives quitting and reopening the app. If running it needs AI-provider access, explain what to configure and show the task’s actual state. Verify any claim of a delivered result with a real supported provider configuration, including the builder, reviewer and orchestrator required by the shipped rules. Keep simulated handoffs visibly identified. The signup and install acceptance test ends with a usable, persistent board.

## Publish and maintain “latest”

The two website links always target `https://github.com/yuric/leverage/releases/latest/download/Leverage-macOS-arm64.dmg`. Use an immutable version tag per build and the same asset filename per release. The public release notes list the version, tested requirements, install steps, known limitations, checksum and help link. [GitHub’s direct release links](https://docs.github.com/en/repositories/releasing-projects-on-github/linking-to-releases)

| Order | Owner and evidence |
| --- | --- |
| 1. Establish prerequisites | The maintainer confirms the production identity directory and grants the required provisioning access. The release operator verifies a valid Developer ID signing identity and a working Apple notarization profile. Identify a clean Apple Silicon Mac or suitable VM, an external test inbox and a person who can respond to first-user reports. |
| 2. Prepare production identity | The implementation owner deploys managed signup, email delivery and recovery, plus the website callback and success pages through the checked site workflow. Keep public acquisition buttons hidden, including the success-page Download action, while the DMG is in draft. Exercise web registration, external email, return, sign-out and reset with a direct test entry point. Preserve the production directory and stable IDs during application deploys and rollbacks. |
| 3. Stage the exact artifact | After required checks pass on the release commit, upload the final DMG and checksum to a draft GitHub release. The tester browser-downloads that draft using maintainer-authorized access and rehearses Finder installation with Gatekeeper enabled. Start with no Leverage data, developer tools, preloaded container images or existing provider sessions. Exercise both signup orders against the production identity service with this exact draft DMG, using the test entry point for website signup and the draft asset for installation. Record the exact passing Mac and Docker versions for publication. |
| 4. Promote | Keep every installer in draft until its production account and installation tests pass. Explicitly mark the approved stable release **Latest**. Set `make_latest=false` on other eligible releases. From a logged-out browser, follow the permanent URL, download the entire file, compare its SHA-256 and confirm the expected version. Serialize promotions and confirm Latest still targets the tested tag. |
| 5. Publish the website | Enable the sticky and below-preview actions and the success-page Download through the existing checked marketing deployment to S3 and CloudFront after both public destinations work. Check the deployed HTML, callback routing, and all three button placements on HTTPS at both the apex and www. |
| 6. Invite | Complete the live acceptance checks below. Record the tag, commit, artifact digest, notarization result, site deploy run, compatibility, test outcomes and owner in the release record. Give the first user the website URL, the supported Mac requirements and the help route. |

## Acceptance on the public site

| Test | Pass condition |
| --- | --- |
| Download first | In a logged-out browser on a clean supported Mac, click Download on the live site, install via Finder, and open Leverage with normal Gatekeeper settings. Follow the app signup path using an external inbox, verify the email, return to the app, and open the board. Confirm that this same account can sign in on the website. |
| Sign up first | In another clean session, start from the other public hostname with a fresh test identity. Verify email, land on the confirmation page, download there, install and sign in on the Mac without registering again. Confirm the same stable subject on both surfaces using redacted test evidence. |
| First useful action | In the shipped Imaginarium, open **Pocket to-do**, choose **Try it** and **Send to Ready**, then find the new card on the board. Quit and reopen, then sign out and sign in. The owner sees the same task exactly once. A setup dependency or missing provider gives an actionable message and preserves the task. |
| Recovery and isolation | Exercise missing/stopped Docker, interrupted first-run download, canceled browser return, verification resend and password reset. Recovery resumes the same installation. The account still owns its task after recovery. Unknown, expired or replayed callbacks and a different person’s sign-in leave the workspace locked to its owner. |
| Public presentation | Both Download placements yield identical verified bytes on both domains. Sign up, help and the post-verification return work with a keyboard. Check a narrow viewport and unsupported device. Neither a prerequisite nor an error leaves the user guessing what to do next. |

The tester records the last completed step and observed error for any failure. Never put email addresses, tokens, passwords, verification codes or workspace data in a public release record. The maintainer checks in with the first user through the agreed support channel and records whether they reached their board, with their permission.

## If launch fails

Pause invitations. If an artifact is defective, roll Latest back to the last verified compatible release, check its anonymous download and checksum again, and withdraw the bad asset under the release owner’s control. On the first release, take the defective download out of service at GitHub as well as on the site. For a signup outage, show an availability message at the affected entry points and preserve existing accounts and workspaces. Redeploy the site through its normal workflow, verify both hostnames after cache invalidation, and repeat the failed journey before resuming. Preserve local data on rollback. Never start an older app against an incompatible workspace schema.

## Starting point for implementation

Checked November 29 against public GitHub and the live site. The marketing site is online. GitHub lists no releases and the permanent DMG URL returns HTTP 404. A locally signed Apple Silicon DMG exists and has exercised startup with its bundled API image. It predates current main, lacks verified notarization, and uses the development login. Production shared signup, external email delivery, a clean install of the final artifact and both public journeys still need implementation or release evidence. Publish the exact tested versions from that rehearsal before enabling the buttons.

The release owner can begin identity provisioning and notarization setup in parallel. Those external dependencies determine whether tonight’s invitation is feasible. Billing, workspace sync between Macs, migration of internal development workspaces, an in-app updater and other operating systems are outside this first release.

[Current Leverage implementation](https://github.com/yuric/leverage/blob/e8b269ea85725df87e98f42d6f614b5da659b84e/docs/IMPLEMENTATION.md) · [Apple distribution guide](https://developer.apple.com/documentation/xcode/packaging-mac-software-for-distribution) · [Docker Mac installation](https://docs.docker.com/desktop/setup/install/mac-install/) · [Cognito managed signup](https://docs.aws.amazon.com/cognito/latest/developerguide/managed-login-endpoints.html) · [Leverage support](https://github.com/yuric/leverage/issues) · [Private security reports](https://github.com/yuric/leverage/security/advisories/new)
