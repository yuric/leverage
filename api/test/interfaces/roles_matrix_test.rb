require "test_helper"
require_relative "../support/http_calls"

# "No seat can read or change anything outside what the Roles table allows"
# (PRD Release acceptance criteria; Roles table, roles.json), checked as a
# matrix over the contract instead of a hand-written list of roles.
#
# The cases come from two files: the roles of api/contract/roles.json, and
# the operations of api/contract/registry.json whose tag is "agent" (the
# interface schema's agent calls). For every role, General included, and
# every such operation:
#
# - an operation the role does not list is called by a seat of that role and
#   refused: a claim with not_eligible, a briefing read with 404, any other
#   call with a refusal that ranks no lower than forbidden in the registry's
#   precedence order. A seat of the wrong role that holds the very work the
#   call names is refused forbidden. Nothing is written;
# - an operation the role lists is called by a seat of that role, on work it
#   holds, and is not refused for the role's reason (forbidden, not_eligible)
#   and not signed out.
#
# A new role is covered at once. A new agent operation fails the coverage
# tests below until a role lists it and this file says how to call it (FAMILY).
#
# What this does not show: that a listed operation succeeds (a listed call
# may still be refused for its state, its holder or a rule), or that an
# operation's own tests hold; those are in the operation's tests.
class RolesMatrixTest < ActionDispatch::IntegrationTest
  include OpenapiAssertions
  include HttpCalls

  T = Leverage::Transitions

  ROLES = Leverage::Contract.load("roles.json").fetch("roles").to_h { |row| [ row.fetch("role"), row.fetch("operations") ] }.freeze
  REGISTRY = Leverage::Contract.registry
  AGENT_OPERATIONS = REGISTRY.fetch("operations").select { |op| op.fetch("tag") == "agent" }.map { |op| op.fetch("operation_id") }.freeze

  # Refusal codes that rank no lower than forbidden (PRD L548), from the registry.
  HOLDER_CAUSES = begin
    refusals = REGISTRY.fetch("refusals")
    cutoff = refusals.find { |refusal| refusal.fetch("code") == "forbidden" }.fetch("precedence")
    refusals.select { |refusal| refusal["precedence"] && refusal["precedence"] <= cutoff && !refusal["claims_only"] }
            .map { |refusal| refusal.fetch("code") }.freeze
  end
  ROLE_REASONS = %w[forbidden not_eligible].freeze

  # How each agent operation is called: the kind of work it names.
  FAMILY = {
    "claim_next_task" => :claim, "claim_next_review" => :claim, "claim_next_job" => :claim,
    "get_task_briefing" => :briefing, "get_review_briefing" => :briefing,
    "acknowledge_task_briefing" => :task, "heartbeat_task" => :task, "start_criterion" => :task, "pass_criterion" => :task,
    "ask_question" => :task, "request_access" => :task, "report_cost" => :task, "submit_task" => :task, "release_task" => :task,
    "add_comment" => :task, "resolve_tag" => :task, "downgrade_tag" => :task,
    "get_question" => :question, "get_access_response" => :access_response,
    "start_action" => :action, "report_action_done" => :action,
    "heartbeat_review" => :review, "release_review" => :review, "acknowledge_review_briefing" => :review, "give_verdict" => :review,
    "submit_job_result" => :job,
    "get_next" => :any, "get_command" => :any, "get_join" => :any, "get_chat" => :any, "create_task" => :any,
    "report_model" => :any, "declare_capabilities" => :any, "start_mention" => :any, "get_mention" => :any,
    "reply_to_mention" => :any, "report_mention_cost" => :any
  }.freeze
  # The families whose call, on work a seat holds, is refused forbidden
  # when the seat's role does not list it.
  HELD_FORBIDDEN = %i[task action review job].freeze
  CLAIM_OF = { "claim_next_task" => :task, "claim_next_review" => :review, "claim_next_job" => :job }.freeze

  setup do
    @scenario = Scenario.new
    @worker = @scenario.seat(role: "builder", credential: @scenario.credential(provider: "claude"))
    @reviewer = @scenario.seat(role: "reviewer", credential: @scenario.credential(provider: "codex"))
  end

  test "the matrix has every role of the registry, General included, and every agent operation" do
    assert_equal REGISTRY.fetch("lists").fetch("seat_roles").sort, ROLES.keys.sort
    assert_includes ROLES.keys, "general"
    assert_operator AGENT_OPERATIONS.size, :>, 30
    assert_equal AGENT_OPERATIONS.sort, (HttpCalls.served.select { |op| op.fetch("tag") == "agent" }.map { |op| op.fetch("operation_id") }).sort
  end

  test "every agent operation is listed by some role, and every listed operation is an agent operation" do
    listed = ROLES.values.flatten.uniq
    assert_empty AGENT_OPERATIONS - listed, "an agent operation in no role's list reaches no seat and no test"
    assert_empty listed - AGENT_OPERATIONS, "a role lists an operation that is not an agent operation"
    ROLES.each { |role, operations| assert_equal operations.uniq, operations, "#{role} lists an operation twice" }
  end

  test "every agent operation has a way to be called here" do
    assert_empty AGENT_OPERATIONS - FAMILY.keys, "add the new operation to FAMILY, with the way to call it"
    assert_empty FAMILY.keys - AGENT_OPERATIONS, "FAMILY names an operation that is not an agent operation"
  end

  ROLES.each do |role, listed|
    AGENT_OPERATIONS.each do |operation_id|
      next unless FAMILY.key?(operation_id)

      if listed.include?(operation_id)
        test "#{role} lists #{operation_id}: its seat is not refused for its role" do
          assert_not_refused_for_role(role, operation_id)
        end
      else
        test "#{role} does not list #{operation_id}: its seat is refused" do
          assert_refused_outside_role(role, operation_id)
        end
      end
    end
  end

  private

  # A seat the app runs, on a login of its own. A seat that reports its own
  # model or opens a mention is one that connected on its own (no credential),
  # which is how those calls are made; prompt: true makes it so.
  def seat_of(role, prompt: false)
    return @scenario.seat(role: role, provider: "claude", model: "") if prompt

    provider = { "builder" => "gemini", "reviewer" => "grok" }.fetch(role, "claude")
    @scenario.seat(role: role, credential: @scenario.credential(provider: provider))
  end

  def token(seat) = @scenario.token_for(seat)

  # Sets work up through the transition function. A seat of a role that
  # cannot do the setup step (an acknowledgement by a seat of the wrong
  # role) is let be: acknowledged: false.
  def engine(command, seat, params, strict: true)
    outcome = T.apply(T::Request.new(command: command, workspace_id: @scenario.workspace_id, caller_kind: "seat",
      caller_id: seat.id, key: new_key("setup"), request_hash: SecureRandom.hex(32), params: params))
    assert outcome.completed?, "setup #{command}: #{outcome.refusal&.code}" if strict
    outcome
  end

  def counts = [ Event.count, Command.where.not(outcome: "refused").count, Task.pluck(:state, :holder_seat_id).sort_by(&:to_s) ]

  # A call: path ids, body and query for operation_id against work held by
  # holder (a seat of the right role), the work made now.
  Target = Struct.new(:ids, :body, :query, keyword_init: true)

  def target(operation_id, holder)
    case FAMILY.fetch(operation_id)
    when :claim then claim_work(operation_id, holder)
    when :briefing
      if operation_id == "get_task_briefing"
        Target.new(ids: { "id" => working_task(holder).id })
      else
        Target.new(ids: { "id" => open_review_of(@scenario.task(state: "in_review"), holder).id })
      end
    when :task then task_target(operation_id, holder)
    when :question
      task = working_task(holder)
      Target.new(ids: { "id" => task.id, "qid" => @scenario.question(task, outcome: "answered", blocking: false).id })
    when :access_response then access_target(holder)
    when :action then action_target(holder)
    when :review then review_target(operation_id, holder)
    when :job then job_target(holder)
    else any_target(operation_id)
    end
  end

  # Work that waits to be claimed: for a job, one of the kind the seat's
  # role claims (an outside seat is offered the orchestrator's kind).
  def claim_work(operation_id, seat)
    case CLAIM_OF.fetch(operation_id)
    when :task then @scenario.task(state: "ready")
    when :review then @scenario.task(state: "in_review")
    else @scenario.job(kind: job_kind(seat), task: @scenario.task(state: "backlog"))
    end
    Target.new(ids: {})
  end

  # The job kind for a seat: the planner's contract draft, and for any other
  # seat the orchestrator's rule check (a General seat claims either).
  def job_kind(seat) = seat.role == "planner" ? "contract_draft" : "rule_check"

  def task_target(operation_id, holder)
    job = nil
    if %w[report_cost add_comment].include?(operation_id) && holder.role == "reviewer"
      task = @scenario.task(state: "in_review")
      open_review_of(task, holder)
    elsif operation_id == "report_cost" && %w[planner orchestrator].include?(holder.role)
      task = @scenario.task(state: "backlog")
      job = @scenario.job(kind: job_kind(holder), task: task, state: "claimed", seat: holder, seat_role: holder.role)
    else
      task = working_task(holder)
    end
    ids = { "id" => task.id }
    criterion = Criterion.where(task_id: task.id, kind: "build").order(:position).first
    case operation_id
    when "start_criterion", "pass_criterion" then ids["cid"] = criterion.id
    when "resolve_tag", "downgrade_tag" then ids["tid"] = @scenario.blocked_tag(task).id
    end
    body = case operation_id
    when "acknowledge_task_briefing" then { "briefing_hash" => Leverage::Briefing.hash_for(task, holder) }
    when "pass_criterion" then { "evidence" => { "kind" => "link", "value" => "https://example.test/made-up" } }
    when "resolve_tag" then { "revision" => 1, "evidence" => { "kind" => "note", "value" => "The example works." } }
    when "downgrade_tag" then { "revision" => 1, "reason" => "The example works." }
    when "submit_task" then { "handoff_note" => "Made-up note.", "work_reference" => "~/work/made-up" }
    when "release_task" then { "reason" => "unable_to_continue" }
    when "ask_question" then { "text" => "What should I use?", "assumption" => "Use the sample.", "blocking" => true }
    when "request_access" then { "description" => "Open the sample folder." }
    when "report_cost" then { "tokens" => 10, "spend" => 0 }.merge(job ? { "job_id" => job.id } : {})
    when "add_comment" then { "text" => "A made-up comment." }
    end
    Target.new(ids: ids, body: body)
  end

  def access_target(holder)
    task = working_task(holder)
    outcome = engine("request_access", holder, { "id" => task.id, "description" => "Open the sample folder." })
    Target.new(ids: { "id" => task.id, "rid" => outcome.result.fetch("access_request_id") })
  end

  def action_target(holder)
    task = @scenario.finishing_task(builder: holder, holder: true,
      actions: [ { kind: "publish", description: "Publish a sample.", state: "approved" } ])
    Target.new(ids: { "id" => task.id, "aid" => Action.find_by!(task_id: task.id).id })
  end

  def review_target(operation_id, holder)
    review = open_review_of(@scenario.task(state: "in_review"), holder)
    body = case operation_id
    when "acknowledge_review_briefing" then { "briefing_hash" => Leverage::Briefing.hash_for(review, holder) }
    when "give_verdict" then { "verdict" => "passed", "failed_criteria" => [], "notes" => "Made-up notes.", "tokens" => 0, "spend" => 0 }
    end
    Target.new(ids: { "id" => review.id }, body: body)
  end

  def job_target(holder)
    job = @scenario.job(kind: job_kind(holder), task: @scenario.task(state: "backlog"), state: "claimed", seat: holder,
      seat_role: (holder.role if %w[planner orchestrator].include?(holder.role)))
    Target.new(ids: { "id" => job.id },
      body: { "result" => { "result" => "passed", "reason" => "Made-up reason." }, "tokens" => 0, "spend" => 0 })
  end

  def any_target(operation_id)
    id = SecureRandom.uuid
    case operation_id
    when "get_command" then Target.new(ids: { "key" => "made-up-key" })
    when "create_task"
      Target.new(ids: {}, body: { "title" => "A made-up task", "details" => "Made-up goal.\n\nMade-up details.",
                                  "criteria" => [ { "text" => "Made-up criterion.", "kind" => "build" } ] })
    when "report_model" then Target.new(ids: {}, body: { "model" => "made-up-model", "effort" => "high" })
    when "declare_capabilities" then Target.new(ids: {}, body: { "capabilities" => [ "mention" ] })
    when "start_mention", "get_mention" then Target.new(ids: { "id" => id }, query: (operation_id == "get_mention" ? { "attempt" => SecureRandom.uuid } : nil))
    when "reply_to_mention" then Target.new(ids: { "id" => id }, body: { "attempt_id" => SecureRandom.uuid, "text" => "A made-up reply." })
    when "report_mention_cost" then Target.new(ids: { "id" => id }, body: { "attempt_id" => SecureRandom.uuid, "tokens" => 0, "spend" => 0 })
    else Target.new(ids: {})
    end
  end

  # A rule check waiting in the queue (as roles_test.rb does).
  def waiting_job
    @scenario.rule(hook: "task.before_ready", route: "owner")
    task = @scenario.task(state: "backlog")
    params = { "id" => task.id, "title" => task.title, "details" => "Made-up goal.\n\nMade-up details.",
               "criteria" => [ { "text" => "Made-up criterion.", "kind" => "build" },
                               { "text" => "An independent reviewer agrees.", "kind" => "review" } ],
               "actions" => [], "minimum_strength_rank" => nil, "budget_cap" => nil, "work_reference" => "~/work/made-up" }
    outcome = T.apply(T::Request.new(command: "complete_contract", workspace_id: @scenario.workspace_id, caller_kind: "owner",
      caller_id: @scenario.owner.id, key: new_key("setup"), request_hash: SecureRandom.hex(32), params: params))
    assert_equal :pending, outcome.outcome
    Job.find_by!(workspace_id: @scenario.workspace_id, target_kind: "rule_check", state: "queued")
  end

  def working_task(seat)
    task = @scenario.task(state: "working", builder: seat)
    engine("acknowledge_briefing", seat, { "id" => task.id, "briefing_hash" => Leverage::Briefing.hash_for(task, seat) },
      strict: false)
    task
  end

  def open_review_of(task, seat)
    review = @scenario.review(task, reviewer: seat)
    engine("acknowledge_review_briefing", seat,
      { "id" => review.id, "briefing_hash" => Leverage::Briefing.hash_for(review, seat) }, strict: false)
    review
  end

  def send_call(operation_id, seat, target)
    call(operation_id, token: token(seat), key: new_key, ids: target.ids, body: target.body, query: target.query,
      check_request: false)
  end

  # A command's refusal sits under "refusal"; a read's is the body itself.
  def refusal_code = response.parsed_body.dig("refusal", "code") || response.parsed_body["code"]

  # The role lists the operation: its seat, holding the work, is not refused
  # for the role's reason.
  def assert_not_refused_for_role(role, operation_id)
    seat = seat_of(role, prompt: FAMILY.fetch(operation_id) == :any)
    target = target(operation_id, seat)
    send_call(operation_id, seat, target)
    label = "#{operation_id} by a #{role} seat: #{response.status} #{response.body}"
    assert_not_equal 401, response.status, label
    assert_operator response.status, :<, 500, label
    assert_not_includes ROLE_REASONS, refusal_code, label
    assert_not_equal 403, response.status, label
  end

  # The role does not list the operation: its seat is refused, on another
  # seat's work and on work it holds itself, and nothing is written.
  def assert_refused_outside_role(role, operation_id)
    family = FAMILY.fetch(operation_id)
    seat = seat_of(role)
    holder = holder_for(operation_id)
    target = target(operation_id, holder)
    before = counts
    events = Event.count
    send_call(operation_id, seat, target)
    label = "#{operation_id} by a #{role} seat: #{response.status} #{response.body}"
    case family
    when :claim
      assert_equal 409, response.status, label
      assert_equal "not_eligible", refusal_code, label
    when :briefing
      assert_equal 404, response.status, label
    else
      assert_equal 409, response.status, label
      assert_includes HOLDER_CAUSES, refusal_code, label
    end
    assert_response_matches_contract
    assert_equal events, Event.count, "#{label}: a refusal wrote an event"
    assert_equal before, counts, label

    return unless HELD_FORBIDDEN.include?(family)

    held = target(operation_id, seat)
    before = counts
    send_call(operation_id, seat, held)
    label = "#{operation_id} by a #{role} seat on work it holds: #{response.status} #{response.body}"
    assert_equal 409, response.status, label
    assert_equal "forbidden", refusal_code, label
    assert_equal before, counts, label
  end

  # A seat of a role that lists the operation, to hold the work the call names.
  def holder_for(operation_id)
    role = if FAMILY.fetch(operation_id) == :job || operation_id == "claim_next_job"
      "orchestrator"
    else
      ROLES.keys.find { |name| ROLES.fetch(name).include?(operation_id) && name != "general" } || "general"
    end
    @holders ||= {}
    @holders[role] ||= seat_of(role)
  end
end
