# A signed-out visit to a private app, carried by the sign-in page's own form
# (FR-182): the app's host, the path to return to and a five-minute expiry,
# signed so a visitor cannot change them and kept per page, so another tab's
# visit cannot replace them.
module GateVisit
  WAIT = 5.minutes
  PURPOSE = :gate_visit

  class << self
    def sign(host, path)
      verifier.generate({ "host" => host, "return" => path }, purpose: PURPOSE, expires_in: WAIT)
    end

    # { "host", "return" } for a token that is genuine, unexpired and still names
    # an app host and a safe path; nil for anything else.
    def read(token)
      return unless token.is_a?(String)

      data = verifier.verified(token, purpose: PURPOSE)
      return unless data.is_a?(Hash)

      host = Hosting.app_host(data["host"])
      path = Hosting.return_path(data["return"])
      { "host" => host, "return" => path } if host
    end

    private

    def verifier
      Rails.application.message_verifier(:gate_visit)
    end
  end
end
