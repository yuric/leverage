module Hosting
  # The admin page's Open (FR-093, FR-103): a signed mark, carried by the
  # link to the gate, that the app is opened from the admin page. With it
  # the gate takes the admin's path, confirmation and record, even for the
  # admin's own app; without it an owner opens their app as its owner.
  module AdminOpen
    PURPOSE = :hosting_admin_open

    module_function

    def token(host)
      verifier.generate(host, purpose: PURPOSE)
    end

    def from_admin_page?(token, host)
      token.is_a?(String) && verifier.verified(token, purpose: PURPOSE) == host
    rescue ActiveSupport::MessageVerifier::InvalidSignature, ArgumentError
      false
    end

    def verifier
      Rails.application.message_verifier(PURPOSE)
    end
  end
end
