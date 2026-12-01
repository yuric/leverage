require "net/smtp"

class AccountMailRequest < ApplicationRecord
  belongs_to :user

  def self.enqueue(user, purpose)
    transaction do
      # A recent message is still usable while the account's link state is
      # unchanged. Coalesce mail without refusing another client's request.
      next unless RequestLimit.allowed?("mail/#{purpose}", "#{user.id}/#{user.link_state}", 1)

      insert_all([{ user_id: user.id, purpose: purpose, available_at: Time.current }], unique_by: [:user_id, :purpose])
    end
  end

  def self.deliver_next
    transaction do
      request = where("available_at <= ?", Time.current).order(:available_at, :id).lock("FOR UPDATE SKIP LOCKED").first
      next false unless request

      request.deliver
      true
    end
  end

  def self.deliver_notice(model)
    model.transaction do
      notice = model.where("available_at <= ?", Time.current).order(:available_at, :id).lock("FOR UPDATE SKIP LOCKED").first
      next false unless notice

      attempt(notice) { yield(notice).deliver_now }
      true
    end
  end

  # Deliver a queued message once, or schedule a retry with backoff after a
  # transient transport failure. Account deletion notices share this policy.
  def self.attempt(record)
    yield
    record.destroy!
  rescue Net::SMTPError, IOError, SystemCallError, Timeout::Error, SocketError, OpenSSL::SSL::SSLError,
    Aws::SESV2::Errors::ServiceError, Aws::Errors::MissingCredentialsError, Seahorse::Client::NetworkingError => error
    Rails.logger.warn("Account mail delivery failed (#{error.class.name}); retry scheduled")
    record.update!(attempts: record.attempts + 1, available_at: [2**[record.attempts, 10].min, 900].min.seconds.from_now)
  end

  def deliver
    # A worker interrupted after email acceptance can deliver a duplicate. The
    # links share the same one-time account state, so only one can be redeemed.
    self.class.attempt(self) do
      unless user.disabled_at? || (purpose == "verify" && user.verified_at?)
        AccountMailer.public_send(purpose, user).deliver_now
      end
    end
  end
end
