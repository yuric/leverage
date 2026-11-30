Rails.application.configure do
  config.enable_reloading = false
  config.eager_load = true
  config.consider_all_requests_local = false
  config.force_ssl = true
  config.hosts << "accounts.ageoflever.com"
  config.action_mailer.default_url_options = { host: "accounts.ageoflever.com", protocol: "https" }
  config.action_mailer.delivery_method = :smtp
  config.action_mailer.smtp_settings = {
    address: ENV.fetch("SMTP_ADDRESS"), port: Integer(ENV.fetch("SMTP_PORT", "587")),
    domain: "accounts.ageoflever.com", user_name: ENV.fetch("SMTP_USERNAME"),
    password: ENV.fetch("SMTP_PASSWORD"), authentication: :plain, enable_starttls: true,
    openssl_verify_mode: "peer", open_timeout: 5, read_timeout: 10
  }
  config.secret_key_base = ENV.fetch("SECRET_KEY_BASE")
  config.logger = ActiveSupport::TaggedLogging.logger($stdout)
  config.log_level = :info
  config.active_record.dump_schema_after_migration = false
end
