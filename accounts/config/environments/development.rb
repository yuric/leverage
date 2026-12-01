Rails.application.configure do
  config.active_storage.service = :local
  config.active_job.queue_adapter = :inline
  config.enable_reloading = true
  config.eager_load = false
  config.consider_all_requests_local = true
  config.action_mailer.delivery_method = :file
  config.action_mailer.file_settings = { location: Rails.root.join("tmp/mail") }
  config.action_mailer.default_url_options = { host: "localhost", port: 3100, protocol: "http" }
end
