module Admin
  class UsersController < BaseController
    RETURN_TO_PAID = "return-to-paid".freeze
    PAGE_SIZE = 40
    PLAN_UNAVAILABLE = "Stripe could not confirm the result. Check the subscription and review again.".freeze
    before_action :find_user, except: :index
    before_action :select_plan, only: %i[review_plan change_plan]
    before_action :load_apps, only: %i[show edit apps]

    rescue_from Billing::Portal::UnsafeClassicGrant do |error|
      flash.now[:alert] = error.message
      render :change_plan, status: :conflict
    end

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
      load_app_counts
    end

    # One row's apps, opened under it on the users list (AD-6): the
    # profile's apps section, without the page around it.
    def apps
      render partial: "apps", locals: { apps: @apps, section_id: "apps-#{@user.id}" }
    end

    def show
    end

    def edit
      render :show
    end

    def update
      save_profile(params[:only])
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
      saved(stripe_email_pending: @user.stripe_email_pending?)
    end

    def image
      blob = @user.image.blob
      return head :not_found unless blob && User::ProfileImage::CONTENT_TYPES.include?(blob.content_type)

      response.set_header("X-Content-Type-Options", "nosniff")
      response.set_header("Content-Disposition", "inline")
      response.set_header("Content-Type", blob.content_type)
      self.response_body = Enumerator.new { |output| blob.download { |chunk| output << chunk } }
    end

    def confirm_lock
      @action = "lock"
      render :confirmation
    end

    def lock
      return problem("Confirm that you want to lock this account.") unless request.request_parameters["confirmed"] == "1"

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
      typed_email = request.request_parameters["typed_email"]
      case AdminChange.delete!(@admin_session, @user, typed_email)
      when :deleted
        redirect_to admin_users_path, notice: "Deleted #{@user.display_name}’s account.", status: :see_other
      when :mismatch
        @errors = { typed_email: "The email must match exactly." }
        @values = { typed_email: typed_email }
        render :confirmation, status: :unprocessable_entity
      when :subscription_running
        name = @user.first_name.presence || @user.email_address
        flash.now[:alert] = "#{name} still has a running subscription. Choose End at period end first, then delete the account."
        render :confirmation, status: :conflict
      when :subscription_pending
        name = @user.first_name.presence || @user.email_address
        flash.now[:alert] = "#{name}'s subscription is waiting for its first payment, so the account was not deleted. " \
          "If it stays unpaid, Stripe ends it by itself in about a day. If deletion is still refused after that, the owner can " \
          "see every subscription in Stripe's billing portal."
        render :confirmation, status: :conflict
      when :billing_unavailable
        flash.now[:alert] = "Stripe didn't answer, so the account was not deleted. Try again in a few minutes."
        render :confirmation, status: :service_unavailable
      when :checkout_live
        name = @user.first_name.presence || @user.email_address
        flash.now[:alert] = "#{name} has live Stripe billing that this service, without a live Stripe key, can't check or " \
          "close, so the account was not deleted. Try again once the service is back on a live key."
        render :confirmation, status: :service_unavailable
      when :checkout_elsewhere
        name = @user.first_name.presence || @user.email_address
        flash.now[:alert] = "#{name} has a sandbox Stripe checkout that the live key can't close, so the account was not " \
          "deleted. Stripe closes it by itself in about a day. Try again after that."
        render :confirmation, status: :service_unavailable
      else
        head :not_found
      end
    end

    def plans
      @subscription = Subscription.for(@user)
      binding = StripeCustomer.for(@user)
      if binding && Billing.configured?
        begin
          if @subscription
            Billing::Sync.subscription!(@subscription.stripe_subscription_id, binding: binding)
            @subscription.reload
            @next_payment = Billing::NextPayment.for(@user, @subscription) if @subscription.state[:status] == "active"
          end
        rescue Stripe::StripeError
          @subscription_stale = true
        end
        load_invoices(binding)
      end
      activities = BillingActivity.where(user: @user, livemode: Billing.livemode?).order(occurred_at: :desc, id: :desc)
      @activities, @activity_page, @more_activity = history_page(activities, :activity_page)
      attempts = AdminChange.where(target_id: @user.id, field: "plan").order(created_at: :desc, id: :desc)
      @attempts, @attempt_page, @more_attempts = history_page(attempts, :attempt_page)
    end

    def change_plan
      auth = plan_verifier.verified(request.request_parameters["confirmation"].to_s, purpose: :plan_change)
      unless auth && auth.first(3) == [@admin_session.id, @user.id, @plan]
        return problem("Review the plan and its price before confirming.")
      end
      # The field-only attempt is committed before Stripe I/O. Confirmed
      # activity is recorded when Stripe returns the new subscription.
      AdminChange.authorized(@admin_session) { |actor| AdminChange.record!(actor, @user, "plan") }
      raise Billing::NotConfigured unless Billing.configured?
      result = Billing::Changes.confirm(@user, token: auth[4], actor: "admin:#{current_admin.id}", action: auth[3],
        plan: @target_plan)
      return problem("This review is no longer available. Review the subscription again.", :conflict) unless result == :changed
      redirect_to plans_admin_user_path(@user), notice: "Subscription updated.", status: :see_other
    rescue Stripe::StripeError, Billing::NotConfigured
      plan_unavailable
    end

    def review_plan
      raise Billing::NotConfigured unless Billing.configured?
      row = Subscription.for(@user)
      return problem("This subscription cannot be changed.", :conflict) unless row&.ongoing? && row.plan
      # Older profile forms and saved links use GET. Opening or prefetching
      # one must never replace an operator's outstanding confirmation.
      if request.get? || request.head?
        @prepare_review = true
        return render :change_plan
      end
      action = if @plan == "none"
        "cancel"
      elsif @plan == RETURN_TO_PAID
        "return_to_paid"
      elsif row.ending?
        "grant"
      else
        "change"
      end
      @quote = Billing::Changes.quote(@user, action: action, plan: @target_plan, actor: "admin:#{current_admin.id}")
      return problem("This subscription cannot be changed.", :conflict) unless @quote
      @plan_name = Plan.where(key: @quote.fetch("plan")).pick(:name) if action == "return_to_paid"
      @confirmation = plan_verifier.generate([@admin_session.id, @user.id, @plan, action, @quote.fetch("token")],
        purpose: :plan_change, expires_in: 15.minutes)
      render :change_plan
    rescue Stripe::StripeError, Billing::NotConfigured
      plan_unavailable
    end

    private

    def plan_verifier = Rails.application.message_verifier(:admin_plan)

    def history_page(rows, param)
      page = params[param].to_s.to_i.clamp(1, [rows.count.fdiv(PAGE_SIZE).ceil, 1].max)
      results = rows.offset((page - 1) * PAGE_SIZE).limit(PAGE_SIZE + 1).to_a
      [results.take(PAGE_SIZE), page, results.size > PAGE_SIZE]
    end

    def load_invoices(binding)
      scope = { customer: binding.customer_id, limit: PAGE_SIZE }
      verifier = Rails.application.message_verifier(:admin_invoices)
      if params[:invoices_after].present?
        after = verifier.verified(params[:invoices_after].to_s, purpose: binding.id.to_s)
        return head :bad_request unless after
        scope[:starting_after] = after
      end
      page = Billing.client.v1.invoices.list(scope)
      @invoices = page.data.select { |invoice| invoice.customer == binding.customer_id }
      if page.has_more && @invoices.any?
        @invoices_after = verifier.generate(@invoices.last.id, purpose: binding.id.to_s, expires_in: 1.hour)
      end
    rescue Stripe::StripeError
      @invoices_unavailable = true
    end

    def find_user
      @user = User.find(params[:id])
    end

    # The account's apps from the hosting service's admin API (FR-092,
    # FR-094): nil when hosted apps are not set up, :unavailable when the
    # hosting service cannot be asked, so the profile still opens.
    def load_apps
      admin_api = Hosting::Admin.client
      @apps = admin_api && admin_api.apps(@user.hosting_account_id)["apps"].to_a
    rescue Hosting::Unavailable
      @apps = :unavailable
    end

    # The page's live app counts in one call to the hosting service (AD-4),
    # keyed by hosted account ID; nil when hosted apps are not set up or the
    # hosting service cannot be asked, so the list still opens.
    def load_app_counts
      admin_api = Hosting::Admin.client
      @app_counts = admin_api.app_counts(@users.map(&:hosting_account_id)) if admin_api && @users.any?
    rescue Hosting::Unavailable
      @app_counts = nil
    end

    def select_plan
      input = (request.get? || request.head?) ? request.query_parameters : request.request_parameters
      @plan = input["plan"]
      return if ["none", RETURN_TO_PAID].include?(@plan)

      @plan_name = @plan.is_a?(String) && Plan.offered.where(key: @plan).pick(:name)
      return problem("Choose a plan.") unless @plan_name
      @target_plan = @plan
    end

    def plan_unavailable
      flash.now[:alert] = PLAN_UNAVAILABLE
      render :change_plan, status: :service_unavailable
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
      saved(stripe_email_pending: @user.stripe_email_pending?)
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

    def saved(stripe_email_pending: false)
      location = params[:return_to] == "list" ? admin_users_path : admin_user_path(@user)
      if stripe_email_pending
        redirect_to location, alert: "Stripe didn't answer, so the Stripe email is still pending.", status: :see_other
      else
        redirect_to location, notice: "Saved #{@user.display_name}’s profile.", status: :see_other
      end
    end
  end
end
