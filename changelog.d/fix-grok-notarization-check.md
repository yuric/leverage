### Fixed

- Grok Build installation now checks Apple notarization online with
  `codesign --check-notarization`, so an unstapled binary is accepted on Macs
  without a cached notarization ticket.
