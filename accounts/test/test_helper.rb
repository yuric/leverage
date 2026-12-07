ENV["RAILS_ENV"] ||= "test"
require_relative "../config/environment"
require "rails/test_help"
# FR-074: the API suite's guard, mounted from ../api by compose.test.yaml.
require "/no-outside-network/no_outside_network"
require_relative "support/stripe_stub"

class ActionDispatch::IntegrationTest
  setup do
    host! "accounts.example.test"
    ActionMailer::Base.deliveries.clear
  end

  def submit_form(page, action, attributes = {})
    get page
    assert_response :success
    form = Nokogiri::HTML(response.body).css("form").find { |f| f["action"] == action }
    assert form, "expected a form posting to #{action}"
    token = form.at_css('input[name="authenticity_token"]')["value"]
    post action, params: attributes.merge(authenticity_token: token)
  end

  def next_mail_link
    assert AccountMailRequest.deliver_next
    URI(ActionMailer::Base.deliveries.last.body.decoded.lines.grep(/^https:/).sole.strip)
  end
end
