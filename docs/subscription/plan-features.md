# Plan features

This document is the contract between the subscription service and the Mac
app for what each plan unlocks (FR-189 to FR-197): the features, their
defaults, the answer of `GET /subscription/plans`, and how the app applies
them.

## The features

The list of features is fixed in code, in this order. An admin turns each
on or off for each plan and, for a counted feature, sets its count. A
feature that needs new code to enforce is a new row here, not an admin
setting.

| Key | Name | Counted | What it controls |
| --- | --- | --- | --- |
| `agents` | Agents | yes | Connect: the agents in the roster that are not removed, app-run and connected alike |
| `api_tokens` | API tokens | yes | Credentials > Add token: the API tokens of every provider |
| `hosted_apps` | Hosted apps | yes | Deploying an app: the live apps, enforced by the hosting service through the live apps limit |
| `chat` | Chat and delegation | no | The Chat tab: its mentions, replies and New task (FR-127 to FR-131, FR-135). A task's delegate (FR-133) and mentions in its Comments (FR-132) stay available |
| `analytics` | Analytics | no | The Analytics section of the Rules tab (FR-155) |
| `imaginarium` | Imaginarium | no | The Imaginarium tab (FR-030) |

## Who gets which features

- An owner with a subscription that is active, payment due, or cancelled
  but not yet ended gets the features of that subscription's plan,
  retired plans included.
- Everyone else, including an owner whose subscription ended, gets the
  features of **No subscription**, which has its own settings card and is
  unavailable for purchase.
- A build with no subscription service (every build but the public one)
  applies no feature: everything is on and nothing is counted.
- A public build that has never read the plans, or whose subscription's
  plan is not in the list it read, applies no feature until it has read
  them.
- A public build that has not yet heard of the owner's subscription from
  the service, as on the first launch after an upgrade while offline,
  applies no feature until it has: an unknown subscription is not No
  subscription. This was decided on the owner's behalf on 2026-12-04
  ([question 58](../IMPLEMENTATION.md#questions-for-the-owner)).
- Features never stop a run that has started.

## Defaults

A new plan starts with the features of No subscription. A blank count is
unlimited. "Off" means the plan does not include the feature.

| Feature | No subscription | Starter ($7) | Plus ($20) | Pro ($100) |
| --- | --- | --- | --- | --- |
| Agents | 3 | 5 | 8 | unlimited |
| API tokens | 1 | 2 | 5 | unlimited |
| Hosted apps | 1 | 1 | 1 | 10 |
| Chat and delegation | off | on | on | on |
| Analytics | off | on | on | on |
| Imaginarium | on | on | on | on |

Three agents let an owner with no subscription finish the Core loop: two
General agents on two providers, the second reviewing, and one more.
Every account gets one free hosted app, as the owner decided on 1 December
2026 (HA-18).

## The admin page

The Plan features section in admin Settings has a horizontally browsable
row of cards (FR-190). No subscription comes first, followed by the reverse
of the offered customer catalog, including its tie-breaker. Retired plans
come last. A catalog reorder updates the Settings order on its next read.
Each paid plan card shows its price at the top and marks retired plans Retired. Each feature has a switch.
Counted features also have a limit field that accepts a whole number of
at least 1 or a blank for unlimited. Turning a feature off retains its
limit.

One Save applies all edits atomically. A conflicting change identifies the
setting and keeps the draft for review. Edits to untouched settings survive. An invalid limit names the plan
and feature and prevents the save. Each changed setting is recorded as an
admin change (FR-103) with no account and the field
`feature_<feature key>@<plan key>`, or `@none` for No subscription, for
example `feature_agents@plus`. As for every admin change, no value is
recorded. The Plans page shows each plan's feature lines above its own
lines.

## `GET /subscription/plans`

The answer gains two members and each plan two more; every earlier member
is unchanged.

```json
{
  "features": [
    { "key": "agents", "name": "Agents", "counted": true },
    { "key": "chat", "name": "Chat and delegation", "counted": false }
  ],
  "no_subscription": {
    "features": {
      "agents": { "enabled": true, "limit": 3 },
      "chat": { "enabled": false, "limit": null }
    },
    "feature_lines": ["Up to 3 agents", "1 API token", "1 hosted app",
      "Imaginarium"]
  },
  "plans": [
    {
      "key": "plus", "name": "Plus", "amount_cents": 2000, "currency": "usd",
      "interval": "month", "includes": ["Everything in Leverage"],
      "support": "Private email support, answered within three business days",
      "offered": true,
      "features": {
        "agents": { "enabled": true, "limit": 8 },
        "chat": { "enabled": true, "limit": null }
      },
      "feature_lines": ["Up to 8 agents", "Up to 5 API tokens",
        "1 hosted app", "Chat and delegation", "Analytics", "Imaginarium"]
    }
  ]
}
```

The example shortens `features`; the service always answers every
feature.

- `features` lists every feature in the order of the table above. The
  `features` of a plan and of `no_subscription` hold every feature by key.
- `limit` is a whole number of at least 1 for a counted feature that is on
  with a count, and `null` for an unlimited counted feature, for a feature
  that is not counted, and for any feature that is off. A feature that is
  off keeps its count in the database, so turning it back on restores it.
- `feature_lines` are the service's words for the features that are on,
  in the table's order. The plan cards and the Subscription page show them
  before the plan's own `includes` lines. Agents read "Up to N agents",
  "1 agent" when N is 1, or "Unlimited agents". API tokens read "Up to N
  API tokens", "1 API token" or "Unlimited API tokens". Hosted apps read
  "N hosted apps", "1 hosted app" or "Unlimited hosted apps". A feature
  that is not counted reads as its name. A feature that is off has no
  line.
- The Mac ignores a feature key it does not know. A feature it knows that
  the answer leaves out is on and unlimited, so an older service never
  locks anything.

## The live apps limit

`GET /hosting/v1/accounts/{account_id}/live-apps-limit` answers the
`hosted_apps` count of the account's features as above: 0 when the
feature is off, and 2147483647 when it is unlimited. The hosting service
refuses a new app at the limit with `app_limit_reached`, including the
first app at a limit of 0, and it leaves live apps alone when the limit
falls below their number.

## How the Mac applies them

- **A count is checked when something is added.** Connect and Add token
  read the plans and the subscription again first, then refuse when the
  number already there is at the count, with a message that names the
  plan's count and offers See plans. Nothing already there is removed,
  paused or stopped when a count falls. Agents and Credentials say "Over
  your plan's N" beside the count until the number is back within it.
- **A feature that is off is shown locked, not hidden.** Its tab or
  section stays where it is and shows a panel that names the feature, says
  the plan does not include it, and offers See plans, which opens the
  Subscription page. Data the feature made before is kept, and it shows
  again when the feature is back on. The command menu (FR-146) opens the
  same panel for a locked tab.
- **Changes take effect without a restart.** The app reads the plans and
  the subscription when it starts, when it becomes active, every five
  minutes while it runs, when the Subscription page opens, and before
  Connect or Add token checks a count.
- **Only the hosted apps limit is enforced by a service.** The Mac's
  checks run in the app, whose code is open source, like the rest of it.
