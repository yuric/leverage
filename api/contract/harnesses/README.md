# Harness descriptors

This folder holds one harness descriptor per harness, `<harness>.json`:
what carries out the work on a credential, the logins it accepts, what
work it can do and, for a command-line tool, the tool itself.

How to write one, and every other file a new harness touches, is in the
guide [Adding a provider or a harness](../providers/README.md). The schema
is [`meta/harnesses.schema.json`](../meta/harnesses.schema.json).
