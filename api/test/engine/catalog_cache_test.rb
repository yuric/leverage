require "test_helper"

# Catalog.enabled is read for one command once, under the workspace lock
# (issue #369): Catalog.caching holds its answer for the life of one
# Transitions.apply, per workspace. Any write to rules or rule_versions,
# and any rollback, in that time drops it, so the next read sees the
# transaction as it is. Nothing is kept outside the block, in another
# thread, or for another workspace.
class CatalogCacheTest < ActiveSupport::TestCase
  Catalog = Leverage::Rules::Catalog
  T = Leverage::Transitions

  def statements
    seen = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
      seen << payload[:sql] unless %w[SCHEMA TRANSACTION].include?(payload[:name])
    end
    yield
    seen
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber)
  end

  def keys(workspace_id) = Catalog.enabled(workspace_id).map { |entry| entry.rule.key }

  setup do
    @scenario = Scenario.new
    @scenario.with_shipped_rules
    @rule = Rule.find_by!(workspace_id: @scenario.workspace_id, key: "different_provider_review")
  end

  test "a second read in the block asks the database nothing" do
    Catalog.caching do
      first = keys(@scenario.workspace_id)

      assert_empty statements { assert_equal first, keys(@scenario.workspace_id) }
    end
  end

  test "a rule switched off or on in the block is seen by the next read" do
    Catalog.caching do
      assert_includes keys(@scenario.workspace_id), "different_provider_review"
      @rule.update!(enabled: false)

      refute_includes keys(@scenario.workspace_id), "different_provider_review"
      @rule.update!(enabled: true)

      assert_includes keys(@scenario.workspace_id), "different_provider_review"
    end
  end

  test "a write that skips the model, and a removal, are seen by the next read" do
    Catalog.caching do
      assert_includes keys(@scenario.workspace_id), "different_provider_review"
      Rule.where(id: @rule.id).update_all(enabled: false)

      refute_includes keys(@scenario.workspace_id), "different_provider_review"
      Rule.where(id: @rule.id).update_all(enabled: true, removed_at: Time.current)

      refute_includes keys(@scenario.workspace_id), "different_provider_review"
    end
  end

  test "a rule added and a version saved in the block are seen by the next read, in the fixed order" do
    Catalog.caching do
      before = keys(@scenario.workspace_id)
      custom = @scenario.rule(name: "A custom rule")

      assert_equal before + [ custom.key ], keys(@scenario.workspace_id)

      RuleVersion.create!(RuleVersion.find_by!(rule_id: @rule.id, version: @rule.current_version).attributes
        .except("id", "created_at").merge("version" => @rule.current_version + 1, "name" => "Saved again"))
      @rule.update!(current_version: @rule.current_version + 1)

      entry = Catalog.enabled(@scenario.workspace_id).find { |each| each.rule.key == "different_provider_review" }
      assert_equal "Saved again", entry.version.name
    end
  end

  # Two custom rules with the same created_at and ids in the opposite
  # order: only their rule.created events put the first added first.
  test "two custom rules added in the block are read in the order they were added" do
    Catalog.caching do
      before = keys(@scenario.workspace_id)
      first = @scenario.rule(id: "ffffffff-ffff-4fff-bfff-ffffffffffff", name: "Added first")
      second = @scenario.rule(id: "00000000-0000-4000-8000-000000000000", name: "Added second")
      Rule.where(id: [ first.id, second.id ]).update_all(created_at: Time.current)

      assert_equal before + [ first.key, second.key ], keys(@scenario.workspace_id)
    end
  end

  test "a kept rule or version cannot be changed, saved or not" do
    Catalog.caching do
      entry = Catalog.enabled(@scenario.workspace_id).find { |each| each.rule.key == "different_provider_review" }

      assert_raises(FrozenError) { entry.rule.enabled = false }
      assert_raises(FrozenError) { entry.version.name = "Changed" }
      assert_raises(FrozenError, ActiveRecord::ReadOnlyRecord) { entry.rule.update!(enabled: false) }
      assert_raises(FrozenError) { Catalog.enabled(@scenario.workspace_id) << entry }

      kept = Catalog.enabled(@scenario.workspace_id).find { |each| each.rule.key == "different_provider_review" }
      assert kept.rule.enabled
      assert_equal entry.version.name, kept.version.name
      assert_equal Rule.find(kept.rule.id).attributes, kept.rule.attributes
    end
  end

  test "a write rolled back to its savepoint leaves the next read as before it" do
    Catalog.caching do
      assert_includes keys(@scenario.workspace_id), "different_provider_review"
      ActiveRecord::Base.transaction(requires_new: true) do
        @rule.update!(enabled: false)
        refute_includes keys(@scenario.workspace_id), "different_provider_review"
        raise ActiveRecord::Rollback
      end

      assert_includes keys(@scenario.workspace_id), "different_provider_review"
    end
  end

  test "each workspace reads its own rules in one block" do
    other = Scenario.new
    other.with_shipped_rules(off: [ "different_provider_review" ])

    Catalog.caching do
      assert_includes keys(@scenario.workspace_id), "different_provider_review"
      refute_includes keys(other.workspace_id), "different_provider_review"
      assert_includes keys(@scenario.workspace_id), "different_provider_review"
    end
  end

  test "nothing is kept after the block, also when it raises" do
    Catalog.caching { keys(@scenario.workspace_id) }
    refute Catalog.caching?
    @rule.update!(enabled: false)

    refute_includes keys(@scenario.workspace_id), "different_provider_review"
    assert_raises(RuntimeError) do
      Catalog.caching do
        keys(@scenario.workspace_id)
        raise "stop"
      end
    end
    refute Catalog.caching?
    refute_empty statements { keys(@scenario.workspace_id) }
  end

  test "a block inside a block keeps the outer one's cache until the outer ends" do
    Catalog.caching do
      Catalog.caching { keys(@scenario.workspace_id) }

      assert Catalog.caching?
      assert_empty statements { keys(@scenario.workspace_id) }
    end
    refute Catalog.caching?
  end

  test "another thread does not share the block" do
    Catalog.caching do
      keys(@scenario.workspace_id)

      refute Thread.new { Catalog.caching? }.value
    end
  end

  test "a command reads the catalog in a block of its own that ends with it" do
    seat = @scenario.seat(role: "reviewer", provider: "codex")
    seen = []
    reading = Module.new do
      define_method(:enabled) do |workspace_id|
        seen << Catalog.caching?
        super(workspace_id)
      end
    end
    Catalog.singleton_class.prepend(reading)
    begin
      T.apply(T::Request.new(command: "claim_review", workspace_id: @scenario.workspace_id, caller_kind: "seat",
        caller_id: seat.id, key: SecureRandom.uuid, request_hash: SecureRandom.hex, params: {}))
    ensure
      reading.send(:remove_method, :enabled)
    end

    refute_empty seen
    assert seen.all?, "Catalog.enabled was read outside the command's block"
    refute Catalog.caching?
  end
end
