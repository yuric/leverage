require "test_helper"
require_relative "../support/hosted_grant_stub"

class HostedAdoptionThrottleTest < ActionDispatch::IntegrationTest
  include HostedGrantStub

  setup do
    Session.delete_all
    User.delete_all
    @owner = Scenario.new.owner
    @user = { id: SecureRandom.uuid, email_address: "owner@example.test", email_verified: true }
  end

  test "a Ruby clock step does not change a retry wait measured by the database" do
    with_hosted do
      10.times { exchange }
      travel 2.hours
      exchange(password: Scenario::PASSWORD)
      assert_response :too_many_requests
      assert_operator response.headers.fetch("Retry-After").to_i, :>, 0
      assert_nil @owner.reload.hosted_account_id
    end
  end

  test "two quiet hours lower a maximum retry wait by two tiers before the next failure" do
    seed_failure(@user.fetch(:id), failures: 14, age: 121.minutes)
    with_hosted do
      exchange
      assert_response :unprocessable_entity
      exchange(password: Scenario::PASSWORD)
      assert_response :too_many_requests
      assert_includes 479..480, response.headers.fetch("Retry-After").to_i
    end
  end

  test "a full workspace pool shares an escalating wait among newly presenting accounts" do
    10.times { seed_failure(SecureRandom.uuid) }
    with_hosted do
      exchange
      assert_response :unprocessable_entity
    end

    fresh = @user.merge(id: SecureRandom.uuid)
    with_hosted(identity: fresh) do
      exchange(password: Scenario::PASSWORD)
      assert_response :too_many_requests
      assert_includes 59..60, response.headers.fetch("Retry-After").to_i
      assert_nil @owner.reload.hosted_account_id
    end

    attempt_rows.where(hosted_account_id: nil).update_all("last_failed_at = clock_timestamp() - interval '61 seconds'")
    with_hosted(identity: fresh) do
      exchange
      assert_response :unprocessable_entity
    end

    # A prior overflow comparison cannot turn an account into a primary member.
    with_hosted do
      exchange(password: Scenario::PASSWORD)
      assert_response :too_many_requests
      assert_includes 119..120, response.headers.fetch("Retry-After").to_i
    end

    attempt_rows.where(hosted_account_id: nil).update_all("last_failed_at = clock_timestamp() - interval '121 seconds'")
    with_hosted(identity: fresh) do
      exchange(password: Scenario::PASSWORD)
      assert_response :ok
      assert_equal fresh.fetch(:id), @owner.reload.hosted_account_id
      assert_empty attempt_rows
    end
  end

  test "a quiet primary account frees a slot without waiting for the overflow gate" do
    9.times { seed_failure(SecureRandom.uuid) }
    expired = seed_failure(SecureRandom.uuid, age: 25.hours)
    recent = seed_failure(SecureRandom.uuid)
    with_hosted do
      exchange
      assert_response :unprocessable_entity
      refute HostedAdoptionAttempt.exists?(expired.id)
    end

    fresh = @user.merge(id: SecureRandom.uuid)
    with_hosted(identity: fresh) do
      exchange(password: Scenario::PASSWORD)
      assert_response :too_many_requests
    end

    recent.update_column(:last_failed_at, Leverage::WorkspaceLock.clock - 25.hours)
    with_hosted(identity: fresh) do
      exchange(password: Scenario::PASSWORD)
      assert_response :ok
      assert_equal fresh.fetch(:id), @owner.reload.hosted_account_id
    end
  end

  private

  def exchange(password: "wrong")
    post "/v1/owner/hosted_session", params: { local_password: password }, as: :json, headers: {
      "Idempotency-Key" => SecureRandom.uuid,
      "Authorization" => "Bearer lwg_#{SecureRandom.urlsafe_base64(32, false)}"
    }
  end

  def attempt_rows
    HostedAdoptionAttempt.where(workspace_id: @owner.workspace_id)
  end

  def seed_failure(account_id, failures: 1, age: 1.second)
    attempt_rows.create!(hosted_account_id: account_id, failures: failures, last_failed_at: Leverage::WorkspaceLock.clock - age)
  end
end
