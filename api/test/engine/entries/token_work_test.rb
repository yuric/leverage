require "test_helper"
require_relative "handoff_support"
require_relative "../token_world"

# An API token that carries out work (FR-065, FR-071, FR-072, FR-077,
# FR-082; ADR 0024 items 5 to 7, 12, 13 and 16 to 19). Every check reads
# Providers.runs_work? and the harness, so it is proven in TokenWorld's copy
# of the contract, where OpenRouter carries out work on a made-up harness;
# with the real descriptors no token is a candidate.
class TokenWorkTest < ActiveSupport::TestCase
  include HandoffSupport
  include TokenWorld

  setup { use_scenario(lease_length_seconds: 3600) }

  def start_requests(seat) = HelperRequest.where(seat_id: seat.id, kind: "start_seat").order(:requested_at, :id).to_a

  # A builder on its own Claude login, with an OpenRouter token below it.
  def login_then_token(**token)
    login = scenario.credential(provider: "claude", model: "claude-opus-5-5")
    token = working_token(scenario, **token)
    seat = scenario.seat(role: "builder", credential: login, model: "claude-opus-5-5", wanted_running: true,
      run_state: "running")
    [ login, token, seat ]
  end

  # --- candidates (rule 1, FR-071, FR-082) ------------------------------------------------

  test "while every token provider says it carries out no work, a token is no candidate, whatever it carries" do
    tokens_switched_off
    login, token, seat = login_then_token

    assert_equal [ login.id ], Leverage::Candidates.for(seat).map(&:id)
    assert_not_includes Leverage::Providers.runnable, token.provider
  end

  test "FR-071: with the real descriptors a Claude API token below the seat's own runs on opencode and is a candidate" do
    login = scenario.credential(provider: "claude", model: "claude-opus-5-5")
    token = scenario.token_credential(provider: "claude_api", model: "claude-sonnet-5-5", run_spend_ceiling: "2.00")
    seat = scenario.seat(role: "builder", credential: login, model: "claude-opus-5-5")

    assert_equal [ login.id, token.id ], Leverage::Candidates.for(seat).map(&:id)
    assert_equal "opencode", Leverage::Providers.harness_for(token.provider)
  end

  test "once its provider carries out work on a harness, a token below the seat's own is a candidate" do
    tokens_run_work
    login, token, seat = login_then_token

    assert_equal [ login.id, token.id ], Leverage::Candidates.for(seat).map(&:id)
  end

  test "a token with no model or no per-run spend ceiling is never a candidate" do
    tokens_run_work
    login, _token, seat = login_then_token(model: nil)
    working_token(scenario, run_spend_ceiling: nil)

    assert_equal [ login.id ], Leverage::Candidates.for(seat).map(&:id)
  end

  test "FR-082: a handoff to a token of another group runs the token's own model" do
    tokens_run_work
    _login, token, seat = login_then_token

    assert_equal TokenWorld::MODEL, Leverage::Candidates.model_for(seat, token)
    assert_nil Leverage::Candidates.effort_for(seat, token)
  end

  test "FR-082: within one group the seat's model is kept only when the catalog lists it for the token's provider" do
    seat = scenario.seat(role: "builder", credential: scenario.credential(provider: "claude"), model: "claude-opus-5-5")
    listed = scenario.token_credential(provider: "claude_api", model: "claude-sonnet-5-5")

    assert_equal "claude-opus-5-5", Leverage::Candidates.model_for(seat, listed)

    seat.update!(model: "claude-haiku-5-5")
    assert_equal "claude-sonnet-5-5", Leverage::Candidates.model_for(seat, listed)
    seat.update!(model: "")
    assert_equal "claude-sonnet-5-5", Leverage::Candidates.model_for(seat, listed)
  end

  # --- start_seat (ADR 0024 item 6, FR-077) ----------------------------------------------

  test "a start on a login names its kind and harness and carries no ceiling" do
    login = scenario.credential(provider: "codex")
    seat = scenario.seat(role: "builder", credential: login, model: "")
    request = Leverage::SeatRuns.start(scenario.context, seat, Leverage::SeatRuns::Placement.new(credential: login, work: nil))

    assert_equal({ "role" => "builder", "provider" => "codex", "credential_kind" => "login", "harness" => "codex",
                   "model" => nil, "effort" => nil }, request.params)
  end

  test "a handoff to a token starts the run with the token's harness, kind, model and per-run spend ceiling" do
    tokens_run_work
    login, token, seat = login_then_token(run_spend_ceiling: "2.50")
    task = scenario.task(state: "working", builder: seat)

    written = events_written { assert_completed(report_limit(login, seat, task: task, reset_at: from_now(3600))) }

    switched = written.find { |event| event.type == "credential.switched" }
    assert_equal [ token.id, login.id, TokenWorld::MODEL ],
      [ switched.subject_id, switched.payload["from_credential_id"], switched.payload["model"] ]
    start = start_requests(seat).last
    assert_equal token.id, start.credential_id
    assert_equal({ "role" => "builder", "provider" => TokenWorld::PROVIDER, "credential_kind" => "api_token",
                   "harness" => TokenWorld::HARNESS, "model" => TokenWorld::MODEL, "effort" => nil,
                   "run_spend_ceiling" => "2.5", "task_id" => task.id }, start.params)
  end

  test "a new token still goes below every login (ADR 0024 item 19)" do
    tokens_run_work
    token = working_token(scenario)
    login = scenario.credential(added: false)
    Leverage::CredentialOrder.new(scenario.workspace_id).place(login)

    assert_equal [ login.id, token.id ], Credential.where(workspace_id: scenario.workspace_id).order(:position).pluck(:id)
  end

  # --- a running token's limit and sign-out (ADR 0024 items 12 and 13) -------------------

  # A builder whose run is on the token below its own login, which is
  # limited with a reset time, so nothing takes the work over at once.
  def running_on_token
    tokens_run_work
    login, token, seat = login_then_token
    scenario.limit_credential(login, reset_at: from_now(7200))
    task = scenario.task(state: "working", builder: seat)
    task.update!(credential_id: token.id)
    seat.update!(run_credential_id: token.id)
    [ login, token, seat, task ]
  end

  test "while its provider carries out no work, a report on a token is invalid" do
    tokens_switched_off
    token = scenario.token_credential(provider: "openrouter", model: TokenWorld::MODEL, run_spend_ceiling: "2.00")
    seat = scenario.seat(role: "builder", credential: scenario.credential)
    task = scenario.task(state: "working", builder: seat)
    task.update!(credential_id: token.id)

    error = assert_raises(T::Invalid) { report_limit(token, seat, task: task) }
    assert_equal "Only an added credential that carries out work is reported on.", error.message
  end

  test "a spend limit has no reset time, even when the report names one, until a Verify passes" do
    _login, token, seat, task = running_on_token

    written = events_written do
      assert_completed(report_limit(token, seat, task: task, window: "spend", reset_at: from_now(86_400)))
    end

    reached = written.first
    assert_equal [ "credential.limit_reached", "spend", nil ],
      [ reached.type, reached.payload["window"], reached.payload["reset_at"] ]
    token.reload
    assert_not_nil token.limited_since
    assert_nil token.limited_until
    assert token.limited?(from_now(30 * 86_400))
    assert_equal "credential_limit", open_hold(task).reason

    verify = queue_request("verify", credential: token, state: "picked_up",
      params: { "provider" => token.provider, "credential_kind" => "api_token" })
    helper_command("report_request_result", { "id" => verify.id,
                                              "result" => result_body(checks: [ check("token_works") ], tool_version: nil) })
    assert_nil token.reload.limited_since
  end

  test "a rate limit on a token keeps its reset time" do
    _login, token, seat, task = running_on_token
    reset = from_now(600)

    assert_completed(report_limit(token, seat, task: task, window: "five_hour", reset_at: reset))
    assert_in_delta reset, token.reload.limited_until, 0.001
  end

  test "a token that stops working opens Token stopped working, with Verify and Remove, under credential_signed_out" do
    _login, token, seat, task = running_on_token

    written = events_written { assert_completed(report_signed_out(token, seat, task: task)) }

    assert_equal %w[credential.signed_out hold.opened inbox.opened job.queued], written.map(&:type)
    hold = open_hold(task)
    assert_equal [ "credential_signed_out", token.id ], [ hold.reason, hold.credential_id ]
    item = InboxItem.find_by!(hold_id: hold.id)
    assert_equal [ "token_stopped", token.id, %w[verify remove other], "open" ],
      [ item.kind, item.credential_id, item.choices, item.state ]
    assert_equal({ "kind" => "token_stopped" }, written[-2].payload)
  end

  test "a login that stops working still opens Account signed out" do
    tokens_run_work
    login = scenario.credential(provider: "claude")
    seat = scenario.seat(role: "builder", credential: login)
    task = scenario.task(state: "working", builder: seat)

    assert_completed(report_signed_out(login, seat, task: task))
    assert_equal "account_signed_out", InboxItem.find_by!(hold_id: open_hold(task).id).kind
  end

  test "a passed Verify of the stopped token closes its hold and resolves its item with verify" do
    _login, token, seat, task = running_on_token
    assert_completed(report_signed_out(token, seat, task: task))
    hold = open_hold(task)

    verify = queue_request("verify", credential: token, state: "picked_up",
      params: { "provider" => token.provider, "credential_kind" => "api_token" })
    written = events_written do
      assert_completed(helper_command("report_request_result", { "id" => verify.id,
        "result" => result_body(checks: [ check("token_works") ], tool_version: nil) }))
    end

    assert_equal %w[credential.verified hold.closed inbox.resolved], written.map(&:type).first(3)
    assert_not_nil hold.reload.closed_at
    assert_equal({ "choice" => "verify" }, written[2].payload)
    assert_equal "resolved", InboxItem.find_by!(hold_id: hold.id).state
  end

  test "Remove of the stopped token resolves its item with remove, and the task waits on what still blocks it" do
    login, token, seat, task = running_on_token
    assert_completed(report_signed_out(token, seat, task: task))
    hold = open_hold(task)

    written = events_written { assert_completed(owner_command("remove_credential", { "id" => token.id })) }

    assert_equal %w[credential.removed inbox.resolved job.withdrawn], written.map(&:type)
    assert_equal({ "choice" => "remove" }, written[-2].payload)
    assert_nil Credential.find_by(id: token.id)
    assert_nil hold.reload.closed_at, "the seat's own login resets later, and its due time ends the wait"
    assert_equal login.limited_until, Leverage::Candidates.due_at(seat, task.reload, scenario.database_now)
  end

  test "Remove of the stopped token closes its hold when the seat's own login is available" do
    login, token, seat, task = running_on_token
    assert_completed(report_signed_out(token, seat, task: task))
    hold = open_hold(task)
    login.update!(limited_since: nil, limited_until: nil)

    written = events_written { assert_completed(owner_command("remove_credential", { "id" => token.id })) }

    assert_equal %w[credential.removed hold.closed credential.switched inbox.resolved job.withdrawn], written.map(&:type)
    assert_equal({ "choice" => "remove" }, written[-2].payload)
    assert_not_nil hold.reload.closed_at
    assert_equal login.id, task.reload.credential_id
  end

  test "a token a seat runs on, or one a running task records, still cannot be removed" do
    tokens_run_work
    _login, token, seat = login_then_token
    task = scenario.task(state: "working", builder: seat)
    task.update!(credential_id: token.id)

    assert_refused "credential_in_use", owner_command("remove_credential", { "id" => token.id })
  end

  test "Sign in again stays for a login only" do
    tokens_run_work
    token = working_token(scenario)

    assert_raises(T::Invalid) { owner_command("sign_in_again", { "id" => token.id }) }
  end

  # --- FR-072 -----------------------------------------------------------------------------

  test "FR-072: a harness that cannot run commands is passed over for a build criterion still open, not for a review" do
    tokens_run_work(can_run_commands: false)
    login, token, seat = login_then_token
    task = scenario.task(state: "working", builder: seat)

    assert_equal [ login.id ], Leverage::Candidates.for(seat, work: task).map(&:id)

    Criterion.where(task_id: task.id, kind: "build").update_all(state: "passed")
    assert_equal [ login.id, token.id ], Leverage::Candidates.for(seat, work: task.reload).map(&:id)
  end

  test "FR-072: a harness that cannot act is passed over while the task has an approved outward action" do
    tokens_run_work(can_act: false)
    login, token, seat = login_then_token
    task = scenario.task(state: "working", builder: seat, actions: [ { kind: "publish", description: "Made-up post" } ])

    assert_equal [ login.id, token.id ], Leverage::Candidates.for(seat, work: task).map(&:id)

    Action.where(task_id: task.id).update_all(state: "approved")
    assert_equal [ login.id ], Leverage::Candidates.for(seat, work: task).map(&:id)
  end

  # Eligibility reads the same answer through the seat's first available
  # candidate (HD-4): a seat whose only credential's harness cannot run
  # commands is offered no task with a build criterion to pass.
  test "FR-072: Eligibility offers a seat on a harness that cannot run commands no Ready task with a build criterion" do
    tokens_run_work(can_run_commands: false)
    seat = scenario.seat(role: "builder", credential: working_token(scenario), model: TokenWorld::MODEL)
    task = scenario.task(state: "ready")

    assert_nil Leverage::Eligibility.next_task(seat)
    assert_not Leverage::Eligibility.may_claim?(seat, :task, task: task)
  end

  test "FR-072: Eligibility offers the same task to a seat on a harness that can run commands" do
    tokens_run_work
    seat = scenario.seat(role: "builder", credential: working_token(scenario), model: TokenWorld::MODEL)
    task = scenario.task(state: "ready")

    assert_equal task.id, Leverage::Eligibility.next_task(seat)&.id
    assert Leverage::Eligibility.may_claim?(seat, :task, task: task)
  end

  # An outward action needs a harness that can act only once it is approved
  # (FR-072), and an action is approved after the review passes, so a Ready
  # task with an action is still offered to a seat whose harness cannot act.
  test "FR-072: Eligibility offers a Ready task whose action is not yet approved to a seat on a harness that cannot act" do
    tokens_run_work(can_act: false)
    seat = scenario.seat(role: "builder", credential: working_token(scenario), model: TokenWorld::MODEL)
    task = scenario.task(state: "ready", actions: [ { kind: "publish", description: "Made-up post" } ])

    assert_equal task.id, Leverage::Eligibility.next_task(seat)&.id
  end

  test "FR-072: the made-up harness that can do both is passed over for neither" do
    tokens_run_work
    login, token, seat = login_then_token
    task = scenario.task(state: "working", builder: seat, actions: [ { kind: "publish", description: "Made-up post" } ])
    Action.where(task_id: task.id).update_all(state: "approved")

    assert_equal [ login.id, token.id ], Leverage::Candidates.for(seat, work: task).map(&:id)
  end
end
