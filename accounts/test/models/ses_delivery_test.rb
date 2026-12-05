require "test_helper"

class SesDeliveryTest < ActiveSupport::TestCase
  test "the SES worker submits account mail and retries an unavailable transport" do
    client = Aws::SESV2::Client.new(stub_responses: true, region: "us-east-1")
    previous_method = AccountMailer.delivery_method
    previous_settings = AccountMailer.ses_v2_settings
    AccountMailer.ses_v2_settings = { sesv2_client: client, configuration_set_name: "account-mail-test" }
    AccountMailer.delivery_method = :ses_v2
    user = User.create!(email_address: "ses@example.test", password: "an example long password")
    AccountMailRequest.enqueue(user, "verify")
    client.stub_responses(:send_email, "TooManyRequestsException")
    assert AccountMailRequest.deliver_next
    assert_equal 1, AccountMailRequest.sole.attempts
    client.stub_responses(:send_email, ->(_) { raise Aws::Errors::MissingCredentialsError })
    travel 2.seconds do
      assert AccountMailRequest.deliver_next
      assert_equal 2, AccountMailRequest.sole.attempts
    end
    client.stub_responses(:send_email, { message_id: "example-response" })
    travel 6.seconds do
      assert AccountMailRequest.deliver_next
      assert_empty AccountMailRequest.all
    end
    request = client.api_requests.last
    assert_equal :send_email, request[:operation_name]
    assert_equal "account-mail-test", request[:params].fetch(:configuration_set_name)
    assert_equal "accounts@ageoflever.com", request[:params].fetch(:from_email_address)
    assert_equal [user.email_address], request[:params].dig(:destination, :to_addresses)
    assert_includes request[:params].dig(:content, :raw, :data), "accounts@ageoflever.com"
  ensure
    AccountMailer.delivery_method = previous_method
    AccountMailer.ses_v2_settings = previous_settings
  end
end
