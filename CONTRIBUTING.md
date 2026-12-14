# Contributing to AgentSubSystem

Follow the [code and interface conventions](docs/Coding-style.md). Include a regression test for the behavior you change.

## Windows UI changes

Use **Home → Restrictions** as the reference for new settings. Follow the [layout and interaction guidelines](docs/Coding-style.md#windows-interface) and reuse the shared controls. Check the [rendered layout](docs/Verification.md#interface-checks) at small window sizes and across display scales.

## Before submitting

Run the [offline checks](docs/Verification.md#offline-checks). Describe what changed, how you verified it and any checks that still need a Windows or WSL environment. Use example data in screenshots and test fixtures.
