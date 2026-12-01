# Confirms a completed account deletion. The address outlives the account only
# until this message is delivered, and the row refers to no other record.
class AccountDeletionNotice < ApplicationRecord
  def self.deliver_next
    AccountMailRequest.deliver_notice(self) { |notice| AccountMailer.deleted(notice.email_address, by_admin: notice.by_admin?) }
  end
end
