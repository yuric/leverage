# The account service's side of Hosted apps (FR-182 to FR-186, ADR 0030):
# its configuration, read from the environment as Billing's is. Without the
# admin function URL the admin page shows no apps and Lock, Unlock and
# teardown requests wait in the database; without the apps account no call
# from the hosting service is accepted.
module Hosting
  APP_ID = /\A[a-z2-7]{12}\z/
  # The hosted account ID: the user's UUID, in lower case (hosting-api.md,
  # Conventions).
  ACCOUNT_ID = /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/
  # One DNS label under the apps domain (hosting-api.md, "Find an app by host").
  LABEL = /\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z/

  # The hosting service, or STS, could not be asked; the caller may retry.
  class Unavailable < StandardError; end

  class << self
    # https://<id>.lambda-url.us-east-1.on.aws, the admin function URL.
    def admin_url = ENV["HOSTING_ADMIN_URL"].presence
    # The apps account whose roles call the account service.
    def aws_account_id = ENV["HOSTING_AWS_ACCOUNT_ID"].presence
    def apps_domain = ENV["HOSTING_APPS_DOMAIN"].presence&.downcase
    def abuse_address = ENV["HOSTING_ABUSE_ADDRESS"].presence
    # Whether the admin page offers Rename (FR-206). Off unless the
    # environment says "true", so nothing shows until the owner turns
    # renaming on here and at the hosting service (RENAMES_ENABLED).
    def renames_enabled? = ENV["HOSTING_RENAMES_ENABLED"] == "true"

    # The role each route of hosting-api.md answers: the hosting service's
    # own role for the session check and the limit, the router's for the
    # gate code.
    def role_name(route)
      case route
      when :hosting then ENV["HOSTING_ROLE_NAME"].presence || "leverage-hosting"
      when :router then ENV["HOSTING_ROUTER_ROLE_NAME"].presence || "leverage-hosting-router"
      else raise ArgumentError, "unknown route #{route.inspect}"
      end
    end

    # An app's whole host name, in lower case, or nil for anything that is
    # not one label under the apps domain.
    def app_host(value)
      return unless value.is_a?(String) && apps_domain && value.bytesize <= 253

      host = value.downcase
      label = host.delete_suffix(".#{apps_domain}")
      host if label != host && LABEL.match?(label)
    end

    # The path an app visit returns to: one leading slash and nothing a
    # browser reads as another host; anything else becomes "/".
    def return_path(value)
      return "/" unless value.is_a?(String) && value.bytesize <= 2048 && value.start_with?("/")
      return "/" if value.match?(%r{\A/[/\\]}) || value.match?(/[[:cntrl:]]/)

      value
    end
  end
end
