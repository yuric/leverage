module Billing
  # Stripe can take longer to settle a payment than the mail and hosting
  # queues can wait. Drain revocations on their own thread in the worker.
  module SettlementWorker
    def self.start(queue: SubscriptionRevocation, &stopping)
      Thread.new do
        until stopping.call
          begin
            delivered = Rails.application.executor.wrap { queue.deliver_next }
            sleep 1 unless delivered || stopping.call
          rescue StandardError => error
            # A lost database connection can fail before there is an
            # operation to mark. Its durable claim expires automatically.
            Rails.logger.error("Subscription settlement worker interrupted (#{error.class.name})")
            sleep 5 unless stopping.call
          end
        end
      end
    end
  end
end
