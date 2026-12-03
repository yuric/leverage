# The billing code of the release before the snapshot's write counter and
# Checkout requests, for tests of a deploy and of a rollback: what a task
# of that release does to the same database.
#
# previous_release/checkout.rb and previous_release/sync.rb are the files
# accounts/app/models/billing/checkout.rb and sync.rb of main at commit
# b7085327, byte for byte; `git diff b7085327:accounts/app/models/billing/sync.rb
# accounts/test/support/previous_release/sync.rb` is empty. They are
# evaluated inside PreviousRelease, so PreviousRelease::Billing::Sync and
# ::Checkout are that release's modules, calling each other. Everything
# else they name (the configuration, the Stripe client and the models,
# whose code they use is unchanged since) is today's.
module PreviousRelease
  module Billing
    class << self
      def method_missing(name, ...) = ::Billing.public_send(name, ...)
      def respond_to_missing?(name, include_private = false) = ::Billing.respond_to?(name, include_private)
      def const_missing(name) = ::Billing.const_get(name)
    end
  end

  %w[sync checkout].each do |file|
    path = File.expand_path("previous_release/#{file}.rb", __dir__)
    module_eval(File.read(path), path)
  end
end
