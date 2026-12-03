# Adversarial review of beta setup

Claude Fable 5.2 reviewed the seven-item draft on December 2, 2026, at the
Claude CLI's maximum effort setting. The returned assistant message and
usage metadata both identified `claude-fable-5-2`.

The reviewer received the draft and the credential read, Add and result
transitions, installer, Add model, registration and verification
controllers and live-app Docker tool. The review used no tools. Its
initial conclusion was that the release gate and the lifecycle of an
unfinished login needed decisions before implementation.

| Finding | Change in the revised PRD |
| --- | --- |
| A guided Docker download cannot prove a Docker-free launch. | Separate the runtime evaluation from the Docker-free release. Rehearse the six independent onboarding repairs on the supported beta runtime. |
| A standalone builder needs a way to retain and push the approved image. | Count the pusher and guest, compare native and VM options, prove pre-approval refusal and exact registry digest, and rehearse dump/restore and rollback. |
| A terminal failure and an interrupted check need explicit recovery semantics. | Define each visible state. Keep failed logins editable and removable, as requested. Resume by request ID and supersede a stalled attempt atomically. |
| Retrying after a follower timeout can collide with the existing ID. | Cover same-sheet and reopened-sheet retry, unanswered commands and late helper reports. Keep login recovery isolated from token secrets. |
| Unverified rows can leak into consumers of the existing list. | Read pending logins separately, refresh without an event and test single-login removal, local cleanup and replay. |
| A refused download and an unreachable host look alike. Install can stay busy. | Distinguish the existing failure values and recover the install request after a follower timeout. Exercise the vendor scripts early in a clean helper environment. |
| Vendor changes can invalidate the catalog again. | Include a read-only destination check in beta release rehearsal. A standing scheduled check would be separate operational work. |
| Native registration still needs browser verification. | State that step explicitly and verify the same neutral registration notice without a cookie. Use the existing sign-in guidance before verification. |
| A generated shell command may differ from vendor instructions. | Check clipboard text against the documented invocation, storing a literal command where necessary. Verify the reopened-sheet case after login recovery. |
| Signup can leave a visitor without a usable download. | Test the hosted account page’s existing download and give the visitor a beta-request path when it is unavailable. |

The owner selected Docker-free evaluation for both the workspace and live-app
builds, and marketing buttons opening the existing registration page. The
reviewer's guided-download proposal is an interim option. Shipping a new
token recovery flow would expand the observed login issue. The acceptance
tests instead cover isolation from pending API tokens.

## Implementation review

Each item has its own Fable 5.2 adversarial review at maximum effort.
The pull requests contain the full item, accepted criteria, findings and
their disposition. Related changes share a pull request.

| Item | Pull request |
| --- | --- |
| 1. Docker-free workspace and live-app evaluation | [Runtime research and proposed ADR](https://github.com/yuric/leverage/pull/171) |
| 2. Native signup | [Hosted account registration on Mac](https://github.com/yuric/leverage/pull/167) |
| 3. Provider installation and recovery | [Installer recovery](https://github.com/yuric/leverage/pull/170) |
| 4. Retry an unfinished login | [Unfinished login recovery](https://github.com/yuric/leverage/pull/169) |
| 5. Edit or remove an unfinished login | [Pending login management](https://github.com/yuric/leverage/pull/169) |
| 6. Copy a manual install command | [Manual install fallback](https://github.com/yuric/leverage/pull/170) |
| 7. Homepage signup | [Homepage signup and withdrawal fallback](https://github.com/yuric/leverage/pull/168) |
