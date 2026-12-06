require "test_helper"
require Rails.root.join("db/migrate/20261205120000_keep_used_subscription_reviews")

class KeepUsedSubscriptionReviewsTest < ActiveSupport::TestCase
  # The rollback runs in the test's transaction, which undoes it afterwards.
  test "rolling back removes the used reviews the earlier one-per-actor index cannot hold" do
    user = User.create!(email_address: "subscriber@example.test", password: "example secure passphrase", verified_at: Time.current)
    actor = "admin:#{SecureRandom.uuid}"
    2.times { SubscriptionReview.create!(user: user, livemode: false, actor: actor, terms: {}, consumed_at: Time.current) }
    outstanding = SubscriptionReview.create!(user: user, livemode: false, actor: actor, terms: {})
    migration = KeepUsedSubscriptionReviews.new
    migration.verbose = false

    migration.migrate(:down)
    SubscriptionReview.reset_column_information
    assert_equal [outstanding.id], SubscriptionReview.pluck(:id)
    assert_not_includes SubscriptionReview.column_names, "consumed_at"
    assert_raises(ActiveRecord::RecordNotUnique) do
      SubscriptionReview.transaction(requires_new: true) { SubscriptionReview.create!(user: user, livemode: false, actor: actor, terms: {}) }
    end

    migration.migrate(:up)
    SubscriptionReview.reset_column_information
    assert_includes SubscriptionReview.column_names, "consumed_at"
  ensure
    SubscriptionReview.reset_column_information
  end
end
