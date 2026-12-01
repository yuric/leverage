# Harness translations

This folder will hold one translation per command-line harness,
`<Harness>/<Harness>Translation.swift`: its command line, its reading of
the tool's output, and its limit and sign-out rules (ADR 0022, PRD FR-068).

It holds no code yet. Today a harness's command line and output reading
are in `../<Name>Driver.swift` and its rules in
`mac/Sources/LeverageKit/Detection/`. Before adding or changing one, read
the guide [Adding a provider or a harness](../../../../api/contract/providers/README.md).
