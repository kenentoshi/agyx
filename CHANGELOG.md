# Changelog

All notable changes to Agyx are documented here. The section for each released version is shown in the Sparkle
update dialog and in the GitHub release. This project follows [Semantic Versioning](https://semver.org).

## [0.1.0] - 2026-12-09

### Added
- Menu bar app showing the quota of every saved agy account (Gemini and Claude/GPT, weekly and 5-hour windows),
  with one-click switching of the account new agy sessions start as.
- `agyx` CLI: `add`, `import`, `ls`, `usage`, `use`, `start`, `restart`, `alias`, `rm`.
- agy skill: ask the agent to switch accounts and the session restarts as the other account on the same
  conversation (when agy was started through `agyx start`).
- Sign-in links can be copied to open in any browser, and a pending sign-in can be cancelled.
- Email addresses are masked in the app by default; Copy as Image for sharing the panel.
- Automatic updates through Sparkle.
