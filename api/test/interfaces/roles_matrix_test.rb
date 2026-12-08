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
#   holds, with a request held to openapi.json. The answer is the call's
#   success (200 or 202) with a response held to openapi.json, or, for the
#   operations in STATE_REFUSED only, a refusal that the work's state earns
#   after authorization. Never 401, 404 or 422, which come before
#   authorization runs, and never forbidden or not_eligible;
# - an operation the role lists and that is scoped to work (a task, a review,
#   a job, a question, an access request, an action, a mention, a command's
#   key) is refused to a seat of that role when the work is another seat's:
#   a refusal ranking no lower than forbidden (404 for a briefing or a
#   command key), and nothing written. General is in this: it lists every
#   operation, so these cases are its only refusals.
#
# A new role is covered at once. A new agent operation fails the coverage
# tests below until a role lists it and this file says how to call it (FAMILY).
#
# What this does not show: an operation's own behavior (its tests hold that),
# and the state refusals of STATE_REFUSED beyond their being post-authorization.
class RolesMatrixTest < ActionDispatch::IntegrationTest
  include OpenapiAssertions
  include HttpCalls

  T = Leverage::Transitions

  ROLES = Leverage::Contract.load("roles.json").fetch("roles").to_h { |row| [ row.fetch("role"), row.fetch("operations") ] }.freeze
  REGISTRY = Leverage::Contract.registry
  AGENT_OPERATIONS = REGISTRY.fetch("operations").select { |op| op.fetch("tag") == "agent" }.map { |op| op.fetch("operation_id") }.freeze

  PRECEDENCE = REGISTRY.fetch("refusals").select { |refusal| refusal["precedence"] && !refusal["claims_only"] }
                       .to_h { |refusal| [ refusal.fetch("code"), refusal.fetch("precedence") ] }.freeze
  # Refusal codes ranking no lower than forbidden (PRD L548), and those that
  # rank after it, from the registry.
  HOLDER_CAUSES = PRECEDENCE.select { |_code, rank| rank <= PRECEDENCE.fetch("forbidden") }.keys.freeze
  STATE_CAUSES = (PRECEDENCE.keys - HOLDER_CAUSES).freeze

  # How each agent operation is called: the kind of work it names.
  FAMILY = {
    "claim_next_task" => :claim, "claim_next_review" => :claim, "claim_next_job" => :claim,
    "get_task_briefing" => :briefing, "get_review_briefing" => :briefing,
    "get_task_runs" => :briefing, "get_task_run_transcript" => :briefing, "record_transcript" => :task,
    "acknowledge_task_briefing" => :task, "heartbeat_task" => :task, "start_criterion" => :task, "pass_criterion" => :task,
    "ask_question" => :task, "request_access" => :task, "report_cost" => :task, "submit_task" => :task, "release_task" => :task,
    "add_comment" => :task, "resolve_tag" => :task, "downgrade_tag" => :task,
    "get_question" => :question, "get_access_response" => :access_response,
    "start_action" => :action, "report_action_done" => :action,
    "heartbeat_review" => :review, "release_review" => :review, "acknowledge_review_briefing" => :review, "give_verdict" => :review,
    "submit_job_result" => :job,
    "get_next" => :any, "get_join" => :any, "get_chat" => :any, "get_project_board" => :any, "create_task" => :any,
    "report_model" => :any, "declare_capabilities" => :any,
    "get_command" => :command,
    "start_mention" => :mention, "get_mention" => :mention, "reply_to_mention" => :mention, "report_mention_cost" => :mention,
    "fail_mention" => :mention,
    # A seat with Manage agents, on agents it added (FR-208, FR-209,
    # proposed), with the server switch on: any role may be given it.
    "connect_agent" => :agents, "list_agents" => :agents, "change_agent" => :agents, "pause_agent" => :agents,
    "resume_agent" => :agents, "remove_agent" => :agents, "issue_agent_landing_prompt" => :agents
  }.freeze
  # The families whose call, on work a seat holds, is refused forbidden
  # when the seat's role does not list it.
  HELD_FORBIDDEN = %i[task action review job].freeze
  # The families scoped to work that a seat holds or was given, and so
  # refused to any other seat.
  SCOPED = %i[briefing task question access_response action review job mention command].freeze
  # The families answered by a seat that connected on its own (no login).
  PROMPT = %i[any mention command].freeze
  # Not found, not a refusal, is how a briefing or a command key that is not
  # the caller's is answered.
  NOT_FOUND = %i[briefing command].freeze
  CLAIM_OF = { "claim_next_task" => :task, "claim_next_review" => :review, "claim_next_job" => :job }.freeze
  # The listed operations that the work made here ends in a refusal the
  # work's state earns, never in success, each with why. None: every listed
  # call succeeds (the criteria_incomplete answer of submit_task has a test
  # of its own below).
  STATE_REFUSED = {}.freeze
  # The listed operations a server setting keeps off, refused forbidden to
  # every seat while it is off, as it is here: the board read (FR-213,
  # proposed), whose answers ProjectBoardTest checks with the setting on.
  OFF_BY_SETTING = %w[get_project_board].freeze

  Target = Struct.new(:ids, :body, :query, keyword_init: true)

  teardown { ENV.delete(Leverage::AgentManagement::SWITCH) }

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
    assert_empty STATE_REFUSED.keys - AGENT_OPERATIONS
  end

  test "a seat of every role is refused another seat's work for each scoped operation it lists: General included" do
    assert_includes ROLES.fetch("general"), "get_task_briefing"
    scoped = ROLES.fetch("general").select { |operation_id| SCOPED.include?(FAMILY[operation_id]) }
    assert_operator scoped.size, :>=, 20
  end

  ROLES.each do |role, listed|
    if listed.include?("submit_task")
      test "#{role} submits a task whose build criterion is not passed: criteria_incomplete, nothing written" do
        seat = seat_of(role)
        task = task_target("submit_task", seat, pass_build: false)
        before = counts
        send_call("submit_task", seat, task)
        assert_equal 409, response.status, response.body
        assert_equal "criteria_incomplete", refusal_code
        assert_equal before, counts
      end
    end

    if listed.include?("create_task")
      test "#{role} lists create_task: another seat's active New task request is refused, unconsumed" do
        assert_refused_on_others_task_request(role)
      end
    end

    AGENT_OPERATIONS.each do |operation_id|
      next unless FAMILY.key?(operation_id)

      if listed.include?(operation_id)
        test "#{role} lists #{operation_id}: its seat acts on work it holds" do
          assert_acts_on_own_work(role, operation_id)
        end

        if SCOPED.include?(FAMILY.fetch(operation_id))
          test "#{role} lists #{operation_id}: another seat's work is refused to it" do
            assert_refused_on_others_work(role, operation_id)
          end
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
  # model, opens a mention or reads a command is one that connected on its
  # own (no credential): prompt: true.
  def seat_of(role, prompt: false)
    return @scenario.seat(role: role, provider: "claude", model: "") if prompt

    provider = { "builder" => "claude", "reviewer" => "codex" }.fetch(role, "claude")
    @scenario.seat(role: role, credential: @scenario.credential(provider: provider))
  end

  def prompt?(operation_id) = PROMPT.include?(FAMILY.fetch(operation_id))

  def scenario = (@scenario ||= Scenario.new)

  def token(seat) = scenario.token_for(seat)

  # Sets work up through the transition function. A seat of a role that
  # cannot do the setup step (an acknowledgement by a seat of the wrong
  # role) is let be: strict: false.
  def engine(command, seat, params, strict: true, key: nil)
    outcome = T.apply(T::Request.new(command: command, workspace_id: scenario.workspace_id, caller_kind: "seat",
      caller_id: seat.id, key: key || new_key("setup"), request_hash: SecureRandom.hex(32), params: params))
    assert outcome.completed?, "setup #{command}: #{outcome.refusal&.code}" if strict
    outcome
  end

  def owner_engine(command, params)
    outcome = T.apply(T::Request.new(command: command, workspace_id: scenario.workspace_id, caller_kind: "owner",
      caller_id: scenario.owner.id, key: new_key("setup"), request_hash: SecureRandom.hex(32), params: params))
    outcome
  end

  def counts = [ Event.count, Command.where.not(outcome: "refused").count, Task.pluck(:state, :holder_seat_id).sort_by(&:to_s) ]

  # The call for operation_id against work held by holder, the work made now.
  def target(operation_id, holder)
    case FAMILY.fetch(operation_id)
    when :claim then claim_work(operation_id, holder)
    when :briefing
      if %w[get_task_briefing get_task_runs].include?(operation_id)
        Target.new(ids: { "id" => working_task(holder).id })
      elsif operation_id == "get_task_run_transcript"
        task = working_task(holder)
        Target.new(ids: { "id" => task.id, "rid" => TaskRun.find_by!(task_id: task.id).id })
      else
        Target.new(ids: { "id" => open_review_of(scenario.task(state: "in_review"), holder).id })
      end
    when :task then task_target(operation_id, holder)
    when :question
      task = working_task(holder)
      Target.new(ids: { "id" => task.id, "qid" => scenario.question(task, outcome: "answered", blocking: false).id })
    when :access_response then access_target(holder)
    when :action then action_target(holder)
    when :review then review_target(operation_id, holder)
    when :job then job_target(holder)
    when :mention then mention_target(operation_id, holder)
    when :command then command_target(holder)
    when :agents then agents_target(operation_id, holder)
    else any_target(operation_id)
    end
  end

  # Work that waits to be claimed: for a job, one of the kind the seat's
  # role claims (an outside seat is offered the orchestrator's kind).
  def claim_work(operation_id, seat)
    case CLAIM_OF.fetch(operation_id)
    when :task then scenario.task(state: "ready")
    when :review then scenario.task(state: "in_review")
    else
      if job_kind(seat) == "rule_check"
        waiting_job
      else
        scenario.job(kind: "contract_draft", task: scenario.task(state: "backlog"))
      end
    end
    Target.new(ids: {})
  end

  # The job kind for a seat: the planner's contract draft, and for any other
  # seat the orchestrator's rule check (a General seat claims either).
  def job_kind(seat) = seat.role == "planner" ? "contract_draft" : "rule_check"

  def task_target(operation_id, holder, pass_build: true)
    job = nil
    acknowledge = operation_id != "acknowledge_task_briefing"
    if %w[report_cost add_comment].include?(operation_id) && holder.role == "reviewer"
      task = scenario.task(state: "in_review")
      open_review_of(task, holder)
    elsif operation_id == "report_cost" && %w[planner orchestrator].include?(holder.role)
      task = scenario.task(state: "backlog")
      job = scenario.job(kind: job_kind(holder), task: task, state: "claimed", seat: holder)
    else
      task = working_task(holder, acknowledge: acknowledge)
    end
    ids = { "id" => task.id }
    criterion = Criterion.where(task_id: task.id, kind: "build").order(:position).first
    case operation_id
    when "start_criterion", "pass_criterion" then ids["cid"] = criterion.id
    when "resolve_tag", "downgrade_tag" then ids["tid"] = scenario.blocked_tag(task).id
    end
    builds = Leverage::Roles.acts_as?(holder.role, "builder")
    engine("start_criterion", holder, ids, strict: builds) if operation_id == "pass_criterion"
    if operation_id == "submit_task" && pass_build
      cid = { "id" => task.id, "cid" => criterion.id }
      engine("start_criterion", holder, cid, strict: builds)
      engine("pass_criterion", holder, cid.merge("evidence" => { "kind" => "link", "value" => "https://example.test/made-up" }),
        strict: builds)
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
    when "record_transcript" then { "entries" => [] }
    end
    Target.new(ids: ids, body: body)
  end

  def access_target(holder)
    task = working_task(holder)
    outcome = engine("request_access", holder, { "id" => task.id, "description" => "Open the sample folder." })
    Target.new(ids: { "id" => task.id, "rid" => outcome.result.fetch("access_request_id") })
  end

  def action_target(holder)
    task = scenario.finishing_task(builder: holder, holder: true,
      actions: [ { kind: "publish", description: "Publish a sample.", state: "approved" } ])
    engine("acknowledge_briefing", holder, { "id" => task.id, "briefing_hash" => Leverage::Briefing.hash_for(task, holder) },
      strict: Leverage::Roles.acts_as?(holder.role, "builder"))
    Target.new(ids: { "id" => task.id, "aid" => Action.find_by!(task_id: task.id).id })
  end

  def review_target(operation_id, holder)
    review = open_review_of(scenario.task(state: "in_review"), holder, acknowledge: operation_id != "acknowledge_review_briefing")
    body = case operation_id
    when "acknowledge_review_briefing" then { "briefing_hash" => Leverage::Briefing.hash_for(review, holder) }
    when "give_verdict" then { "verdict" => "passed", "failed_criteria" => [], "notes" => "Made-up notes.", "tokens" => 0, "spend" => 0 }
    end
    Target.new(ids: { "id" => review.id }, body: body)
  end

  # A claimed job of the holder's kind, with the result that kind takes: a
  # planner's draft is a contract, any other job's is a verdict.
  def job_target(holder)
    kind = job_kind(holder)
    job = if kind == "rule_check" && Leverage::Roles.acts_as?(holder.role, "orchestrator")
      queued = waiting_job
      engine("claim_job", holder, {})
      queued.reload
    else
      scenario.job(kind: kind, task: scenario.task(state: "backlog"), state: "claimed", seat: holder)
    end
    result = if kind == "contract_draft"
      { "title" => "A made-up task", "details" => "Made-up goal.\n\nMade-up details.",
        "criteria" => [ { "text" => "Made-up criterion.", "kind" => "build" },
                        { "text" => "An independent reviewer agrees.", "kind" => "review" } ],
        "actions" => [], "minimum_strength_rank" => nil, "budget_cap" => nil, "work_reference" => nil }
    else
      { "result" => "passed", "reason" => "Made-up reason." }
    end
    Target.new(ids: { "id" => job.id }, body: { "result" => result, "tokens" => 0, "spend" => 0 })
  end

  # A mention the owner made of the holder, which has declared the capability.
  def mention_target(operation_id, holder)
    engine("declare_capabilities", holder, { "capabilities" => [ "mention" ] })
    posted = owner_engine("post_chat_message", { "text" => "A made-up request", "mentioned_seat_ids" => [ holder.id ] })
    assert posted.completed?, "setup post_chat_message: #{posted.refusal&.code}"
    mention = posted.result.fetch("mention_ids").sole
    return Target.new(ids: { "id" => mention }) if operation_id == "start_mention"

    attempt = engine("start_mention", holder, { "id" => mention }).result.fetch("attempt_id")
    case operation_id
    when "get_mention" then Target.new(ids: { "id" => mention }, query: { "attempt" => attempt })
    when "reply_to_mention"
      Target.new(ids: { "id" => mention }, body: { "attempt_id" => attempt, "text" => "A made-up reply." })
    when "fail_mention" then Target.new(ids: { "id" => mention }, body: { "attempt_id" => attempt })
    else Target.new(ids: { "id" => mention }, body: { "attempt_id" => attempt, "tokens" => 0, "spend" => 0 })
    end
  end

  # The holder given Manage agents while the switch is on, the plan count
  # sent, and, for a call on an agent, one it added (paused for Resume).
  def agents_target(operation_id, holder)
    ENV[Leverage::AgentManagement::SWITCH] = "true"
    scenario.workspace.update!(plan_agents_count: nil, plan_agents_count_sent_at: Time.current)
    holder.update!(manage_agents: { "roles" => [ "builder" ], "credential_ids" => [], "providers" => [ "codex" ],
                                    "most_at_once" => 10 })
    body = { "name" => "Made-up agent", "role" => "builder", "provider" => "codex" }
    return Target.new(ids: {}, body: body) if operation_id == "connect_agent"
    return Target.new(ids: {}) if operation_id == "list_agents"

    agent = engine("connect_seat", holder, body.merge("model" => nil, "effort" => nil, "strength_rank" => nil,
      "credential_id" => nil, "address" => "http://127.0.0.1:3000")).result.fetch("seat_id")
    engine("pause_seat", holder, { "id" => agent }) if operation_id == "resume_agent"
    body = case operation_id
    when "change_agent" then { "name" => "Renamed agent" }
    when "issue_agent_landing_prompt" then { "connection" => "http" }
    end
    Target.new(ids: { "id" => agent }, body: body)
  end

  # A command the holder made, read back by its key.
  def command_target(holder)
    key = new_key("command")
    engine("declare_capabilities", holder, { "capabilities" => [ "mention" ] }, key: key)
    Target.new(ids: { "key" => key })
  end

  def any_target(operation_id)
    case operation_id
    when "get_next" then Target.new(ids: {}, query: { "wait" => 0 })
    when "create_task"
      Target.new(ids: {}, body: { "title" => "A made-up task", "details" => "Made-up goal.\n\nMade-up details.",
                                  "criteria" => [ { "text" => "Made-up criterion.", "kind" => "build" },
                                                  { "text" => "An independent reviewer agrees.", "kind" => "review" } ] })
    when "report_model" then Target.new(ids: {}, body: { "model" => "claude-opus-5-5", "effort" => "high" })
    when "declare_capabilities" then Target.new(ids: {}, body: { "capabilities" => [ "mention" ] })
    else Target.new(ids: {})
    end
  end

  # A rule check waiting in the queue: a Complete contract under a blocking
  # model rule at "ready to start" waits for it.
  def waiting_job
    scenario.rule(hook: "task.before_ready", route: "owner")
    task = scenario.task(state: "backlog")
    params = { "id" => task.id, "title" => task.title, "details" => "Made-up goal.\n\nMade-up details.",
               "criteria" => [ { "text" => "Made-up criterion.", "kind" => "build" },
                               { "text" => "An independent reviewer agrees.", "kind" => "review" } ],
               "actions" => [], "minimum_strength_rank" => nil, "budget_cap" => nil, "work_reference" => "~/work/made-up" }
    outcome = owner_engine("complete_contract", params)
    assert_equal :pending, outcome.outcome
    Job.find_by!(workspace_id: scenario.workspace_id, target_kind: "rule_check", state: "queued")
  end

  def working_task(seat, acknowledge: true)
    task = scenario.task(state: "working", builder: seat)
    if acknowledge
      engine("acknowledge_briefing", seat, { "id" => task.id, "briefing_hash" => Leverage::Briefing.hash_for(task, seat) },
        strict: Leverage::Roles.acts_as?(seat.role, "builder"))
    end
    task
  end

  def open_review_of(task, seat, acknowledge: true)
    review = scenario.review(task, reviewer: seat)
    if acknowledge
      engine("acknowledge_review_briefing", seat,
        { "id" => review.id, "briefing_hash" => Leverage::Briefing.hash_for(review, seat) },
        strict: Leverage::Roles.acts_as?(seat.role, "reviewer"))
    end
    review
  end

  # The request is held to openapi.json: a body that does not match fails
  # here, so a 422 can never stand in for authorization.
  def send_call(operation_id, seat, target)
    call(operation_id, token: token(seat), key: new_key, ids: target.ids, body: target.body, query: target.query)
  end

  # A command's refusal sits under "refusal"; a read's is the body itself.
  def refusal_code = response.parsed_body.dig("refusal", "code") || response.parsed_body["code"]

  # The role lists the operation: its seat, holding the work, is answered by
  # the operation, never by a refusal of the role or a failure before
  # authorization.
  def assert_acts_on_own_work(role, operation_id)
    seat = seat_of(role, prompt: prompt?(operation_id))
    target = target(operation_id, seat)
    send_call(operation_id, seat, target)
    label = "#{operation_id} by a #{role} seat: #{response.status} #{response.body}"
    assert_response_matches_contract
    if STATE_REFUSED.key?(operation_id)
      assert_equal 409, response.status, label
      assert_includes STATE_CAUSES, refusal_code, label
    elsif OFF_BY_SETTING.include?(operation_id)
      assert_equal [ 409, "forbidden" ], [ response.status, refusal_code ], label
    else
      assert_includes [ 200, 202 ], response.status, label
    end
    assert_get_next_idle if operation_id == "get_next"
  end

  # An idle poll with wait=0, in a workspace with no work, answers at once
  # that there is none.
  def assert_get_next_idle
    assert_equal "none", response.parsed_body.fetch("kind"), response.body
  end

  # create_task with the mention_id of an active New task request that was
  # made of another seat: refused invalid_state, no task, the request still
  # open for the seat it was made of.
  def assert_refused_on_others_task_request(role)
    owner_of_request = seat_of("builder", prompt: true)
    engine("declare_capabilities", owner_of_request, { "capabilities" => [ "mention" ] })
    posted = owner_engine("post_chat_message", { "text" => "Please add the example task.",
      "mentioned_seat_ids" => [ owner_of_request.id ], "new_task_request" => { "project_id" => nil } })
    assert posted.completed?, posted.refusal&.code
    mention = posted.result.fetch("mention_ids").sole
    attempt = engine("start_mention", owner_of_request, { "id" => mention }).result.fetch("attempt_id")
    intruder = seat_of(role, prompt: true)
    body = any_target("create_task").body.merge("mention_id" => mention)
    before = counts
    assert_no_difference("Task.count") do
      call("create_task", token: token(intruder), key: new_key, body: body)
    end
    assert_equal 409, response.status, response.body
    assert_equal "invalid_state", refusal_code
    assert_equal before, counts
    call("get_mention", token: token(owner_of_request), ids: { "id" => mention }, query: { "attempt" => attempt })
    assert_response :ok
    assert_nil response.parsed_body.fetch("requested_task_id")
    assert response.parsed_body.fetch("task_request"), "the request was consumed: #{response.body}"
  end

  # The role lists a scoped operation, and the work is another seat's: the
  # call is refused as the registry ranks it, and nothing is written.
  def assert_refused_on_others_work(role, operation_id)
    family = FAMILY.fetch(operation_id)
    seat = seat_of(role, prompt: prompt?(operation_id))
    target = target(operation_id, holder_for(operation_id))
    assert_refused(role, operation_id, seat, target, family)
  end

  def assert_refused(role, operation_id, seat, target, family)
    before = counts
    events = Event.count
    send_call(operation_id, seat, target)
    label = "#{operation_id} by a #{role} seat: #{response.status} #{response.body}"
    case
    when family == :claim
      assert_equal 409, response.status, label
      assert_equal "not_eligible", refusal_code, label
    when NOT_FOUND.include?(family)
      assert_equal 404, response.status, label
    else
      assert_equal 409, response.status, label
      assert_includes HOLDER_CAUSES, refusal_code, label
    end
    assert_response_matches_contract
    assert_equal events, Event.count, "#{label}: a refusal wrote an event"
    assert_equal before, counts, label
  end

  # The role does not list the operation: its seat is refused, on another
  # seat's work and on work it holds itself, and nothing is written.
  def assert_refused_outside_role(role, operation_id)
    family = FAMILY.fetch(operation_id)
    seat = seat_of(role, prompt: prompt?(operation_id))
    assert_refused(role, operation_id, seat, target(operation_id, holder_for(operation_id)), family)
    return unless HELD_FORBIDDEN.include?(family)

    held = target(operation_id, seat)
    before = counts
    send_call(operation_id, seat, held)
    label = "#{operation_id} by a #{role} seat on work it holds: #{response.status} #{response.body}"
    assert_equal 409, response.status, label
    assert_equal "forbidden", refusal_code, label
    assert_equal before, counts, label
  end

  # A seat of a role that lists the operation, to hold the work the call
  # names: the orchestrator for jobs, else the first role that lists it,
  # General only when no other does.
  def holder_for(operation_id)
    role = if FAMILY.fetch(operation_id) == :job || operation_id == "claim_next_job"
      "orchestrator"
    else
      ROLES.keys.find { |name| ROLES.fetch(name).include?(operation_id) && name != "general" } || "general"
    end
    @holders ||= {}
    @holders[[ role, prompt?(operation_id) ]] ||= seat_of(role, prompt: prompt?(operation_id))
  end

  setup { @scenario = Scenario.new }
end
