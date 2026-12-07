### Security

- A run's transcript no longer keeps credentials a tool printed or passed:
  Leverage tokens, JWTs, Google access tokens, provider, GitHub, npm and
  AWS key id tokens, bearer values, URL passwords, the values of
  secret-named keys such as `password`, `refresh_token` or `apiKey`, and
  private key blocks, including one whose end is missing. They are
  removed in JSON-escaped text and after terminal colour codes too, and
  a long or unusual text is redacted in bounded time (FR-200).
