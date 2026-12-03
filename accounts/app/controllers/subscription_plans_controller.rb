# The subscription plans the Mac shows (owner, 2026-12-02): every plan in
# display order, retired ones with offered false so the app can name an
# existing subscriber's plan. Nothing in it is private, so no credential is
# asked for and a bearer, if sent, is ignored. It answers with billing off.
class SubscriptionPlansController < ActionController::API
  def index
    response.set_header("Cache-Control", "no-cache")
    render json: { plans: Plan.ordered.map(&:public_attributes) }
  end
end
