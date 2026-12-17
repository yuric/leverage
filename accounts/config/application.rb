require_relative "boot"
require "rails"
require "active_record/railtie"
require "action_controller/railtie"
require "action_view/railtie"
require "action_mailer/railtie"
require "active_job/railtie"
require "active_storage/engine"
require "rails/test_unit/railtie"

Bundler.require(*Rails.groups)

module LeverageAccounts
  class Application < Rails::Application
    config.load_defaults 8.1
    config.active_storage.draw_routes = false
    config.active_storage.variant_processor = :disabled
    config.active_storage.track_variants = false
    config.active_storage.analyzers = []
    config.active_storage.previewers = []
    # gate is the sign-in page's visit: signed, not encrypted, and it names the
    # app and its path. Rails filters it from request and redirect logs alike.
    # host and return are the same visit in the clear (the app's address and
    # its path with the query), and first_name and last_name are account
    # holders' names, so none of them is written to the logs either. admin is
    # the admin page's mark, signed like gate, so it names the host as well.
    config.filter_parameters +=%i[password token grant email_address typed_email authorization confirmation image] + [/\Aq\z/, /\Asession\z/, /\Acode\z/, /\Agate\z/, /\Areturn\z/, /\Ahost\z/, /\Afirst_name\z/, /\Alast_name\z/, /\Aadmin\z/]
    # The bound interaction batch is filtered even at SQL debug level.
    config.filter_parameters << /\Amac_interaction_events\z/
    # The redirect to a private app's gate names the app's host, which no query filter reaches.
    config.filter_redirect << "/.leverage/gate"
    config.action_mailer.logger = nil
    config.action_mailer.raise_delivery_errors = true
    config.action_dispatch.default_headers.merge!(
      "Referrer-Policy" => "same-origin",
      "Content-Security-Policy" => "default-src 'none'; style-src 'self'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'"
    )
    config.session_store :cookie_store, key: Rails.env.production? ? "__Host-leverage_browser" : "_leverage_browser",
      secure: Rails.env.production?, httponly: true, same_site: :lax
    config.active_record.belongs_to_required_by_default = true
    config.action_controller.action_on_unpermitted_parameters = false
  end
end
