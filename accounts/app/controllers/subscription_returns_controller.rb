# The page Stripe Checkout and the customer portal return the browser to.
# The app reads the subscription from the service; this page only says so.
class SubscriptionReturnsController < ApplicationController
  def show
    render "shared/message", locals: { message: "You can close this tab and return to Leverage." }
  end
end
