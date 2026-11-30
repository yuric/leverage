require "test_helper"
require_relative "entries/rule_support"

# bin/rails leverage:install_shipped_rules (PRD L434 with Q-12; milestone 4
# plan RD-2, S-1): before the server starts, bin/docker-entrypoint runs it,
# and it applies install_shipped_rules through Timers.apply_workspace, the
# path the sweep uses for a workspace timer, to each workspace. It adds
# missing sets and replaces superseded defaults a workspace still uses.
class InstallShippedRulesTaskTest < ActiveSupport::TestCase
  include RuleSupport

  ENTRYPOINT = Rails.root.join("bin/docker-entrypoint")

  setup { Rails.application.load_tasks unless Rake::Task.task_defined?("leverage:install_shipped_rules") }

  def install
    task = Rake::Task["leverage:install_shipped_rules"]
    task.reenable
    out = nil
    calls = recording({ Leverage::Timers => :apply_workspace }) { out, = capture_io { task.invoke } }
    [ out, calls.fetch("Timers.apply_workspace") ]
  end

  def rule_events(scenario) = Event.where(workspace_id: scenario.workspace_id, type: "rule.created").order(:seq).to_a

  test "both empty and partially installed workspaces get missing shipped rules as the app through apply_workspace" do
    bare = Scenario.new
    bare.owner
    bare.task(state: "backlog")
    ruled = Scenario.new
    ruled.owner
    ruled.rule
    before = rule_events(ruled).size

    out, calls = install

    events = rule_events(bare)
    assert_equal 11, events.size
    assert_equal Leverage::Rules::Shipped.all.map(&:key),
      events.map { |event| Rule.find(event.subject_id).key }
    assert_equal [ [ "app", nil, nil ] ], events.map { |event| [ event.actor_kind, event.actor_id, event.command_id ] }.uniq
    added = rule_events(ruled).drop(before)
    assert_equal Leverage::Rules::Shipped.all.map(&:key), added.map { |event| Rule.find(event.subject_id).key }
    assert_equal [ [ "app", nil, nil ] ], added.map { |event| [ event.actor_kind, event.actor_id, event.command_id ] }.uniq
    installed = calls.map { |call| call.arguments.first.then { |workspace| workspace.respond_to?(:id) ? workspace.id : workspace } }
    assert_includes installed, bare.workspace_id
    assert_includes installed, ruled.workspace_id
    assert(calls.all? { |call| call.arguments[1].to_s == "install_shipped_rules" && call.keywords.key?(:at) })
    assert_match(/install_shipped_rules: workspace #{bare.workspace_id}: wrote shipped defaults/, out)
    assert_match(/install_shipped_rules: workspace #{ruled.workspace_id}: wrote shipped defaults/, out)
  end

  test "a second run writes nothing" do
    bare = Scenario.new
    bare.owner
    install
    counts = [ Rule.count, RuleVersion.count, Event.count ]

    out, calls = install

    assert_equal counts, [ Rule.count, RuleVersion.count, Event.count ]
    assert_includes calls.map { |call| call.arguments.first }, bare.workspace_id
    refute_match(/#{bare.workspace_id}/, out)
  end

  test "startup updates a workspace already on a superseded shipped default" do
    workspace = Scenario.new
    shipped = Leverage::Contract.shipped_rules.fetch("rules").find { |row| row.fetch("key") == "specific_details" }
    rule = workspace.rule(key: "specific_details", origin: "shipped", enabled: false,
      instruction: shipped.fetch("superseded_instructions").first)
    before = workspace.workspace.reload.last_seq

    install

    version = workspace.current_version(rule)
    assert_equal [ 2, false, shipped.fetch("instruction") ], [ version.version, rule.enabled, version.instruction ]
    events = Event.where(workspace_id: workspace.workspace_id).where("seq > ?", before).order(:seq)
    assert_equal [ *Array.new(10, "rule.created"), "rule.reverted" ], events.pluck(:type)
    assert_equal rule.id, events.last.subject_id
  end

  test "bin/docker-entrypoint runs it after db:prepare and before the server starts, as the owner role (RD-2)" do
    text = File.read(ENTRYPOINT)
    server = text[/^if \$server; then\n(.*?)^fi$/m, 1]

    refute_nil server, "the entrypoint has its server branch"
    prepare = server.index("db:prepare")
    install = server.index("leverage:install_shipped_rules")
    refute_nil prepare
    refute_nil install, "the server branch installs the shipped rules"
    assert_operator prepare, :<, install, "after db:prepare, which runs db:grants"
    assert_operator text.index("leverage:install_shipped_rules"), :<, text.index('export DATABASE_URL="${API_DATABASE_URL}"'),
      "before the server switches to the login role"
    assert_equal 1, text.scan("leverage:install_shipped_rules").size, "only for the server"
  end
end
