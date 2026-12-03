module Admin
  # The subscription plans (owner, 2026-12-02): the Mac reads them from
  # GET /subscription/plans. With Stripe's keys set, a plan's amount and
  # currency come from its Stripe Price, read when the admin enters it, so
  # the price the app shows is what Stripe charges. Without them no Price can
  # be set and the amount is entered directly. Plans are never deleted, and
  # every save is recorded (AD-17) with its fields and no account.
  class PlansController < BaseController
    UNAVAILABLE = "Stripe didn’t answer, so the plan is unchanged. Try again.".freeze
    TEXT_FIELDS = %w[key name stripe_price_id includes support position original_position offered amount_cents currency].freeze
    MOVE_OFFSETS = { "up" => -1, "down" => 1 }.freeze

    before_action :find_plan, only: %i[edit update]
    before_action :load_feature_lines, only: %i[index edit update]

    def index
      @plans = Plan.ordered.to_a
      @subscribers = Subscription.current_environment.where(status: Subscription::ONGOING).group(:plan).count
    end

    def new
      @plan = Plan.new(position: (Plan.maximum(:position) || 0) + 1, currency: "usd", interval: "month", offered: true)
    end

    def create
      @plan = Plan.new(interval: "month")
      save(:new)
    end

    def edit
    end

    def update
      save(:edit)
    end

    def move
      offset = MOVE_OFFSETS[params[:direction]]
      neighbor_key = params[:neighbor_key]
      return head :bad_request unless offset && neighbor_key.is_a?(String) && Plan::KEY.match?(neighbor_key)

      moved = AdminChange.authorized(@admin_session) do |actor|
        plans = Plan.ordered.to_a
        index = plans.index { |plan| plan.key == params[:key] }
        raise ActiveRecord::RecordNotFound unless index

        neighbor_index = index + offset
        next unless neighbor_index.between?(0, plans.length - 1) && plans[neighbor_index].key == neighbor_key

        Plan.swap_positions!(plans, index, neighbor_index) { AdminChange.record!(actor, nil, "plan_position") }
        plans[index]
      end

      if moved
        redirect_to admin_plans_path, notice: "Moved the #{moved.name} plan.", status: :see_other
      else
        redirect_to admin_plans_path, alert: "The plan list changed. Choose a move from the current order.", status: :see_other
      end
    end

    private

    # Each plan's feature lines by key, from one read of the features made
    # when the page first asks, after it has read its plans, so a plan
    # created in between still has its rows.
    def load_feature_lines
      table = nil
      @feature_lines = Hash.new do |lines, key|
        table ||= PlanFeature.table
        lines[key] = PlanFeature.lines(PlanFeature.resolve(key, table))
      end
    end

    def find_plan
      @plan = Plan.find_by!(key: params[:key].to_s)
    end

    def save(view)
      input = submitted
      return head :bad_request unless input

      if @plan.persisted?
        @original_position = input.fetch("original_position", @plan.position.to_s)
        return head :bad_request unless position_number(@original_position)&.between?(-2_147_483_648, 2_147_483_647)
      end

      @plan.key = input["key"] if @plan.new_record? && input.key?("key")
      %w[name support position].each { |field| @plan[field] = input[field] if input.key?(field) }
      @plan.includes_text = input["includes"] if input.key?("includes")
      @plan.offered = input["offered"] == "1" if input.key?("offered")
      if Billing.keys_configured?
        @plan.stripe_price_id = input["stripe_price_id"] if input.key?("stripe_price_id")
        return render(view, status: :unprocessable_entity) unless price_accepted?
      else
        @plan.amount_cents = input["amount_cents"] if input.key?("amount_cents")
        @plan.currency = input["currency"] if input.key?("currency")
      end

      created = @plan.new_record?
      AdminChange.authorized(@admin_session) do |actor|
        check_position!(input["position"]) if !created && input.key?("position")
        drop_replaced_price
        fields = created ? Plan::FIELDS.reject { |field| @plan[field].nil? } : @plan.changed & Plan::FIELDS
        write_price_whole
        @plan.save!
        fields.each { |field| AdminChange.record!(actor, nil, "plan_#{field}") }
      end
      notice = created ? "Added the #{@plan.name} plan." : "Saved the #{@plan.name} plan."
      redirect_to admin_plans_path, notice: notice, status: :see_other
    rescue ActiveRecord::RecordInvalid
      if @unchanged_position
        @plan.position = @unchanged_position
        @original_position = @unchanged_position.to_s
      end
      @errors = @plan.errors.each_with_object({}) { |error, all| all[error.attribute] ||= error.full_message }
      render view, status: :unprocessable_entity
    rescue Stripe::StripeError, Billing::NotConfigured
      flash.now[:alert] = UNAVAILABLE
      render view, status: :service_unavailable
    end

    def check_position!(requested)
      original = position_number(@original_position)
      current = Plan.where(id: @plan.id).pick(:position)
      if position_number(requested) == original
        @plan.restore_position!
        @unchanged_position = current
      elsif current != original
        @plan.errors.add(:position, "changed since you opened this plan. Reopen the editor to change its position.")
        raise ActiveRecord::RecordInvalid.new(@plan)
      else
        # The requested value can match the pre-lock read if the position
        # changed between that read and the authority check.
        @plan.position_will_change!
      end
    end

    def position_number(value)
      Integer(value, 10) if /\A[+-]?[0-9]{1,10}\z/.match?(value)
    end

    # Only the form's text fields; anything else is a malformed request.
    def submitted
      fields = params.fetch(:plan, ActionController::Parameters.new)
      return unless fields.is_a?(ActionController::Parameters)

      input = fields.to_unsafe_h.slice(*TEXT_FIELDS)
      input if input.values.all?(String)
    end

    # With Stripe's keys set, an offered plan needs a Price, and a new Price
    # must be an active, licensed Price billed every month; the plan then
    # takes its amount and currency.
    def price_accepted?
      if @plan.stripe_price_id.nil?
        return true unless @plan.offered || @plan.amount_cents.nil?

        return price_refused("Enter the Stripe Price that billing uses for this plan.")
      end
      return refresh_price unless @plan.stripe_price_id_changed?
      # Asked before Stripe is: a Price belongs to one plan.
      return price_refused("Stripe Price belongs to another plan") if @plan.price_taken?

      price = begin
        Billing.stripe_client.v1.prices.retrieve(@plan.stripe_price_id)
      rescue Stripe::InvalidRequestError
        return price_refused("Stripe has no Price with this id.")
      end
      return price_refused("This Stripe Price is not active.") unless price.active == true
      unless price.type == "recurring" && price.recurring&.interval == "month" && price.recurring.interval_count == 1
        return price_refused("Use a recurring Price billed every month.")
      end
      return price_refused("Use a licensed Price, not a metered one.") unless price.recurring.usage_type == "licensed"
      amount = Plan.amount_from_stripe(price.unit_amount, price.currency) if price.unit_amount.is_a?(Integer)
      unless amount&.positive? && price.currency.is_a?(String)
        return price_refused("Use a Price with a fixed amount.")
      end

      take_price(amount, price.currency)
    end

    # Saving a plan reads its unchanged Price again and stores the Price's
    # amount in the plan's units, so a UGX amount stored before the
    # conversion is corrected by opening the plan and saving it. A Price
    # that no longer gives a fixed amount leaves the stored one.
    def refresh_price
      price = Billing.stripe_client.v1.prices.retrieve(@plan.stripe_price_id)
      amount = Plan.amount_from_stripe(price.unit_amount, price.currency) if price.unit_amount.is_a?(Integer)
      return true unless amount&.positive? && price.currency.is_a?(String)

      @price_refreshed = true
      take_price(amount, price.currency)
    rescue Stripe::InvalidRequestError
      true
    end

    # Stripe carries UGX in hundredths; a plan keeps it in whole shillings.
    def take_price(amount, currency)
      @price_read = true
      @plan.amount_cents = amount
      @plan.currency = currency
      true
    end

    PRICE_COLUMNS = %w[stripe_price_id currency amount_cents].freeze

    # Under the admin lock: an unchanged Price read again is not written
    # when another save has since replaced the plan's Price.
    def drop_replaced_price
      return unless @price_refreshed && Plan.where(id: @plan.id).pick(:stripe_price_id) != @plan.stripe_price_id

      @plan.clear_attribute_changes(PRICE_COLUMNS)
      @price_read = false
    end

    # Under the admin lock: a Price read for this save is written whole (its
    # id, currency and amount), even where a value equals the stale one
    # another save has since replaced.
    def write_price_whole
      PRICE_COLUMNS.each { |column| @plan.public_send("#{column}_will_change!") } if @price_read
    end

    def price_refused(message)
      @errors = { stripe_price_id: message }
      false
    end
  end
end
