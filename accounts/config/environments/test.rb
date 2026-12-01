Rails.application.configure do
  config.active_storage.service = :test
  config.active_job.queue_adapter = :test
  config.enable_reloading = false
  config.eager_load = ENV["CI"].present?
  config.action_mailer.delivery_method = :test
  config.action_mailer.default_url_options = { host: "accounts.example.test", protocol: "https" }
  config.action_controller.allow_forgery_protection = true
  config.action_dispatch.show_exceptions = :rescuable
  config.active_support.deprecation = :stderr
end
