module Admin
  class UsersController < BaseController
    PAGE_SIZE = 40
    PLAN_UNAVAILABLE = "Stripe didn’t answer, so the plan is unchanged. Try again.".freeze
    before_action :find_user, except: :index

    def index
      @total_accounts = User.count
      @locked_count = User.where.not(disabled_at: nil).count
      @query = params[:q].to_s.strip
      matches = User.all
      if @query.present?
        prefix = "#{User.sanitize_sql_like(@query.downcase)}%"
        matches = matches.where("email_address LIKE :prefix OR lower(first_name) LIKE :prefix OR lower(last_name) LIKE :prefix",
          prefix: prefix)
      end
      @matched_count = @query.empty? ? @total_accounts : matches.count
      last_page = [(@matched_count + PAGE_SIZE - 1) / PAGE_SIZE, 1].max
      @page = params[:page].to_s.to_i.clamp(1, last_page)
      @users = matches.with_attached_image.preload(:subscriptions).order(created_at: :desc, id: :desc)
        .offset((@page - 1) * PAGE_SIZE).limit(PAGE_SIZE).to_a
    end

    def show
    end

    def edit
      render :show
    end

    def update
      save_profile(params[:only])
    end

    def set_password
      save_profile("password")
    end

    def upload_image
      save_profile("image")
    end

    def remove_image
      AdminChange.update_profile!(@admin_session, @user, {}) do |user|
        if user.image.attached?
          user.remove_profile_image
          user.save!
          "image"
        end
      end
      saved
    end

    def image
      blob = @user.image.blob
      return head :not_found unless blob && User::ProfileImage::CONTENT_TYPES.include?(blob.content_type)

      response.set_header("X-Content-Type-Options", "nosniff")
      response.set_header("Content-Disposition", "inline")
      response.set_header("Content-Type", blob.content_type)
      self.response_body = Enumerator.new { |output| blob.download { |chunk| output << chunk } }
    end

    def lock
      @action = "lock"
      return render :confirmation if request.get?
      return problem("Confirm that you want to lock this account.") unless params[:confirmed] == "1"

      AdminChange.lock!(@admin_session, @user)
      saved
    end

    def unlock
      AdminChange.unlock!(@admin_session, @user)
      saved
    end

    def confirm_delete
      @action = "delete"
      render :confirmation
    end

    def destroy
      @action = "delete"
      case AdminChange.delete!(@admin_session, @user, params[:typed_email])
      when :deleted
        redirect_to admin_users_path, notice: "Deleted #{@user.display_name}’s account.", status: :see_other
      when :mismatch
        @errors = { typed_email: "The email must match exactly." }
        @values = { typed_email: params[:typed_email] }
        render :confirmation, status: :unprocessable_entity
      when :subscription_running
        name = @user.first_name.presence || @user.email_address
        flash.now[:alert] = "#{name} still has a running subscription. Choose No plan first, then delete the account."
        render :confirmation, status: :conflict
      when :billing_unavailable
        flash.now[:alert] = "Stripe didn't answer, so the account was not deleted. Try again in a few minutes."
        render :confirmation, status: :service_unavailable
      else
        head :not_found
      end
    end

    def change_plan
      @plan = params[:plan]
      return problem("Choose a plan.") unless @plan == "none" || Billing::PLANS.include?(@plan)
      return review_plan if request.get?

      verifier = Rails.application.message_verifier(:admin_plan)
      confirmed = verifier.verified(params[:confirmation].to_s, purpose: :plan_change)
      row = Subscription.for(@user)
      unless confirmed && confirmed.first(4) == [@admin_session.id, @user.id, @plan, row&.stripe_subscription_id]
        return problem("Review the plan and its price before confirming.")
      end

      # Commit the operator's attempt before sending an instruction to Stripe.
      AdminChange.authorized(@admin_session) { |actor| AdminChange.record!(actor, @user, "plan") }
      result = AdminChange.authorized(@admin_session) do
        raise Billing::NotConfigured unless Billing.configured?
        @user.with_lock do
          current = Subscription.for(@user)
          next :unavailable unless current&.ongoing? && !current.ending? &&
            current.stripe_subscription_id == confirmed[3] && (@plan == "none" || Billing.price_for(@plan) == confirmed[4])

          @plan == "none" ? Billing::Changes.cancel(@user) : Billing::Changes.change_plan(@user, @plan)
        end
      end
      return problem("This subscription cannot be changed.", :conflict) unless result == :changed
      saved
    rescue Stripe::StripeError, Billing::NotConfigured
      flash.now[:alert] = PLAN_UNAVAILABLE
      render :change_plan, status: :service_unavailable
    end

    private

    def find_user
      @user = User.find(params[:id])
    end

    def review_plan
      raise Billing::NotConfigured unless Billing.configured?
      row = Subscription.for(@user)
      return problem("This subscription cannot be changed.", :conflict) unless row&.ongoing? && !row.ending?

      if @plan == "none"
        @price = "$0.00"
      else
        price_id = Billing.price_for(@plan)
        price = Billing.client.v1.prices.retrieve(price_id)
        # The operator provisions recurring monthly USD Prices (billing runbook).
        unless price.id == price_id && price.currency == "usd" && price.unit_amount.is_a?(Integer) &&
            price.recurring&.interval == "month" && price.recurring.interval_count == 1
          raise Billing::NotConfigured
        end
        @price = helpers.number_to_currency(BigDecimal(price.unit_amount) / 100) + " per month"
      end
      @confirmation = Rails.application.message_verifier(:admin_plan).generate(
        [@admin_session.id, @user.id, @plan, row.stripe_subscription_id, price_id], purpose: :plan_change, expires_in: 15.minutes)
      render :change_plan
    end

    def save_profile(only)
      allowed = AdminChange::PROFILE_FIELDS + ["image"]
      return head :bad_request if only && !allowed.include?(only) && only != "retry"
      submitted = params.fetch(:user, ActionController::Parameters.new)
      return head :bad_request unless submitted.is_a?(ActionController::Parameters)
      input = submitted.permit(*allowed).to_h.symbolize_keys
      return head :bad_request unless input.except(:image).values.all?(String)
      input = input.slice(only.to_sym) if only
      @values = input.except(:password, :image)
      upload = input.delete(:image)
      if only == "password" && input[:password].blank?
        @errors = { password: "Use at least 12 characters." }
        return render :show, status: :unprocessable_entity
      end
      input.delete(:password) if input[:password] == ""
      if upload.present? || only == "image"
        blob = User.prepare_profile_image(upload)
        unless blob
          @errors = { image: User::ProfileImage::REJECTED }
          return render :show, status: :unprocessable_entity
        end
      end
      AdminChange.update_profile!(@admin_session, @user, input) do |user|
        if blob
          user.image = blob
          user.save!
          "image"
        end
      end
      saved
    rescue ActiveRecord::RecordInvalid => error
      @errors = error.record.errors.to_hash.transform_values(&:first)
      @user.reload
      render :show, status: :unprocessable_entity
    rescue User::ProfileImage::Unavailable
      flash.now[:alert] = "The image could not be stored. Try again."
      render :show, status: :service_unavailable
    ensure
      User.discard_profile_image(blob) if blob
    end

    def saved
      location = params[:return_to] == "list" ? admin_users_path : admin_user_path(@user)
      redirect_to location, notice: "Saved #{@user.display_name}’s profile.", status: :see_other
    end
  end
end
