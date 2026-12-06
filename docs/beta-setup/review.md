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

Fable 5.2 reviewed each initial item at maximum effort. The owner selected
Opus 5.5 at maximum effort for the remaining reviews.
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

## December 4 verification record

The owner approved a signed beta.6 with all five Mac fixes and chose local
testing in place of CAIO. Its source, `9e7d897c`, contains the three
merge commits below. The five native registration source files also match
the files in the reviewed signup PR byte for byte.

| Items | Fable 5.2 approval | Passing Mac CI | Merge |
| --- | --- | --- | --- |
| 2 | [2b99651e](https://github.com/yuric/leverage/pull/167#issuecomment-7371070673) | [#167](https://github.com/yuric/leverage/actions/runs/47056596418/job/144081629060) | `b64af277` |
| 4 and 5 | [Retry](https://github.com/yuric/leverage/pull/169#issuecomment-7372831850) and [management](https://github.com/yuric/leverage/pull/169#issuecomment-7372832320) at `86003da3` | [#169](https://github.com/yuric/leverage/actions/runs/47064605083/job/144110799576) | `ef666bf2` |
| 3 and 6 | [Install](https://github.com/yuric/leverage/pull/170#issuecomment-7375190755) and [Copy](https://github.com/yuric/leverage/pull/170#issuecomment-7375191383) at `ab256adb` | [#170](https://github.com/yuric/leverage/actions/runs/47082887234/job/144171345603) | `d0211fc8` |

The [published beta.6](https://github.com/yuric/leverage/releases/tag/v0.1.0-beta.6)
build ID was `4043797e-f0a1-49aa-8996-4e72a3229076`. Its disk image had SHA-256
`d1d2cfc8ab87bee101a09e680e159bc872ecdba33299789a31b5ea9ec0bcdf46`.
The signed app, signed helper and instrumented source were exercised in
separate runs on the M3 Ultra. Provider installers used private home
directories on a development Mac with system tools installed.
The [fresh signup rehearsal](https://github.com/yuric/leverage/pull/167#issuecomment-7398450409)
used the signed app. The login interruption, old-volume upgrade and
paste-and-resume probes used beta.6 source with injected failures.
The separate `ab256adb` panel probe delivered Command-Shift-C as a window
event and read back the Copied accessibility text. Keyboard use in the
signed window remains unverified. The owner waived the spoken VoiceOver
run on December 5, 2026, in the orchestration session. The upgrade and
independent restore used the bundled API images, with config digests
`sha256:cc8af36707dd9615c072b3741c484caf55ff32628f41fb8a454f995524bdbf8c`
(beta.4) and
`sha256:06f8af6f5c1f2a86be4fb6316044b26e96b370011711f3e10b95fe2bd04274bf`
(beta.6).

On December 3 the owner directed use of the existing account for the
website rehearsal. The account was already verified before publication.
Its account-page download matched the disk image above. In a separate run on December 3 on the M3 Ultra, the same disposable
login signed into the signed beta.6 app identified above. The release
operator keeps both observations in the build’s
`homepage-account-journey.json` receipt. It identifies the designated
login and carries no keyed account-UUID match.
The hosted account page also offered Request beta access when its
download flag was off. The homepage's unavailable-download layout ran
in the local browser suite. Opus reviewed the [final homepage PR](https://github.com/yuric/leverage/pull/168#issuecomment-7400939641).
After [publication](https://github.com/yuric/leverage/actions/runs/47362219169),
both buttons on each live hostname passed keyboard navigation at 1280 ×
800 and 320 × 256. The public catalogs and signed update feed still
matched the release.

The private Docker-free workspace, builder and two-launch checks passed
[workspace CI](https://github.com/yuric/leverage/actions/runs/47275423104/job/144848072282),
[builder CI](https://github.com/yuric/leverage/actions/runs/47275202687/job/144951730470)
and [reopen CI](https://github.com/yuric/leverage/actions/runs/47338354534/job/145059574116).
Opus reviewed the [workspace](https://github.com/yuric/leverage/pull/254#issuecomment-7403049453),
[builder](https://github.com/yuric/leverage/pull/259#issuecomment-7402942368),
[reopen](https://github.com/yuric/leverage/pull/281#issuecomment-7412674537)
and the [public CI fix](https://github.com/yuric/leverage/pull/314#issuecomment-7411089549).
The private app code hash was `431ccf8875ddb9d044578b375e331854f28ac922`.
Its two launches checked one created task, each session after revocation
and the lock refusal at startup. The builder's 27 assertions per image
used a local development approval fixture. The hosted image's release
permit stopped it before the registry rehearsal. The proposed
[runtime ADR](../adr/0032-evaluate-an-app-managed-linux-runtime.md) lists
both open acceptance blocks, including export with Docker stopped,
writable cutover, reverse restore, permits, offline access, sweep and
backup.
