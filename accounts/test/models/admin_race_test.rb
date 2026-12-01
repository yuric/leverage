require "test_helper"

class AdminRaceTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  test "concurrent demotion lock or delete always leaves a usable admin" do
    [:demote, :lock, :delete].repeated_combination(2) do |operations|
      admins = 2.times.map do
        User.create!(email_address: "#{SecureRandom.uuid}@example.test", password: "an example admin password",
          role: "admin", verified_at: Time.current)
      end
      sessions = admins.map { |admin| UserSession.lookup(UserSession.issue(admin, "browser"), "browser") }
      ready = Queue.new
      start = Queue.new
      threads = operations.each_with_index.map do |operation, i|
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            ready << true
            start.pop
            other = admins.fetch(1 - i)
            case operation
            when :lock then AdminChange.lock!(sessions[i], other)
            when :demote then AdminChange.update_profile!(sessions[i], other, { role: "user" })
            when :delete then AdminChange.delete!(sessions[i], other, other.email_address)
            end
            :changed
          rescue AdminChange::Forbidden
            :refused
          end
        end
      end
      2.times { ready.pop }
      2.times { start << true }
      assert_equal [:changed, :refused], threads.map(&:value).sort
      assert_equal 1, User.where(id: admins, role: "admin", disabled_at: nil).where.not(verified_at: nil).count
    ensure
      if admins
        AccountDeletionNotice.where(email_address: admins.map(&:email_address)).delete_all
        AdminChange.where(actor_id: admins).delete_all
        User.where(id: admins).destroy_all
      end
    end
  end
end
