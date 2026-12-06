# A subscription plan (owner, 2026-12-02). An admin edits the plans on the
# admin page; the Mac reads them from GET /subscription/plans, so a plan's
# name, price, lines, support, order, or a new or retired plan reaches every
# Mac without an app download. `key` is what subscriptions store and what
# the app sends. A retired plan (offered false) is still listed, so the app
# can name an existing subscriber's plan, but Checkout and Change plan
# refuse it. Plans are never deleted.
class Plan < ApplicationRecord
  KEY = /\A[a-z][a-z0-9_]{1,30}\z/
  INTERVALS = %w[month].freeze
  MAX_INCLUDES = 8
  # What GET /subscription/plans answers: never a Stripe id or a timestamp.
  PUBLIC = %w[key name amount_cents currency interval includes support offered].freeze
  # The fields an admin save records in AdminChange, as plan_<field>.
  FIELDS = %w[key name amount_cents currency interval includes support position offered stripe_price_id].freeze
  SYMBOLS = { "usd" => "$", "eur" => "€", "gbp" => "£", "cad" => "CA$", "aud" => "A$", "jpy" => "¥" }.freeze
  # Currencies whose minor unit is the major unit (Stripe's zero-decimal list).
  # A plan's amount counts them whole, as every release has.
  ZERO_DECIMAL = %w[bif clp djf gnf jpy kmf krw mga pyg rwf ugx vnd vuv xaf xof xpf].freeze
  # Zero-decimal currencies whose Stripe API amounts are still in hundredths
  # (docs.stripe.com/currencies, "Special cases": 5 UGX is 500). An amount
  # Stripe reports in one is converted to whole units before a plan keeps it.
  STRIPE_HUNDREDTHS = %w[ugx].freeze
  # ISO currency display precision, independent of the units Stripe carries.
  THREE_DECIMAL_DISPLAY = %w[bhd iqd jod kwd lyd omr tnd].freeze

  # The three plans of the earlier fixed list, created by
  # Plan.seed_defaults! on a database that has none, each with the Price id
  # its STRIPE_PRICE_<KEY> variable holds then. The CreatePlans migration
  # keeps a frozen copy of its own, which a test compares with this one.
  SEED = [
    { key: "pro", name: "Pro", amount_cents: 10_000, position: 1,
      support: "Private email support, answered within one business day" },
    { key: "starter", name: "Starter", amount_cents: 700, position: 2,
      support: "Community support through GitHub" },
    { key: "plus", name: "Plus", amount_cents: 2000, position: 3,
      support: "Private email support, answered within three business days" }
  ].freeze

  NAMES = { "amount_cents" => "Amount", "stripe_price_id" => "Stripe Price", "includes" => "Includes" }.freeze

  attr_readonly :key

  scope :ordered, -> { order(:position, :key) }
  scope :offered, -> { where(offered: true) }

  normalizes :currency, with: ->(value) { value.to_s.strip.downcase }
  normalizes :stripe_price_id, with: ->(value) { value.to_s.strip.presence }

  validates :key, format: { with: KEY, message: "must start with a lowercase letter and use 2 to 31 lowercase letters, digits or underscores" },
    uniqueness: true, exclusion: { in: %w[none], message: "is reserved for No subscription" }
  validates :name, presence: true, length: { maximum: 40 }
  validates :amount_cents, numericality: { only_integer: true, greater_than: 0, less_than_or_equal_to: 2_147_483_647 }
  validates :currency, format: { with: /\A[a-z]{3}\z/, message: "must be a three-letter ISO 4217 code" }
  validates :interval, inclusion: { in: INTERVALS }
  validates :support, presence: true, length: { maximum: 160 }
  validates :position, numericality: { only_integer: true, greater_than_or_equal_to: -2_147_483_648, less_than_or_equal_to: 2_147_483_647 }
  validate :includes_lines
  validate :price_belongs_to_one_plan
  validate :one_plan_stays_offered

  before_save :keep_former_price
  # A new plan starts with the features of No subscription (FR-189).
  after_create { PlanFeature.copy_defaults_to(key) }

  PRICE_VARIABLES = SEED.map { |plan| "STRIPE_PRICE_#{plan[:key].upcase}" }.freeze

  # Creates each SEED plan that is not there yet, with the Price id its
  # environment variable holds now, or none. Rows already there are left as
  # they are. Refuses one Price id given for two plans, with a message,
  # before the unique index would.
  def self.seed_defaults!(connection: self.connection)
    prices = SEED.to_h { |plan| [plan[:key], ENV["STRIPE_PRICE_#{plan[:key].upcase}"].presence] }
    shared = prices.values.compact.tally.select { |_, count| count > 1 }.keys
    if shared.any?
      raise ArgumentError, "#{shared.join(', ')} is set for more than one of #{PRICE_VARIABLES.join(', ')}; " \
        "a Price belongs to one plan"
    end
    warning = seed_price_warning
    Rails.logger.warn(warning) if warning
    SEED.each do |plan|
      values = [plan[:key], plan[:name], plan[:amount_cents], "usd", "month", "{\"Everything in Leverage\"}",
        plan[:support], plan[:position], true, prices.fetch(plan[:key])].map { |value| connection.quote(value) }
      connection.execute <<~SQL
        INSERT INTO plans (key, name, amount_cents, currency, interval, includes, support, position, offered,
          stripe_price_id, created_at, updated_at)
        VALUES (#{values.join(', ')}, CURRENT_TIMESTAMP, CURRENT_TIMESTAMP)
        ON CONFLICT (key) DO NOTHING
      SQL
    end
  end

  # What db/seeds.rb and `accounts:seed_plans` run: the plans of
  # seed_defaults! when there is no plan, and the plan features' defaults
  # when there is no feature row. A database that has either is left as it
  # is, so an admin's edits stand. Run it again and nothing changes.
  def self.seed_empty_database!
    seed_defaults! unless exists?
    PlanFeature.seed_defaults! unless PlanFeature.exists?
  end

  # A message when only some of the three Price variables are set, since a
  # plan created without a Price keeps billing off until an admin sets one.
  def self.seed_price_warning
    set = PRICE_VARIABLES.select { |name| ENV[name].present? }
    return if set.empty? || set.size == PRICE_VARIABLES.size

    "#{(PRICE_VARIABLES - set).join(', ')} not set; those plans are created with no Stripe Price"
  end

  # The caller holds the admin write lock and has checked both neighbors.
  def self.swap_positions!(plans, index, neighbor_index)
    ordered = plans.dup
    ordered[index], ordered[neighbor_index] = ordered[neighbor_index], ordered[index]
    slots = plans.map(&:position)
    assignments = ordered.zip(slots)

    # If exchanging slots would let the database's key tie-break undo the
    # desired order, assign consecutive positions to make the order explicit.
    tied_pairs = assignments.each_cons(2).select { |left, right| left.last == right.last }
    if tied_pairs.any?
      key_ranks = order(:key).pluck(:key).each_with_index.to_h
      if tied_pairs.any? { |left, right| key_ranks.fetch(left.first.key) > key_ranks.fetch(right.first.key) }
        assignments = ordered.zip(1..ordered.length)
      end
    end

    now = Time.current
    assignments.each do |plan, position|
      next if plan.position == position

      raise ActiveRecord::RecordNotFound unless plan.update_columns(position: position, updated_at: now)
      yield
    end
  end

  def self.human_attribute_name(attribute, options = {})
    NAMES[attribute.to_s] || super
  end

  # The admin pages address a plan by its key.
  def to_param = key

  # The key of the plan whose current or former Price this is.
  def self.key_for_price(price_id)
    return if price_id.blank?

    where(stripe_price_id: price_id).or(where("? = ANY (former_stripe_price_ids)", price_id)).pick(:key)
  end

  # Whether every offered plan has a Price, and there is at least one: one
  # query, since every Stripe call asks it.
  def self.billable?
    offered.pick(Arel.sql("COUNT(*) > 0 AND COUNT(*) = COUNT(stripe_price_id)")) == true
  end

  def self.minor_units_per_major(currency)
    ZERO_DECIMAL.include?(currency.to_s.downcase) ? 1 : 100
  end

  # The minor units in one major unit of an amount Stripe's API carries.
  def self.stripe_units_per_major(currency)
    STRIPE_HUNDREDTHS.include?(currency.to_s.downcase) ? 100 : minor_units_per_major(currency)
  end

  # A Stripe amount in a plan's units, or nil when it does not convert
  # exactly (Stripe charges UGX in whole shillings, so it always does).
  def self.amount_from_stripe(amount, currency)
    units, stripe_units = minor_units_per_major(currency), stripe_units_per_major(currency)
    amount * units / stripe_units if (amount * units) % stripe_units == 0
  end

  # "$20", "$7.50", "€9", or "12.50 CHF" for a currency without a symbol.
  def self.amount_text(cents, currency, units: minor_units_per_major(currency), minimum_fraction_digits: 0)
    currency = currency.to_s.downcase
    major = BigDecimal(cents) / units
    whole, fraction = major.to_s("F").split(".", 2)
    digits = [minimum_fraction_digits, fraction == "0" ? 0 : 2].max
    number = digits.zero? ? whole : "#{whole}.#{fraction.ljust(digits, "0")}"
    symbol = SYMBOLS[currency]
    symbol ? "#{symbol}#{number}" : "#{number} #{currency.upcase}"
  end

  def self.stripe_amount_text(cents, currency, with_currency: false)
    currency = currency.to_s.downcase
    digits = THREE_DECIMAL_DISPLAY.include?(currency) ? 3 : 0
    text = amount_text(cents, currency, units: stripe_units_per_major(currency), minimum_fraction_digits: digits)
    with_currency && SYMBOLS.key?(currency) ? "#{text} #{currency.upcase}" : text
  end

  def price_text
    "#{self.class.amount_text(amount_cents, currency)} a #{interval}"
  end

  def public_attributes
    attributes.slice(*PUBLIC).merge("minor_units_per_major" => self.class.minor_units_per_major(currency))
  end

  # One line per entry; blank lines are dropped.
  def includes_text=(text)
    self.includes = text.to_s.lines.map(&:strip).reject(&:empty?)
  end

  def includes_text
    includes.to_a.join("\n")
  end

  # Whether another plan uses this plan's Price, now or before.
  def price_taken?
    return false unless stripe_price_id

    others = Plan.where.not(id: id)
    others.where(stripe_price_id: stripe_price_id).or(others.where("? = ANY (former_stripe_price_ids)", stripe_price_id)).exists?
  end

  private

  def includes_lines
    lines = includes
    return errors.add(:includes, "must be a list of lines") unless lines.is_a?(Array) && lines.all?(String)

    errors.add(:includes, "can have at most #{MAX_INCLUDES} lines") if lines.size > MAX_INCLUDES
    errors.add(:includes, "lines must each have 1 to 120 characters") unless lines.all? { |line| line.strip.length.between?(1, 120) }
  end

  def price_belongs_to_one_plan
    return unless will_save_change_to_stripe_price_id?

    errors.add(:stripe_price_id, "belongs to another plan") if price_taken?
  end

  def one_plan_stays_offered
    return unless persisted? && will_save_change_to_offered? && !offered

    errors.add(:offered, "cannot be turned off for the last offered plan") unless Plan.offered.where.not(id: id).exists?
  end

  # A plan moved to a new Price keeps the old one, so the webhook and the
  # receipts still map existing subscribers' Price back to it.
  def keep_former_price
    return unless will_save_change_to_stripe_price_id?

    previous = stripe_price_id_in_database
    former = former_stripe_price_ids.to_a - [stripe_price_id]
    former << previous if previous.present? && previous != stripe_price_id && !former.include?(previous)
    self.former_stripe_price_ids = former
  end
end
