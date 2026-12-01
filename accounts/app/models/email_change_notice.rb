# The former address is kept only until delivery. Deleting or renaming
# the account again cannot redirect this notice to a different mailbox.
class EmailChangeNotice < ApplicationRecord
  def self.deliver_next
    AccountMailRequest.deliver_notice(self) { |notice| AccountMailer.email_changed(notice.email_address) }
  end
end
