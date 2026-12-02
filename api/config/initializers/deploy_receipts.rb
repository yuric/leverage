# Hosted apps: without the hosting service's receipt public keys in
# LEVERAGE_HOSTING_KEYS the server accepts no deploy receipt (FR-178). Say
# so when the server starts rather than only when a deploy fails.
Rails.application.config.after_initialize do
  Leverage::DeployReceipts.warn_if_unconfigured(Rails.logger) if defined?(Rails::Server)
end
