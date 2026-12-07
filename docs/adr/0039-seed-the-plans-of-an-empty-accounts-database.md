# 0039. Seed the plans of an empty account service database

Status: Proposed

Proposed on 5 December 2026 in pull request
[#400](https://github.com/yuric/leverage/pull/400), in a delegated run. It
waits for the owner. An overnight ruling by the orchestrator under the
owner's delegation, to accept it as written, comes first; the owner confirms
it. Once accepted, it supersedes the bullet "The seed" in
the Decision of [ADR 0037](0037-subscription-plans-in-an-admin-edited-table.md),
and nothing else in that ADR.

## Context

ADR 0037 says the `CreatePlans` migration creates Starter, Plus and Pro,
taking each Price id from `STRIPE_PRICE_<KEY>`, and that "after it, no code
reads those variables". The migration body runs only on a database that
existed before it, as production's did. On an empty database, `db:migrate`
and `db:prepare` load `db/schema.rb` and never run it, so the `plans` table
stays empty and billing stays off until an admin creates plans by hand. A new
stack, a rebuilt database or a local one is in this case, although the stack
template passes the three Price ids to every stack.
`db/seeds.rb` runs only under `db:prepare`; production's release job
(`infra/accounts/run-job.sh migrate`) runs `db:migrate` and no seeds.

## Decision

1. **A database with no plan gets the three plans.** `Plan.seed_defaults!`
   creates them with the Price ids `STRIPE_PRICE_STARTER`, `_PLUS` and `_PRO`
   hold when it runs, and `Plan.seed_empty_database!` also seeds the plan
   features' defaults, each only when its table is empty. A database that has
   a plan or feature rows is not changed, so an admin's edits stand.
2. **Two entry points run it.** `db/seeds.rb` (under `db:prepare`) and the
   rake task `accounts:seed_plans`, which the `migrate` job runs right after
   `db:migrate`. Running either again changes nothing.
3. **The migration keeps its own frozen copy** of the rows and SQL, so a
   shipped migration does not call model code that may change.
4. **A bad environment is said, not hidden.** One Price id given for two plans
   is refused with a message. Only some of the three variables set is
   warned about, since a plan with no Price keeps billing off.

## Consequences

- The three variables are read again after the migration, but only on a
  database with no plan. ADR 0037's "The seed" bullet no longer holds as
  written.
- A new environment needs the three Price ids set before its first release
  job, as the stack template already requires for billing.
- There are two copies of the three plans, the model's and the migration's.
  A test checks that they agree today.
- Rejecting this decision means reverting #400: a new database has no plans
  until an admin creates them.
