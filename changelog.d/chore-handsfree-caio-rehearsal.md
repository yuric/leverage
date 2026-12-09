### Changed

- Automated the CAIO release rehearsal launch by verifying code signatures,
  Apple notarization, and Gatekeeper execution assessment on the quarantined
  app bundle, then clearing `com.apple.quarantine` before launching so future
  deployments no longer wait for a manual Gatekeeper Open click.
