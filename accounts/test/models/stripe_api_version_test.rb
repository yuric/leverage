require "test_helper"

# The webhook endpoint in Stripe is created at this version, so Stripe sends
# events shaped for it. A stripe gem bump that moves the gem's default must be
# a deliberate decision: change the literal here and in
# config/initializers/stripe.rb, and re-check the parsers in app/models/billing.
class StripeApiVersionTest < ActiveSupport::TestCase
  ENDPOINT_API_VERSION = "2026-11-18.endive".freeze

  test "the service pins the API version its webhook endpoint is created at" do
    assert_equal ENDPOINT_API_VERSION, Stripe.api_version
  end

  test "the pinned version still equals the stripe gem's own version" do
    assert_equal ENDPOINT_API_VERSION, Stripe::ApiVersion::CURRENT,
      "the stripe gem moved to another API version: decide deliberately, then update the pin, " \
      "the webhook endpoint (infra/accounts/README.md, Billing) and the Billing parsers"
  end
end
