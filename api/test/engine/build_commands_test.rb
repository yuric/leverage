require "test_helper"
require_relative "entries/jobs_support"

class BuildCommandsTest < ActiveSupport::TestCase
  include JobsSupport

  SWITCH = "LEVERAGE_BUILD_COMMANDS_ENABLED".freeze

  setup do
    @saved = ENV[SWITCH]
    ENV[SWITCH] = nil
    use_scenario
    @project = scenario.project
    @commands = [ "swift test", "npm run lint" ]
  end

  teardown { ENV[SWITCH] = @saved }

  test "only a literal true offers build commands, and switching off hides but keeps them" do
    builder = scenario.seat(role: "builder")
    task = scenario.task(project: @project)
    off = Leverage::Briefing.for(task, builder)
    assert_equal false, off.fetch("build_commands_enabled")
    assert_empty off.fetch("build_commands")
    refute offered.key?(:build_commands)
    assert_refused("invalid_state", set(@commands))

    ENV[SWITCH] = "true"
    assert_empty offered.fetch(:build_commands)
    empty = Leverage::Briefing.hash_for(task, builder)
    refute_equal off.fetch("hash"), empty
    assert_refused("forbidden", seat_command(builder, "set_project_build_commands",
      { "id" => @project.id, "build_commands" => @commands }))
    events = events_written { assert_completed(set(@commands)) }
    assert_equal [ "project.build_commands_changed", @project.id, "owner", {} ],
      events.sole.values_at(:type, :project_id, :actor_kind, :payload)
    assert_equal @commands, offered.fetch(:build_commands)
    on = Leverage::Briefing.for(task, builder)
    assert_equal true, on.fetch("build_commands_enabled")
    assert_equal @commands, on.fetch("build_commands")
    refute_equal empty, on.fetch("hash")
    assert_equal on.fetch("hash"), Leverage::Briefing.hash_for(task, builder)
    assert_empty Leverage::Briefing.for(scenario.task, builder).fetch("build_commands")
    assert_completed(set(@commands.reverse))
    refute_equal on.fetch("hash"), Leverage::Briefing.hash_for(task, builder)

    ENV[SWITCH] = "1"
    assert_equal off, Leverage::Briefing.for(task, builder)
    refute offered.key?(:build_commands)
    assert_refused("invalid_state", set([]))
    ENV[SWITCH] = "true"
    assert_equal @commands.reverse, offered.fetch(:build_commands)
    assert_completed(set([]))
    assert_empty offered.fetch(:build_commands)
  end

  test "an invalid entry refuses the whole list, without changing the project or writing an event" do
    ENV[SWITCH] = "true"
    valid = [ "make test", "rspec ./spec", "pytest -q", "clang++ -DNAME=foo:bar", "x" * 200 ] * 4
    assert_completed(set(valid))
    bad = [ "", ".", "..", "git", "GIT push", "./git", "/bin/sh", "a=b git", "-x", "swift", "swift -e",
      "npm", "npm exec", "bundle", "bundle exec rspec", "uv run", "pnpm dlx", "yarn", "xcrun", "python3.12",
      "ruby3.3", "env git", "find . -exec", "sh -c", "a  b", " a", "a ", "a\n", "a\tb", "a\0", "é", "x" * 201 ]
    bad.concat(%q{"'(),*\$;&|<>`}.chars.map { |char| "make test#{char}" })
    events = events_written do
      bad.each { |entry| assert_refused("invalid_build_commands", set([ "make", entry ])) }
      assert_refused("invalid_build_commands", set(valid + [ "make" ]))
    end
    assert_empty events
    assert_equal valid, @project.reload.build_commands
  end

  test "export keeps the saved commands and deleting project content erases them even while off" do
    ENV[SWITCH] = "true"
    assert_completed(set(@commands))
    ENV[SWITCH] = nil
    export = Leverage::Reads::WorkspaceExport.call(scenario.workspace_id)
    assert_equal @commands, export.fetch(:projects).find { |row| row[:id] == @project.id }.fetch(:build_commands)
    assert_completed(owner_command("delete_content", { "project_id" => @project.id }))
    assert_empty @project.reload.build_commands
    ENV[SWITCH] = "true"
    assert_refused("invalid_state", set(@commands))
    refute offered.key?(:build_commands)
  end

  private

  def set(entries)
    owner_command("set_project_build_commands", { "id" => @project.id, "build_commands" => entries })
  end

  def offered
    Leverage::Reads::Projects.call(scenario.workspace_id).fetch(:projects).find { |row| row[:id] == @project.id }
  end
end
