### Security

- The hosting router answers a hosted web app's `/events` path itself,
  where the app receives the hosting service's own events. A web app's
  own route at `/events`, `/events/` or `/events.<anything>` is no longer
  reachable.
- The hosting router takes a path only if it starts with `/` and is made
  of ASCII letters, digits, `-._~/@:+,=!$&'()*` and percent-escapes of
  other bytes, with no `.` or `..` segment and no doubled slash. Every
  other path gets `400`: a percent-escape of a letter, a digit, `-`, `.`,
  `_`, `~`, a slash, a backslash or a control character, a `;` or a
  backslash written as itself, and a `%` without two hex digits. Addresses
  with spaces or accented letters, which a browser escapes, open as
  before; the query string is not affected.
- A private hosted app takes requests other than `GET`, `HEAD` or
  `OPTIONS` only from its own origin, judged by `Sec-Fetch-Site` or,
  without it, `Origin`. Other requests get `403` before the gate.
