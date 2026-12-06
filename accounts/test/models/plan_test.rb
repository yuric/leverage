require "test_helper"
require Rails.root.join("db/migrate/20261202000003_create_plans")

class PlanTest < ActiveSupport::TestCase
  include StripeStub

  def plan(**attributes)
    Plan.new({ key: "team", name: "Team", amount_cents: 4900, currency: "usd", interval: "month",
      includes: ["Everything in Leverage"], support: "Email support", position: 4 }.merge(attributes))
  end

  test "a plan is valid with the contract's fields and refuses each out-of-range value" do
    assert plan.valid?
    {
      key: ["Team", "t", "1team", "team-plan", "a" * 32, nil], name: ["", "x" * 41], amount_cents: [0, -1, 1.5, nil],
      currency: ["US", "dollars", nil], interval: ["year", "week", nil], support: ["", "x" * 161], position: [nil, 1.5],
      includes: [["x" * 121], [""], Array.new(9, "line")]
    }.each do |field, values|
      values.each { |value| refute plan(field => value).valid?, "#{field} #{value.inspect} should be refused" }
    end
    assert plan(key: "a" * 31, name: "x" * 40, support: "x" * 160, includes: Array.new(8, "x" * 120), currency: "EUR").valid?
    assert_equal "eur", plan(currency: " EUR ").tap(&:validate).currency
    assert plan(key: "pro").invalid?, "a key belongs to one plan"
    assert plan(key: "none").invalid?, "none names No subscription in the plan features grid and its admin changes"
  end

  test "the key never changes after creation" do
    record = plan.tap(&:save!)
    assert_raises(ActiveRecord::ReadonlyAttributeError) { record.key = "crew" }
    assert_equal "team", record.reload.key
  end

  test "a new Price keeps the old one as former, and a Price belongs to only one plan" do
    pro = Plan.find_by!(key: "pro")
    pro.update!(stripe_price_id: "price_test_pro_2")
    pro.update!(stripe_price_id: "price_test_pro_3")
    assert_equal %w[price_test_pro price_test_pro_2], pro.reload.former_stripe_price_ids
    %w[price_test_pro price_test_pro_2 price_test_pro_3].each { |price| assert_equal "pro", Plan.key_for_price(price) }
    assert_nil Plan.key_for_price("price_other")
    assert_nil Plan.key_for_price(nil)

    plus = Plan.find_by!(key: "plus")
    %w[price_test_pro price_test_pro_3].each do |price|
      plus.stripe_price_id = price
      refute plus.valid?, "#{price} belongs to pro"
      assert_includes plus.errors[:stripe_price_id], "belongs to another plan"
    end
    refute plan(stripe_price_id: "price_test_plus").valid?

    # Moving back to a former Price makes it current again and keeps the other.
    pro.update!(stripe_price_id: "price_test_pro")
    assert_equal %w[price_test_pro_2 price_test_pro_3], pro.reload.former_stripe_price_ids
    assert_equal "pro", Plan.key_for_price("price_test_pro_3")
  end

  test "the last offered plan cannot be retired, and a retired plan stays listed" do
    Plan.where.not(key: "pro").update_all(offered: false)
    pro = Plan.find_by!(key: "pro")
    refute pro.update(offered: false)
    assert pro.errors[:offered].any?
    assert Plan.find_by!(key: "plus").update(offered: true)
    assert pro.update(offered: false)
    assert_equal %w[pro starter plus], Plan.ordered.pluck(:key)
    assert_equal %w[plus], Plan.offered.ordered.pluck(:key)
  end

  test "billing needs an offered plan and a Price on every offered plan" do
    assert Billing.configured?
    Plan.find_by!(key: "plus").update!(offered: false, stripe_price_id: nil)
    assert Billing.configured?, "a retired plan needs no Price"
    plan.save!
    refute Billing.configured?, "an offered plan without a Price turns billing off"
    assert Billing.keys_configured?
    assert_nil Billing.price_for("plus"), "a retired plan has no Price for new subscriptions"
    assert_nil Billing.price_for("enterprise")
    assert_equal "price_test_pro", Billing.price_for("pro")
  end

  test "amounts read as the Mac shows them" do
    assert_equal "$20", Plan.amount_text(2000, "usd")
    assert_equal "$7.50", Plan.amount_text(750, "usd")
    assert_equal "€9", Plan.amount_text(900, "eur")
    assert_equal "¥500", Plan.amount_text(500, "jpy")
    assert_equal "12.50 CHF", Plan.amount_text(1250, "chf")
    assert_equal "$100 a month", Plan.find_by!(key: "pro").price_text
  end

  test "the migration creates the three plans once, with the Prices of the environment" do
    PlanFeature.delete_all
    Plan.delete_all
    saved = %w[STRIPE_PRICE_STARTER STRIPE_PRICE_PLUS STRIPE_PRICE_PRO].index_with { |key| ENV[key] }
    ENV["STRIPE_PRICE_PRO"] = "price_seed_pro"
    ENV["STRIPE_PRICE_STARTER"] = "price_seed_starter"
    ENV.delete("STRIPE_PRICE_PLUS")
    migration = CreatePlans.new
    migration.verbose = false
    migration.seed_plans
    expected = [
      ["pro", "Pro", 10_000, 1, "Private email support, answered within one business day", "price_seed_pro"],
      ["starter", "Starter", 700, 2, "Community support through GitHub", "price_seed_starter"],
      ["plus", "Plus", 2000, 3, "Private email support, answered within three business days", nil]
    ]
    assert_equal expected, Plan.ordered.pluck(:key, :name, :amount_cents, :position, :support, :stripe_price_id)
    Plan.find_each do |record|
      assert_equal ["usd", "month", ["Everything in Leverage"], true, []],
        [record.currency, record.interval, record.includes, record.offered, record.former_stripe_price_ids]
    end

    Plan.find_by!(key: "pro").update!(name: "Professional")
    ENV["STRIPE_PRICE_PLUS"] = "price_seed_plus"
    migration.seed_plans
    assert_equal 3, Plan.count
    assert_equal "Professional", Plan.find_by!(key: "pro").name, "existing plans are left as they are"
    assert_nil Plan.find_by!(key: "plus").stripe_price_id
  ensure
    saved&.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  test "the seeds create the three plans on an empty database from the environment's Prices, once, and leave edited plans alone" do
    PlanFeature.delete_all
    Plan.delete_all
    saved = %w[STRIPE_PRICE_STARTER STRIPE_PRICE_PLUS STRIPE_PRICE_PRO].index_with { |key| ENV[key] }
    ENV["STRIPE_PRICE_PRO"] = "price_seed_pro"
    ENV["STRIPE_PRICE_STARTER"] = "price_seed_starter"
    ENV["STRIPE_PRICE_PLUS"] = "price_seed_plus"
    load Rails.root.join("db/seeds.rb")
    assert_equal [["pro", "price_seed_pro"], ["starter", "price_seed_starter"], ["plus", "price_seed_plus"]],
      Plan.ordered.pluck(:key, :stripe_price_id)
    assert_equal [10_000, 700, 2000], Plan.ordered.pluck(:amount_cents)
    assert_equal 4 * 6, PlanFeature.count, "No subscription and each seeded plan have their features"

    Plan.find_by!(key: "pro").update!(name: "Professional", stripe_price_id: "price_admin_pro")
    ENV["STRIPE_PRICE_PRO"] = "price_changed_pro"
    load Rails.root.join("db/seeds.rb")
    assert_equal 3, Plan.count
    assert_equal ["Professional", "price_admin_pro"], Plan.where(key: "pro").pick(:name, :stripe_price_id)

    PlanFeature.where.not(plan_key: [nil, "pro"]).delete_all
    Plan.where.not(key: "pro").delete_all
    load Rails.root.join("db/seeds.rb")
    assert_equal ["pro"], Plan.pluck(:key), "a database that has plans is not given the others back"
  ensure
    saved&.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  def with_price_env(**values)
    saved = Plan::PRICE_VARIABLES.index_with { |key| ENV[key] }
    Plan::PRICE_VARIABLES.each { |key| ENV.delete(key) }
    values.each { |name, value| ENV["STRIPE_PRICE_#{name.upcase}"] = value }
    PlanFeature.delete_all
    Plan.delete_all
    yield
  ensure
    saved&.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  test "the model's plans and the migration's frozen copy agree" do
    assert_equal CreatePlans::SEED, Plan::SEED
  end

  test "one Price id for two plans is refused with a message, and nothing is created" do
    with_price_env(pro: "price_same", plus: "price_same", starter: "price_other") do
      error = assert_raises(ArgumentError) { Plan.seed_defaults! }
      assert_match(/price_same is set for more than one of STRIPE_PRICE_PRO, STRIPE_PRICE_STARTER, STRIPE_PRICE_PLUS/, error.message)
      assert_equal 0, Plan.count
    end
  end

  test "only some of the three Price variables set is warned about, and all or none is not" do
    with_price_env(pro: "price_a") do
      io = StringIO.new
      logger = Rails.logger
      Rails.logger = ActiveSupport::Logger.new(io)
      begin
        Plan.seed_defaults!
      ensure
        Rails.logger = logger
      end
      assert_match(/STRIPE_PRICE_STARTER, STRIPE_PRICE_PLUS not set; those plans are created with no Stripe Price/, io.string)
      assert_equal 3, Plan.count
      assert_nil Plan.where(key: "plus").pick(:stripe_price_id)
    end
    with_price_env { assert_nil Plan.seed_price_warning }
    with_price_env(pro: "a", starter: "b", plus: "c") { assert_nil Plan.seed_price_warning }
  end

  test "accounts:seed_plans seeds an empty database once and then changes nothing" do
    Rails.application.load_tasks unless Rake::Task.task_defined?("accounts:seed_plans")
    with_price_env(pro: "price_a", starter: "price_b", plus: "price_c") do
      out, = capture_io { Rake::Task["accounts:seed_plans"].execute }
      assert_equal "Plans: 0 before, 3 after; plan features: 24\n", out
      Plan.find_by!(key: "plus").update!(name: "Plus+")
      ENV["STRIPE_PRICE_PLUS"] = "price_changed"
      out, = capture_io { Rake::Task["accounts:seed_plans"].execute }
      assert_equal "Plans: 3 before, 3 after; plan features: 24\n", out
      assert_equal ["Plus+", "price_c"], Plan.where(key: "plus").pick(:name, :stripe_price_id)
    end
  end
end
