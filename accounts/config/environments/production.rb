Rails.application.configure do
  # The worker and release tasks can boot before receiving any S3 configuration.
  config.active_storage.service = ENV["ACCOUNTS_PROFILE_IMAGES_BUCKET"].present? ? :profile_images : :unconfigured
  config.active_job.queue_adapter = :inline
  config.enable_reloading = false
  config.eager_load = true
  config.consider_all_requests_local = false
  config.force_ssl = true
  health_check = ->(request) { request.path == "/up" }
  config.host_authorization = { exclude: health_check }
  config.ssl_options = { redirect: { exclude: health_check } }
  config.hosts << "accounts.ageoflever.com"
  config.action_mailer.default_url_options = { host: "accounts.ageoflever.com", protocol: "https" }
  if ENV.fetch("ACCOUNTS_MAIL_TRANSPORT", "smtp") == "ses_v2"
    config.action_mailer.delivery_method = :ses_v2
    config.action_mailer.ses_v2_settings = {
      region: ENV.fetch("AWS_REGION"), http_open_timeout: 5, http_read_timeout: 10, retry_limit: 0,
      configuration_set_name: ENV["ACCOUNTS_MAIL_CONFIGURATION_SET"]
    }.compact
  else
    config.action_mailer.delivery_method = :smtp
    config.action_mailer.smtp_settings = {
      address: ENV.fetch("SMTP_ADDRESS"), port: Integer(ENV.fetch("SMTP_PORT", "587")),
      domain: "accounts.ageoflever.com", user_name: ENV.fetch("SMTP_USERNAME"),
      password: ENV.fetch("SMTP_PASSWORD"), authentication: :plain, enable_starttls: true,
      openssl_verify_mode: "peer", open_timeout: 5, read_timeout: 10
    }
  end
  config.secret_key_base = ENV.fetch("SECRET_KEY_BASE")
  config.logger = ActiveSupport::TaggedLogging.logger($stdout)
  config.log_level = :info
  config.active_record.dump_schema_after_migration = false
end
