# Confirms a completed account deletion. The address outlives the account only
# until this message is delivered, and the row refers to no other record.
class AccountDeletionNotice < ApplicationRecord
  def self.deliver_next
    transaction do
      notice = where("available_at <= ?", Time.current).order(:available_at, :id).lock("FOR UPDATE SKIP LOCKED").first
      next false unless notice

      AccountMailRequest.attempt(notice) { AccountMailer.deleted(notice.email_address).deliver_now }
      true
    end
  end
end
