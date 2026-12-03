module Admin
  class SubscriptionRevocationsController < BaseController
    rescue_from SubscriptionRevocation::Stale do
      problem("The reviewed terms changed or expired. Review the subscription again.", :conflict)
    end
    rescue_from Billing::RevocationQuote::Review do |error|
      problem(error.message, :conflict)
    end
    rescue_from Stripe::StripeError, Billing::NotConfigured do
      problem("Stripe could not verify the settlement. Try again.", :service_unavailable)
    end

    def new
      @user = User.find(params[:user_id])
      @quote, @confirmation = SubscriptionRevocation.review(@admin_session, @user)
    end

    def create
      user = User.find(params[:user_id])
      op = SubscriptionRevocation.confirm!(@admin_session, user, request.request_parameters["confirmation"])
      op.reconcile! unless op.status == "succeeded"
      redirect_to admin_subscription_revocation_path(op), status: :see_other
    end

    def index
      @operations = SubscriptionRevocation.environment.where.not(status: "succeeded").order(created_at: :desc)
    end

    def show
      @operation = SubscriptionRevocation.environment.find(params[:id])
      if @operation.revoked_at && ((@operation.status == "needs_review" && !@operation.credit_note_id) || @operation.status == "failed")
        @replacement, @confirmation = @operation.review_funding(@admin_session)
      end
    rescue Billing::RevocationQuote::Review => error
      @review_problem = error.message
      render :show
    rescue Stripe::StripeError, Billing::NotConfigured
      @review_problem = "Stripe could not verify revised terms. Try again."
      render :show
    end

    def retry_settlement
      operation = SubscriptionRevocation.environment.find(params[:id])
      operation.retry_settlement!(@admin_session, request.request_parameters["confirmation"])
      redirect_to admin_subscription_revocation_path(operation), status: :see_other
    end
  end
end
