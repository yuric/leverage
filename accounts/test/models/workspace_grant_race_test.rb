require "test_helper"

class WorkspaceGrantRaceTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  test "concurrent redeemers receive only one identity" do
    user = User.create!(email_address: "#{SecureRandom.uuid}@example.test", password: "example secure passphrase", verified_at: Time.current)
    grant = WorkspaceGrant.issue(UserSession.issue(user, "native"))
    ready = Queue.new
    start = Queue.new
    workers = 2.times.map do
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ready << true
          start.pop
          WorkspaceGrant.redeem(grant)
        end
      end
    end
    workers.size.times { ready.pop }
    workers.size.times { start << true }
    identities = workers.map(&:value).compact
    assert_equal [user.id], identities.map { |identity| identity.fetch("id") }
  ensure
    user&.destroy!
  end
end
