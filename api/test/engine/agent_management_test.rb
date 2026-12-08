require "test_helper"
require_relative "entries/jobs_support"

# Agents that manage agents (PRD FR-207 to FR-209; ADR 0042, amended by
# the owner on 2026-12-08: on by default), behind the kill switch
# LEVERAGE_AGENT_MANAGEMENT_ENABLED. A security boundary: every limit is
# tested, the default limits included, and that nothing changes while the
# switch is off. Every value is made up.
class AgentManagementTest < ActiveSupport::TestCase
  include JobsSupport

  AM = Leverage::AgentManagement
  ADDRESS = "http://127.0.0.1:3000".freeze

  setup do
    use_scenario
    @login = scenario.credential(provider: "claude")
    @grant = { "roles" => [ "builder" ], "credential_ids" => [ @login.id ], "providers" => [ "codex" ], "most_at_once" => 2 }
  end

  def with_switch(value = "true")
    saved = ENV.fetch(AM::SWITCH, nil)
    ENV[AM::SWITCH] = value
    yield
  ensure
    ENV[AM::SWITCH] = saved
  end

  def on(&block) = with_switch("true", &block)

  # A seat with Manage agents, and the plan count sent (unlimited).
  def manager(role: "general", strength_rank: 2, grant: @grant, **columns)
    scenario.workspace.update!(plan_agents_count: nil, plan_agents_count_sent_at: scenario.database_now)
    scenario.seat(role: role, strength_rank: strength_rank, manage_agents: grant, **columns)
  end

  # A seat with no Manage agents value of the owner's, as every seat
  # connected before it existed: it has the default limits.
  def default_manager(role: "general", strength_rank: 2, **columns)
    scenario.workspace.update!(plan_agents_count: nil, plan_agents_count_sent_at: scenario.database_now)
    scenario.seat(role: role, strength_rank: strength_rank, **columns)
  end

  def agent_body(**fields)
    { "name" => "Made-up agent #{SecureRandom.hex(2)}", "role" => "builder", "provider" => "codex", "model" => nil,
      "effort" => nil, "strength_rank" => nil, "credential_id" => nil, "address" => ADDRESS }
      .merge(fields.transform_keys(&:to_s))
  end

  def connect(seat, **fields) = seat_command(seat, "connect_seat", agent_body(**fields))

  def added(seat, **fields)
    outcome = assert_completed(connect(seat, **fields))
    Seat.find(outcome.result.fetch("seat_id"))
  end

  # --- the switch ----------------------------------------------------------------

  test "the kill switch is on when absent or true, and off only when it is exactly false" do
    [ nil, "", "true", "1", "FALSE", "no", "false " ].each do |value|
      with_switch(value) { assert AM.enabled?, value.inspect }
    end
    with_switch("false") { assert_not AM.enabled? }
  end

  test "while the switch is off the owner cannot give Manage agents, at Connect or at Change" do
    seat = scenario.seat(role: "builder")
    with_switch("false") do
      assert_raises(T::Invalid) do
        owner_command("connect_seat", { "name" => "Made-up", "role" => "builder", "provider" => "codex", "model" => nil,
          "effort" => nil, "strength_rank" => nil, "credential_id" => nil, "manage_agents" => @grant })
      end
      assert_raises(T::Invalid) { owner_command("change_seat", { "id" => seat.id, "manage_agents" => @grant }) }
      # Even null: before Manage agents the body's schema refused the field.
      assert_raises(T::Invalid) { owner_command("change_seat", { "id" => seat.id, "manage_agents" => nil }) }
      assert_raises(T::Invalid) do
        owner_command("connect_seat", { "name" => "Made-up", "role" => "builder", "provider" => "codex", "model" => nil,
          "effort" => nil, "strength_rank" => nil, "credential_id" => nil, "manage_agents" => nil })
      end
      assert_completed(owner_command("change_seat", { "id" => seat.id, "name" => "Made-up renamed" }))
    end
    assert_nil seat.reload.manage_agents
  end

  test "while the switch is off a seat with stored limits is offered no agent call and no Agents you may add" do
    seat = manager
    %w[http mcp].each do |connection|
      with_switch("false") do
        join = Leverage::Reads::JoinInstructions.call(seat: seat, address: ADDRESS, connection: connection)
        assert_not_includes join.fetch(:text), "Agents you may add", connection
        Leverage::Reads::JoinInstructions::MANAGE_OPERATIONS.each do |operation|
          assert_not_includes join.fetch(:text), operation, connection
        end
        assert_not join.key?(:manage_agents), connection
        assert_not join.key?(:added_by_seat_id), connection
      end
      on do
        join = Leverage::Reads::JoinInstructions.call(seat: seat, address: ADDRESS, connection: connection)
        assert_includes join.fetch(:text), "Agents you may add", connection
        assert_equal @grant, join.fetch(:manage_agents)
      end
    end
  end

  # --- on by default (owner, 2026-12-08) ---------------------------------------------

  test "a seat connected before Manage agents existed has it on with the default limits, and nothing is written" do
    seat = default_manager(credential: @login)
    later = scenario.credential(provider: "codex")
    events = Event.where(workspace_id: scenario.workspace_id).count
    replay = Leverage::Replay.diff(scenario.workspace_id)
    [ nil, "true" ].each do |value|
      with_switch(value) do
        expected = { "roles" => %w[builder general], "credential_ids" => [ @login.id, later.id ],
                     "providers" => %w[claude codex gemini grok], "most_at_once" => 3 }
        assert_equal expected, AM.limits(seat.reload)
        assert_equal expected, Leverage::Reads::Shapes.seat(seat, present: nil, restart_pending: nil).fetch(:manage_agents)
        join = Leverage::Reads::JoinInstructions.call(seat: seat, address: ADDRESS, connection: "http")
        assert_equal expected, join.fetch(:manage_agents)
        assert_includes join.fetch(:text), "Agents you may add"
        assert_nil AM.call_refusal(seat)
      end
    end
    assert_nil seat.reload.manage_agents
    assert_equal events, Event.where(workspace_id: scenario.workspace_id).count
    assert_equal replay, Leverage::Replay.diff(scenario.workspace_id)
  end

  test "a seat with the default limits connects a Builder or a General on its own credentials" do
    boss = default_manager(credential: @login)
    builder = added(boss, credential_id: @login.id, provider: nil)
    general = added(boss, role: "general", provider: "claude")
    assert_equal [ "builder", @login.id, boss.id ], [ builder.role, builder.credential_id, builder.added_by_seat_id ]
    assert_equal [ "general", nil, boss.id ], [ general.role, general.credential_id, general.added_by_seat_id ]
  end

  test "an Orchestrator with the default limits adds a Builder, and the Builder has no Manage agents" do
    boss = default_manager(role: "orchestrator", credential: @login)
    agent = added(boss, credential_id: @login.id, provider: nil)
    assert_equal [ "builder", boss.id ], [ agent.role, agent.added_by_seat_id ]
    assert_nil agent.reload.manage_agents
    assert_nil AM.limits(agent)
    assert_nil Leverage::Reads::Shapes.seat(agent, present: nil, restart_pending: nil).fetch(:manage_agents)
    assert_refused("forbidden", connect(agent, credential_id: @login.id, provider: nil))
  end

  test "an agent a seat added never gets Manage agents by default, so no chain of seats forms" do
    boss = default_manager(credential: @login)
    child = added(boss, role: "general", credential_id: @login.id, provider: nil)
    assert_nil child.reload.manage_agents
    assert_nil AM.limits(child)
    assert_equal "forbidden", AM.call_refusal(child)
    assert_refused("forbidden", connect(child, credential_id: @login.id, provider: nil))
    join = Leverage::Reads::JoinInstructions.call(seat: child, address: ADDRESS, connection: "mcp")
    assert_not join.key?(:manage_agents)
    assert_not_includes join.fetch(:text), "Agents you may add"
    Leverage::Reads::JoinInstructions::MANAGE_OPERATIONS.each { |operation| assert_not_includes join.fetch(:text), operation }
    assert_empty Seat.where(added_by_seat_id: child.id)
    # Only the owner gives it Manage agents.
    assert_completed(owner_command("change_seat", { "id" => child.id, "manage_agents" => @grant }))
    assert_equal @grant, AM.limits(child.reload)
  end

  test "the owner's off is stored, wins over the default and stays until the owner sets limits" do
    seat = default_manager(credential: @login)
    assert_completed(owner_command("change_seat", { "id" => seat.id, "manage_agents" => nil }))
    assert_equal false, seat.reload.manage_agents
    assert_nil AM.limits(seat)
    assert_refused("forbidden", connect(seat, credential_id: @login.id, provider: nil))
    assert_completed(owner_command("change_seat", { "id" => seat.id, "name" => "Made-up renamed" }))
    assert_equal false, seat.reload.manage_agents
    assert_nil Leverage::Reads::Shapes.seat(seat, present: nil, restart_pending: nil).fetch(:manage_agents)
    join = Leverage::Reads::JoinInstructions.call(seat: seat, address: ADDRESS, connection: "http")
    assert_not join.key?(:manage_agents)
    assert_not_includes join.fetch(:text), "Agents you may add"
    # Off at Connect too.
    off = Seat.find(assert_completed(owner_command("connect_seat", { "name" => "Made-up off", "role" => "general",
      "provider" => "codex", "model" => nil, "effort" => nil, "strength_rank" => nil, "credential_id" => nil,
      "manage_agents" => nil })).result.fetch("seat_id"))
    assert_equal false, off.manage_agents
    assert_nil AM.limits(off)
    assert_completed(owner_command("change_seat", { "id" => seat.id, "manage_agents" => @grant }))
    assert_equal @grant, AM.limits(seat.reload)
  end

  test "the default never exceeds the seat's own credentials, permissions or rank" do
    earlier = scenario.credential(provider: "codex")
    own = scenario.credential(provider: "claude")
    boss = default_manager(credential: own, strength_rank: 2, may_deliver: false)
    assert_equal [ own.id ], AM.limits(boss).fetch("credential_ids")
    assert_refused("forbidden", connect(boss, credential_id: earlier.id, provider: nil,
      permissions: { "work" => true, "deliver" => false, "create" => true }))
    assert_refused("forbidden", connect(boss, credential_id: own.id, provider: nil))
    assert_refused("forbidden", connect(boss, credential_id: own.id, provider: nil, strength_rank: 3,
      permissions: { "work" => true, "deliver" => false, "create" => true }))
    agent = added(boss, credential_id: own.id, provider: nil, strength_rank: 2,
      permissions: { "work" => true, "deliver" => false, "create" => true })
    assert_refused("forbidden", seat_command(boss, "change_seat", { "id" => agent.id,
      "permissions" => { "work" => true, "deliver" => true, "create" => true } }))
    assert_refused("forbidden", seat_command(boss, "change_seat", { "id" => agent.id, "credential_id" => earlier.id }))
    # A seat that connects on its own may run on no credential, so the
    # default gives it none, while allowing any provider for own-connecting
    # agents (even in an API-token-only or prompt-only workspace).
    prompt = default_manager(provider: "claude")
    assert_empty AM.limits(prompt).fetch("credential_ids")
    assert_equal %w[claude codex gemini grok], AM.limits(prompt).fetch("providers")
    assert_refused("forbidden", connect(prompt, credential_id: own.id, provider: nil))
  end

  test "an API-token-only workspace and a prompt-only workspace can add own-connecting agents on any provider under default limits" do
    # Prompt-only workspace (no credentials at all).
    Credential.where(workspace_id: scenario.workspace_id).delete_all
    boss = default_manager(provider: "claude")
    assert_equal %w[claude codex gemini grok], AM.limits(boss).fetch("providers")
    own_agent = added(boss, role: "builder", provider: "grok")
    assert_equal [ "grok", nil, boss.id ], [ own_agent.provider, own_agent.credential_id, own_agent.added_by_seat_id ]

    # API-token-only workspace (e.g. openrouter token, no login credentials).
    token = scenario.credential(kind: "api_token", provider: "openrouter", model: "openai/gpt-5", run_spend_ceiling: 10)
    token_boss = default_manager(credential: token)
    assert_equal %w[claude codex gemini grok], AM.limits(token_boss).fetch("providers")
    token_child = added(token_boss, role: "general", provider: "gemini")
    assert_equal [ "gemini", nil, token_boss.id ], [ token_child.provider, token_child.credential_id, token_child.added_by_seat_id ]
  end

  test "an added seat never starts on or hands off to a credential excluded from its adder's grant" do
    cred_1 = @login
    cred_2 = scenario.credential(provider: "codex")
    boss = manager(grant: @grant.merge("credential_ids" => [ cred_1.id ]))
    on do
      # Even if cred_1 is limited at Connect time, the added seat must not start on cred_2.
      scenario.limit_credential(cred_1, reset_at: scenario.database_now + 3600)
      agent = added(boss, credential_id: cred_1.id, provider: nil)
      assert_equal [ cred_1.id ], Leverage::Candidates.for(agent).map(&:id)
      start_request = HelperRequest.where(seat_id: agent.id, kind: "start_seat").order(:created_at).last
      assert_equal cred_1.id, start_request.credential_id

      # When cred_1 is active and hits a limit during work, handoff does NOT move to cred_2.
      cred_1.update!(limited_since: nil, limited_until: nil)
      task = scenario.task(state: "working", builder: agent)
      task.update!(credential_id: cred_1.id)
      scenario.limit_credential(cred_1, reset_at: scenario.database_now + 3600)
      assert_nil Leverage::Candidates.next_after(agent, task, cred_1, scenario.database_now)

      # Once the owner adds cred_2 to the manager's grant, handoff DOES allow cred_2.
      assert_completed(owner_command("change_seat", { "id" => boss.id,
        "manage_agents" => @grant.merge("credential_ids" => [ cred_1.id, cred_2.id ]) }))
      assert_equal [ cred_1.id, cred_2.id ], Leverage::Candidates.for(agent).map(&:id)
      assert_equal cred_2.id, Leverage::Candidates.next_after(agent, task, cred_1, scenario.database_now)&.id

      # Turning the manager's grant off or removing the manager restricts handoff to own credential only.
      assert_completed(owner_command("change_seat", { "id" => boss.id, "manage_agents" => nil }))
      assert_equal [ cred_1.id ], Leverage::Candidates.for(agent).map(&:id)
      assert_nil Leverage::Candidates.next_after(agent, task, cred_1, scenario.database_now)

      assert_completed(owner_command("change_seat", { "id" => boss.id,
        "manage_agents" => @grant.merge("credential_ids" => [ cred_1.id, cred_2.id ]) }))
      assert_equal [ cred_1.id, cred_2.id ], Leverage::Candidates.for(agent).map(&:id)
      assert_completed(owner_command("remove_seat", { "id" => boss.id }))
      assert_equal [ cred_1.id ], Leverage::Candidates.for(agent).map(&:id)
      assert_nil Leverage::Candidates.next_after(agent, task, cred_1, scenario.database_now)
    end
  end

  test "removing a credential scrubs it from custom manage_agents grants so editing settings succeeds" do
    cred_2 = scenario.credential(provider: "codex")
    boss = manager(grant: @grant.merge("credential_ids" => [ @login.id, cred_2.id ]))
    on do
      assert_completed(owner_command("remove_credential", { "id" => cred_2.id }))
      assert_equal [ @login.id ], boss.reload.manage_agents.fetch("credential_ids")
      assert_equal [ @login.id ], AM.limits(boss).fetch("credential_ids")

      updated = AM.limits(boss).merge("most_at_once" => 4)
      assert_completed(owner_command("change_seat", { "id" => boss.id, "manage_agents" => updated }))
      assert_equal 4, boss.reload.manage_agents.fetch("most_at_once")

      # Even if a stale credential ID existed in stored JSONB, AM.limits filters it out defensively.
      stale_id = SecureRandom.uuid
      boss.update_columns(manage_agents: boss.manage_agents.merge("credential_ids" => [ @login.id, stale_id ]))
      assert_equal [ @login.id ], AM.limits(boss.reload).fetch("credential_ids")
    end
  end

  test "the default allows 3 agents at once" do
    boss = default_manager(credential: @login)
    3.times { added(boss, credential_id: @login.id, provider: nil) }
    assert_refused("agent_limit", connect(boss, credential_id: @login.id, provider: nil))
  end

  test "under the default limits a seat acts only on its own agents: another seat's is not found" do
    boss = default_manager(credential: @login)
    rival = default_manager(credential: @login)
    theirs = added(rival, credential_id: @login.id, provider: nil)
    %w[pause_seat resume_seat remove_seat].each do |command|
      assert_raises(T::NotFound) { seat_command(boss, command, { "id" => theirs.id }) }
    end
    assert_raises(T::NotFound) { seat_command(boss, "change_seat", { "id" => theirs.id, "name" => "Renamed" }) }
    assert_raises(T::NotFound) { seat_command(boss, "issue_landing_prompt", { "id" => theirs.id, "address" => ADDRESS }) }
    assert_nil theirs.reload.removed_at
  end

  test "a seat never gives an agent Read the board" do
    boss = default_manager(credential: @login)
    agent = added(boss, credential_id: @login.id, provider: nil)
    saved = ENV.fetch("LEVERAGE_BOARD_READ_ENABLED", nil)
    ENV["LEVERAGE_BOARD_READ_ENABLED"] = "true"
    assert_refused("forbidden", seat_command(boss, "change_seat", { "id" => agent.id,
      "board_read" => { "on" => true, "project_ids" => [] } }))
    assert_not agent.reload.may_read_board
  ensure
    ENV["LEVERAGE_BOARD_READ_ENABLED"] = saved
  end

  test "the owner's grant is checked: known credentials, 1 to 10 at once, Builder or General only" do
    seat = scenario.seat(role: "general")
    on do
      [ @grant.merge("credential_ids" => [ SecureRandom.uuid ]), @grant.merge("most_at_once" => 0),
        @grant.merge("most_at_once" => 11), @grant.merge("roles" => [ "reviewer" ]),
        @grant.merge("roles" => %w[builder orchestrator]) ].each do |grant|
        assert_raises(T::Invalid) { owner_command("change_seat", { "id" => seat.id, "manage_agents" => grant }) }
      end
      assert_completed(owner_command("change_seat", { "id" => seat.id, "manage_agents" => @grant.merge("roles" => %w[builder general]) }))
    end
  end

  test "while the switch is off a seat that has Manage agents is refused every agent command" do
    boss = manager
    agent = on { added(boss) }
    with_switch("false") do
      assert_refused("forbidden", connect(boss))
      %w[pause_seat resume_seat remove_seat].each do |command|
        assert_refused("forbidden", seat_command(boss, command, { "id" => agent.id }))
      end
      assert_refused("forbidden", seat_command(boss, "change_seat", { "id" => agent.id, "name" => "Renamed" }))
      assert_refused("forbidden", seat_command(boss, "issue_landing_prompt", { "id" => agent.id, "address" => ADDRESS }))
    end
    assert_nil agent.reload.removed_at
  end

  test "a disabled, paused or removed seat with Manage agents is refused" do
    on do
      [ { enabled: false }, { paused: true } ].each do |columns|
        assert_refused("forbidden", connect(manager(**columns)))
      end
      gone = manager
      scenario.remove(gone)
      assert_refused("forbidden", connect(gone.reload))
    end
  end

  test "while the switch is off reads carry no new field" do
    seat = scenario.seat(role: "general")
    with_switch("false") do
      shaped = Leverage::Reads::Shapes.seat(seat, present: nil, restart_pending: nil)
      assert_not shaped.key?(:manage_agents)
      assert_not shaped.key?(:added_by_seat_id)
      assert_not shaped.key?(:added_by_name)
      settings = Leverage::Reads::WorkspaceSettings.call(scenario.workspace_id)
      assert_not settings.key?(:agent_management)
      assert_not settings.key?("agent_management")
    end
    on do
      settings = Leverage::Reads::WorkspaceSettings.call(scenario.workspace_id)
      assert settings.key?(:agent_management) || settings.key?("agent_management")
    end
  end

  test "while the switch is off the plan count cannot be sent" do
    with_switch("false") do
      assert_raises(T::Invalid) { owner_command("change_workspace_settings", { "plan_agents_count" => 3 }) }
    end
    on do
      assert_completed(owner_command("change_workspace_settings", { "plan_agents_count" => 3 }))
      assert_equal 3, scenario.workspace.reload.plan_agents_count
      assert scenario.workspace.plan_agents_count_sent_at
    end
  end

  # --- what an agent may be given ------------------------------------------------

  test "a seat connects an agent that connects on its own, recorded as added by it, with its token once" do
    boss = manager
    on do
      key = new_key
      body = agent_body
      outcome = assert_completed(seat_command(boss, "connect_seat", body, key: key))
      agent = Seat.find(outcome.result.fetch("seat_id"))
      assert_equal [ boss.id, nil, "builder" ], [ agent.added_by_seat_id, agent.manage_agents, agent.role ]
      token = outcome.once.fetch("seat_token")
      assert_match AM::TOKEN, token
      assert_includes outcome.once.fetch("text"), token
      assert_equal agent.id, Leverage::Tokens.find(token, kind: :seat).id
      assert_not_includes Command.find_by!(key: key).attributes.to_json, token
      assert_not_includes Event.where(workspace_id: scenario.workspace_id).to_a.to_json, token
      event = Event.find_by!(workspace_id: scenario.workspace_id, type: "seat.connected", subject_id: agent.id)
      assert_equal [ "seat", boss.id ], [ event.actor_kind, event.actor_id ]

      repeat = assert_completed(seat_command(boss, "connect_seat", body, key: key))
      assert_nil repeat.once
      assert_equal 1, Seat.where(added_by_seat_id: boss.id).count
    end
  end

  test "a seat connects an agent the app runs on a login its limits name" do
    boss = manager
    on do
      agent = added(boss, credential_id: @login.id, provider: nil)
      assert_equal [ @login.id, "claude", boss.id ], [ agent.credential_id, agent.provider, agent.added_by_seat_id ]
      other = scenario.credential(provider: "codex")
      assert_refused("forbidden", connect(boss, credential_id: other.id, provider: nil))
    end
  end

  test "an agent has a role its limits name, and never a judging role" do
    boss = manager
    on do
      %w[general reviewer planner orchestrator].each do |role|
        assert_refused("forbidden", connect(boss, role: role))
      end
      assert_equal 0, Seat.where(added_by_seat_id: boss.id).count
    end
  end

  test "an agent that connects on its own names only a provider the limits name" do
    boss = manager
    on { assert_refused("forbidden", connect(boss, provider: "gemini")) }
  end

  test "an agent never gets Manage agents" do
    boss = manager
    on do
      assert_refused("forbidden", connect(boss, manage_agents: @grant))
      agent = added(boss)
      assert_refused("forbidden", seat_command(boss, "change_seat", { "id" => agent.id, "manage_agents" => @grant }))
      assert_nil agent.reload.manage_agents
    end
  end

  test "an agent never gets a permission the seat lacks" do
    boss = manager(may_deliver: false)
    on do
      assert_refused("forbidden", connect(boss))
      assert_refused("forbidden", connect(boss, permissions: { "work" => true, "deliver" => true, "create" => true }))
      agent = added(boss, permissions: { "work" => true, "deliver" => false, "create" => true })
      assert_refused("forbidden", seat_command(boss, "change_seat", { "id" => agent.id,
        "permissions" => { "work" => true, "deliver" => true, "create" => true } }))
      assert_not agent.reload.may_deliver
    end
  end

  test "an agent never gets a higher strength rank than the seat" do
    boss = manager(strength_rank: 2)
    on do
      assert_refused("forbidden", connect(boss, strength_rank: 3))
      agent = added(boss, strength_rank: 2)
      assert_refused("forbidden", seat_command(boss, "change_seat", { "id" => agent.id, "strength_rank" => 3 }))
      assert_completed(seat_command(boss, "change_seat", { "id" => agent.id, "strength_rank" => 1 }))
      assert_equal 1, agent.reload.strength_rank
    end
  end

  test "a seat never gives its agent a judging role, even with a grant stored otherwise" do
    boss = manager(grant: @grant.merge("roles" => %w[builder general orchestrator reviewer planner]))
    on do
      agent = added(boss)
      %w[reviewer planner orchestrator].each do |role|
        assert_refused("forbidden", seat_command(boss, "change_seat", { "id" => agent.id, "role" => role }))
        assert_refused("forbidden", connect(boss, role: role))
      end
      assert_equal "builder", agent.reload.role
      assert_completed(seat_command(boss, "change_seat", { "id" => agent.id, "role" => "general" }))
      assert_equal "general", agent.reload.role
    end
  end

  # --- which agents a seat acts on ------------------------------------------------

  test "a seat acts only on agents it added: any other seat, itself included, is not found" do
    boss = manager
    rival = manager
    on do
      theirs = added(rival)
      owners = scenario.seat(role: "builder")
      [ theirs, owners, boss, rival ].each do |seat|
        %w[pause_seat resume_seat remove_seat].each do |command|
          assert_raises(T::NotFound) { seat_command(boss, command, { "id" => seat.id }) }
        end
        assert_raises(T::NotFound) { seat_command(boss, "change_seat", { "id" => seat.id, "name" => "Renamed" }) }
        assert_raises(T::NotFound) { seat_command(boss, "issue_landing_prompt", { "id" => seat.id, "address" => ADDRESS }) }
      end
      assert_nil theirs.reload.removed_at
    end
  end

  test "a seat pauses, resumes, changes, reissues the prompt of and removes its own agent" do
    boss = manager
    on do
      agent = added(boss)
      assert_completed(seat_command(boss, "pause_seat", { "id" => agent.id }))
      assert agent.reload.paused
      assert_completed(seat_command(boss, "resume_seat", { "id" => agent.id }))
      assert_not agent.reload.paused
      assert_completed(seat_command(boss, "change_seat", { "id" => agent.id, "name" => "Renamed agent" }))
      assert_equal "Renamed agent", agent.reload.name
      prompt = assert_completed(seat_command(boss, "issue_landing_prompt", { "id" => agent.id, "address" => ADDRESS }))
      assert_match AM::TOKEN, prompt.once.fetch("seat_token")
      assert_completed(seat_command(boss, "remove_seat", { "id" => agent.id }))
      assert agent.reload.removed_at
      assert_raises(T::NotFound) { seat_command(boss, "pause_seat", { "id" => agent.id }) }
    end
  end

  test "a seat never resumes or enables again an agent the owner paused or disabled" do
    boss = manager
    on do
      agent = added(boss)
      assert_completed(owner_command("pause_seat", { "id" => agent.id }))
      assert_refused("forbidden", seat_command(boss, "resume_seat", { "id" => agent.id }))
      assert agent.reload.paused
      assert_completed(owner_command("resume_seat", { "id" => agent.id }))
      assert_completed(seat_command(boss, "pause_seat", { "id" => agent.id }))
      assert_completed(seat_command(boss, "resume_seat", { "id" => agent.id }))
      assert_not agent.reload.paused

      assert_completed(owner_command("change_seat", { "id" => agent.id, "enabled" => false }))
      assert_refused("forbidden", seat_command(boss, "change_seat", { "id" => agent.id, "enabled" => true }))
      assert_not agent.reload.enabled
      assert_completed(owner_command("change_seat", { "id" => agent.id, "enabled" => true }))
      assert agent.reload.enabled
    end
  end

  test "a seat's own report of its model still runs change_seat as before" do
    seat = scenario.seat(role: "builder", provider: "codex", model: "", effort: "")
    on do
      outcome = seat_command(seat, "change_seat", { "model" => "gpt-6.2-astra", "effort" => nil })
      assert_not_equal "forbidden", outcome.refusal&.code
    end
  end

  # --- the counts ------------------------------------------------------------------

  test "agent_limit at the seat's most at once, agents not removed" do
    boss = manager
    on do
      first = added(boss)
      added(boss)
      assert_refused("agent_limit", connect(boss))
      assert_completed(seat_command(boss, "remove_seat", { "id" => first.id }))
      Seat.where(added_by_seat_id: boss.id).update_all(created_at: 2.hours.ago)
      added(boss)
      # Both agents not removed are out of the 60-minute window, so only the
      # most at once can refuse the next.
      Seat.where(added_by_seat_id: boss.id).update_all(created_at: 2.hours.ago)
      assert_equal 2, Seat.where(added_by_seat_id: boss.id, removed_at: nil).count
      assert_refused("agent_limit", connect(boss))
    end
  end

  test "agent_limit at the seat's most at once connected in the last 60 minutes, removed ones included" do
    boss = manager
    on do
      2.times { assert_completed(seat_command(boss, "remove_seat", { "id" => added(boss).id })) }
      assert_refused("agent_limit", connect(boss))
      Seat.where(added_by_seat_id: boss.id).update_all(created_at: 61.minutes.ago)
      added(boss)
    end
  end

  test "an agent's Connect is refused agent_limit until the app has sent the plan's agents count" do
    boss = manager
    scenario.workspace.update!(plan_agents_count: nil, plan_agents_count_sent_at: nil)
    on do
      assert_refused("agent_limit", connect(boss))
      assert_completed(owner_command("change_workspace_settings", { "plan_agents_count" => nil }))
      added(boss)
    end
  end

  test "agent_limit when the roster's seats not removed meet the plan's agents count" do
    boss = manager
    on do
      roster = Seat.where(workspace_id: scenario.workspace_id, removed_at: nil).count
      assert_completed(owner_command("change_workspace_settings", { "plan_agents_count" => roster }))
      assert_refused("agent_limit", connect(boss))
      assert_completed(owner_command("change_workspace_settings", { "plan_agents_count" => roster + 1 }))
      added(boss)
    end
  end

  test "a limit refusal comes before the count" do
    boss = manager
    scenario.workspace.update!(plan_agents_count_sent_at: nil)
    on { assert_refused("forbidden", connect(boss, role: "reviewer")) }
  end

  # --- added agents only build -------------------------------------------------------

  test "an added agent never reviews, even after the owner makes it General, and takes no job" do
    boss = manager
    on do
      agent = added(boss)
      agent.update!(role: "general")
      builder = scenario.seat(role: "builder")
      task = scenario.task(state: "in_review", builder: builder)
      review = Review.find_by!(task_id: task.id, verdict: nil)
      assert_not Leverage::Eligibility.may_claim?(agent, :review)
      assert_not Leverage::Eligibility.may_review?(agent, review)
      assert_not Leverage::Jobs.send(:active?, agent)
      AM::JUDGING_JOBS.each do |kind|
        assert_not AM.may_take_job?(agent, Job.new(kind: kind, task_id: task.id))
      end
      assert_not AM.may_take_job?(agent, Job.new(kind: "contract_draft", task_id: task.id))
    end
  end

  test "an added agent's verdict and job result are refused not_eligible" do
    boss = manager
    agent = on { added(boss) }
    agent.update!(role: "general")
    builder = scenario.seat(role: "builder")
    task = scenario.task(state: "in_review", builder: builder)
    review = scenario.review(task, reviewer: agent)
    seat_command(agent, "acknowledge_review_briefing", { "id" => review.id,
      "briefing_hash" => Leverage::Briefing.hash_for(task, seat: agent, review: review) })
    on do
      written = events_written do
        assert_refused("not_eligible", seat_command(agent, "pass_review", { "id" => review.id, "verdict" => "passed",
          "failed_criteria" => [], "notes" => "Holds.", "tokens" => 1, "spend" => 0 }))
      end
      assert_includes written.map(&:type), "review.released"
      assert_nil review.reload.reviewer_seat_id
      assert_nil review.verdict
      job = scenario.job(kind: "rule_check", task: task, state: "claimed", seat: agent)
      assert_refused("not_eligible", submit_result(agent, job, { "result" => "passed", "reason" => "Holds." }))
      assert_equal "claimed", job.reload.state
    end
  end

  test "can_name_seats? is false for an added agent, even after the owner makes it an orchestrator" do
    boss = manager
    agent = on { added(boss) }
    mention = Mention.new(routed_as_orchestrator: true)
    %w[general orchestrator].each do |role|
      agent.update!(role: role)
      [ "false", nil, "true" ].each { |value| with_switch(value) { assert_not Leverage::MentionTargets.can_name_seats?(agent, mention) } }
    end
    owners = scenario.seat(role: "orchestrator")
    assert Leverage::MentionTargets.can_name_seats?(owners, mention)
  end

  # --- the lineage rule ---------------------------------------------------------------

  test "the lineage is the whole tree under the topmost seat, removed seats included" do
    boss = manager(grant: @grant.merge("most_at_once" => 3))
    on do
      child = added(boss)
      sibling = added(boss)
      child.update!(manage_agents: @grant)
      grandchild = added(child)
      scenario.remove(sibling)
      stranger = scenario.seat(role: "builder")
      [ boss, child, sibling, grandchild ].each do |seat|
        assert_equal [ boss, child, sibling, grandchild ].map(&:id).sort, AM.lineage_ids(seat).sort
      end
      assert_equal [ stranger.id ], AM.lineage_ids(stranger)
    end
  end

  test "no seat reviews or runs judging jobs on work its lineage built or held" do
    boss = manager
    agent = on { added(boss) }
    reviewer_ok = scenario.seat(role: "reviewer")
    built = scenario.task(state: "in_review", builder: agent)
    on do
      assert_not Leverage::Eligibility.may_review?(boss, Review.find_by!(task_id: built.id, verdict: nil))
      assert_not_includes Leverage::Eligibility.send(:open_reviews, boss).map(&:task_id), built.id
      assert Leverage::Eligibility.may_review?(reviewer_ok, Review.find_by!(task_id: built.id, verdict: nil))
      AM::JUDGING_JOBS.each do |kind|
        assert_not AM.may_take_job?(boss, Job.new(workspace_id: scenario.workspace_id, kind: kind, task_id: built.id)), kind
        assert AM.may_take_job?(reviewer_ok, Job.new(workspace_id: scenario.workspace_id, kind: kind, task_id: built.id)), kind
      end
    end
    # The builder/holder lineage rule still holds while the switch is off, for seats linked then.
    with_switch("false") { assert_not AM.may_judge_task?(boss, built.id) }
  end

  test "creator and drafter lineage excludes task.before_ready checks (at claim and submit) without blocking review or other judging of independent builders" do
    orchestrator = scenario.seat(role: "orchestrator")
    reviewer = scenario.seat(role: "reviewer", provider: "codex")
    general = scenario.seat(role: "general", provider: "gemini")
    independent_builder = scenario.seat(role: "builder", provider: "claude")
    before_ready_rule = scenario.rule(hook: "task.before_ready")
    before_done_rule = scenario.rule(hook: "task.before_done")

    # Unlinked sole reviewer / orchestrator creates or drafts a task:
    # cannot claim or submit task.before_ready, CAN still review & judge when built by independent_builder.
    task = scenario.task(state: "in_review", builder: independent_builder)
    scenario.append("task.created", task: task, actor_kind: "seat", actor_id: reviewer.id,
      payload: { state: "backlog", added_action_ids: [], imaginarium_entry: nil, added_criterion_ids: [], mention_id: nil })
    scenario.job(kind: "contract_draft", task: task, state: "finished", seat: orchestrator)
    review = Review.find_by!(task_id: task.id, verdict: nil)
    ready_check = scenario.rule_check(task, rule: before_ready_rule)
    ready_job = Job.find_by!(target_id: ready_check.id, state: "queued")

    on do
      # Creator and drafter CANNOT claim or submit task.before_ready on that task,
      # while an unrelated seat CAN claim it.
      assert_not AM.may_take_job?(orchestrator, ready_job)
      assert_not AM.may_take_job?(reviewer, ready_job)
      assert_nil Leverage::Jobs.send(:claimable, orchestrator, scenario.database_now)
      assert_equal ready_job.id, Leverage::Jobs.send(:claimable, general, scenario.database_now)&.id

      # Creator and drafter CAN still judge the independent builder's work (review + non-before_ready jobs).
      done_check = scenario.rule_check(task, rule: before_done_rule)
      done_job = Job.find_by!(target_id: done_check.id, state: "queued")
      assert AM.may_judge_task?(reviewer, task.id)
      assert AM.may_judge_task?(orchestrator, task.id)
      assert Leverage::Eligibility.may_review?(reviewer, review)
      assert AM.may_take_job?(orchestrator, done_job)
      assert_equal done_job.id, Leverage::Jobs.send(:claimable, orchestrator, scenario.database_now)&.id
      assert AM.may_take_job?(orchestrator, Job.new(workspace_id: scenario.workspace_id, kind: "question", task_id: task.id))
      assert AM.may_take_job?(orchestrator, Job.new(workspace_id: scenario.workspace_id, kind: "approval", task_id: task.id))
      assert AM.may_take_job?(orchestrator, Job.new(workspace_id: scenario.workspace_id, kind: "propose_solutions", task_id: task.id))

      held_ready = scenario.job(kind: "rule_check", task: task, target: ready_check, state: "claimed", seat: orchestrator)
      assert_refused("not_eligible", submit_result(orchestrator, held_ready, { "result" => "passed", "reason" => "Holds." }))

      # Linked lineage: manager M spawns builder B; B creates task T2 -> M CANNOT claim or submit task.before_ready on T2,
      # AND M CAN still review T2 if an independent builder builds it.
      boss = manager(role: "general", provider: "codex")
      child = added(boss, provider: "codex")
      t2 = scenario.task(state: "in_review", builder: independent_builder)
      scenario.append("task.created", task: t2, actor_kind: "seat", actor_id: child.id,
        payload: { state: "backlog", added_action_ids: [], imaginarium_entry: nil, added_criterion_ids: [], mention_id: nil })
      t2_ready_check = scenario.rule_check(t2, rule: before_ready_rule)
      t2_ready_job = Job.find_by!(target_id: t2_ready_check.id, state: "queued")
      assert_not AM.may_take_job?(boss, t2_ready_job)
      assert_not_equal t2_ready_job.id, Leverage::Jobs.send(:claimable, boss, scenario.database_now)&.id
      held_t2_ready = scenario.job(kind: "rule_check", task: t2, target: t2_ready_check, state: "claimed", seat: boss)
      assert_refused("not_eligible", submit_result(boss, held_t2_ready, { "result" => "passed", "reason" => "Holds." }))
      assert Leverage::Eligibility.may_review?(boss, Review.find_by!(task_id: t2.id, verdict: nil))
    end
  end

  test "a lineage seat's verdict is refused not_eligible at the result, and the review goes back" do
    boss = manager
    agent = on { added(boss) }
    task = scenario.task(state: "in_review", builder: agent)
    review = scenario.review(task, reviewer: boss)
    seat_command(boss, "acknowledge_review_briefing", { "id" => review.id,
      "briefing_hash" => Leverage::Briefing.hash_for(task, seat: boss, review: review) })
    on do
      assert_refused("not_eligible", seat_command(boss, "fail_review", { "id" => review.id, "verdict" => "failed",
        "failed_criteria" => Criterion.where(task_id: task.id, kind: "build").pluck(:id).first(1), "notes" => "No.",
        "tokens" => 1, "spend" => 0 }))
      assert_nil review.reload.reviewer_seat_id
      assert_equal "in_review", task.reload.state
    end
  end

  test "no judging job about a lineage task is claimable, or accepted at the result" do
    boss = manager
    agent = on { added(boss) }
    task = scenario.task(state: "working", builder: agent)
    queued = scenario.job(kind: "rule_check", task: task)
    on do
      assert_not_equal queued.id, Leverage::Jobs.send(:claimable, boss, scenario.database_now)&.id
      assert_equal queued.id, Leverage::Jobs.send(:claimable, scenario.seat(role: "general"), scenario.database_now)&.id
      held = scenario.job(kind: "rule_check", task: task, state: "claimed", seat: boss)
      assert_refused("not_eligible", submit_result(boss, held, { "result" => "passed", "reason" => "Holds." }))
    end
  end

  # --- the token in text (FR-209) --------------------------------------------------------

  # --- an added agent is never counted as a judge (FR-208) -------------------------

  # Each read below leaves out a seat another seat added; with its "added
  # by" cleared, the same seat is counted, so the read is what excludes it.
  def counted_unless_added(agent)
    assert_not yield, "an added agent is counted"
    agent.update_columns(added_by_seat_id: nil)
    assert yield, "the same seat, not added, is not counted"
  end

  test "an added agent is no reviewer the review queue counts, even when the owner makes it one" do
    boss = manager
    agent = on { added(boss) }
    agent.update_columns(role: "reviewer")
    counted_unless_added(agent) { Leverage::ReviewerEligibility.send(:reviewers, scenario.workspace_id).include?(agent) }
  end

  test "an added agent is no online orchestrator, even when the owner makes it one" do
    boss = manager
    agent = on { added(boss) }
    agent.update_columns(role: "orchestrator")
    counted_unless_added(agent) do
      Leverage::RolePresence.send(:enabled_seats, scenario.workspace, "orchestrator").include?(agent)
    end
  end

  test "an @orchestrator mention is never routed to an added agent" do
    boss = manager
    agent = on { added(boss) }
    agent.update_columns(role: "orchestrator")
    SeatCapability.create!(workspace_id: scenario.workspace_id, seat_id: agent.id, capability: "mention")
    asker = scenario.seat(role: "builder")
    counted_unless_added(agent) do
      Leverage::MentionTargets.new(asker, nil, []).send(:orchestrator) == agent
    end
  end

  test "an added agent is not the board's reviewer of last resort" do
    boss = manager(role: "builder")
    agent = on { added(boss) }
    agent.update_columns(role: "reviewer")
    Seat.where(workspace_id: scenario.workspace_id).where.not(id: agent.id).update_all(removed_at: Time.current)
    counted_unless_added(agent) { Leverage::Reads::Board.send(:reviewer_seat?, scenario.workspace_id) }
  end

  test "the providers of every ancestor seat that added a past holder count as having built the task" do
    grandboss = manager(provider: "claude")
    boss = on { added(grandboss, provider: "codex") }
    boss.update!(provider: "gemini", manage_agents: @grant)
    agent = on { added(boss, provider: "codex") }
    assert_equal %w[claude gemini], AM.adder_providers([ agent.id ]).fetch(agent.id).sort
    assert_equal [ "claude" ], AM.adder_providers([ boss.id ]).fetch(boss.id)
    assert_empty AM.adder_providers([ grandboss.id ])
    built = scenario.task(state: "in_review", builder: agent)
    groups = Leverage::Rules::ProviderRecord.groups(built.id)
    assert_includes groups, Leverage::Providers.group("claude")
    assert_includes groups, Leverage::Providers.group("gemini")
    assert_includes groups, Leverage::Providers.group("codex")
  end

  test "replay rebuilds who added each seat from seat.connected's actor" do
    boss = manager
    rival = manager
    agent = on { added(boss) }
    before = Leverage::Replay.diff(scenario.workspace_id)
    assert_empty before.select { |line| line.to_s.include?("added_seats") }
    agent.update_columns(added_by_seat_id: rival.id)
    after = Leverage::Replay.diff(scenario.workspace_id)
    assert(after.any? { |line| line.to_s.include?("added_seats") }, after.inspect)
    agent.update_columns(added_by_seat_id: boss.id)
    rival.update_columns(added_by_seat_id: boss.id)
    after = Leverage::Replay.diff(scenario.workspace_id)
    assert(after.any? { |line| line.to_s.include?("added_seats") }, after.inspect)
  end

  test "every command the module names is a registry command" do
    commands = Leverage::Contract.registry.fetch("operations").flat_map { |operation| operation.fetch("commands") }
    assert_empty AM::TEXT_COMMANDS - commands
    assert_empty AM::COMMANDS - commands
  end

  test "while the switch is on, text that holds a token is refused invalid" do
    builder = scenario.seat(role: "builder")
    task = scenario.task(state: "working", builder: builder)
    token = "lvs_#{"a" * 43}"
    on do
      assert_raises(T::Invalid) { seat_command(builder, "add_comment", { "id" => task.id, "text" => "here: #{token}" }) }
    end
  end

  test "while the switch is off, text that holds a token is accepted as before" do
    builder = scenario.seat(role: "builder")
    task = scenario.task(state: "working", builder: builder)
    token = "lvs_#{"a" * 43}"
    with_switch("false") do
      assert_completed(seat_command(builder, "add_comment", { "id" => task.id, "text" => "here: #{token}" }))
      assert_completed(owner_command("change_seat", { "id" => builder.id, "name" => "Named #{token}" }))
    end
  end

  test "no seat stores a token in an agent's name, at Connect or at Change" do
    boss = manager
    on do
      first = added(boss)
      second = added(boss)
      token = assert_completed(seat_command(boss, "issue_landing_prompt", { "id" => second.id, "address" => ADDRESS }))
        .once.fetch("seat_token")
      assert_raises(T::Invalid) { seat_command(boss, "change_seat", { "id" => first.id, "name" => token }) }
      assert_raises(T::Invalid) { seat_command(boss, "change_seat", { "id" => first.id, "name" => "Agent #{token} two" }) }
      assert_raises(T::Invalid) { owner_command("change_seat", { "id" => first.id, "name" => token }) }
      assert_completed(seat_command(boss, "remove_seat", { "id" => second.id }))
      Seat.where(added_by_seat_id: boss.id).update_all(created_at: 2.hours.ago)
      assert_raises(T::Invalid) { connect(boss, name: "Agent #{token}") }
      assert_not_includes first.reload.name, token
    end
  end
end
