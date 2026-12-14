# Changelog

All notable changes to Agyx are documented here. The section for each released version is shown in the Sparkle
update dialog and in the GitHub release. This project follows [Semantic Versioning](https://semver.org).

## [Unreleased]

### Added
- `agyx ps [--json]` lists the running agy sessions started by `agyx start`: supervisor pid, Herdr terminal
  (`HC_TERMINAL_ID`), account and alias, the conversation agy is on, working directory and start time. The
  conversation comes from agy's own log, the log file that agy process holds open for writing (so sessions started
  in the same second are told apart), else the conversation it was started on; a log is never matched by the time in
  its name, which may be another session's. Records of sessions that are gone are removed; ones that cannot be
  checked are left alone. `externalRestartSupported` in `--json` is false for a session started by an older agyx.
- `agyx restart ACCOUNT --terminal ID` (or `--pid PID`) switches another session from outside it, for example after
  it ran out of quota, and restarts its agy on that session's own conversation. A terminal running more than one
  agyx session, or `--pid` and `--terminal` naming different ones, is an error. The session is checked again after
  the quota check and after the switch: one that restarted agy, ended, or whose pid now belongs to another process
  is not switched for, or not signalled. When the switch took effect but the restart could not be requested, the
  error says so, with the switch's own warning. A session started by an older `agyx start` is refused before the
  switch: restart it once with this agyx first.
- `agyx restart` (from inside or outside) does nothing at all for a session whose supervisor start time cannot be
  read, as its pid could have been reused unnoticed, or whose agy is no longer running; `agyx ps` still lists it.
  From inside, an `AGYX_SUPERVISOR` whose pid now belongs to a newer process is refused the same way instead of
  switching only the account.
- A session takes one restart at a time: while one is requested or under way (until the new agy has started),
  further `agyx restart` requests for it fail instead of replacing it, and a request for an agy that has already
  exited is dropped instead of being carried out when the next one exits.
- `agyx restart --now` restarts agy right away instead of waiting for the reply; `--json` prints the result.
- `agyx restart best` picks the other account with the most quota left: highest lowest 5-hour bucket, then weekly,
  then lowest bucket, ties in `agyx ls` order. Accounts whose quota cannot be read or that are used up are never
  picked; with none left it fails and says why for each account. An alias named `best` keeps its meaning.
- `agyx ls --json`.

### Changed
- `agyx start` records the Herdr terminal, start time and conversation of every agy it starts. A restart request
  without a conversation now resumes the one agy is on (read from its log before agy is stopped) instead of
  starting a new one, and waiting for the reply watches the log agy holds open.
- `agyx restart` rejects an invalid `--delay` (more than 86400 seconds included), unknown flags and `--now` together
  with `--delay`. `next` is the other account of the session being restarted, counted from the account that session
  runs as; with several, `--terminal`, `--pid` and `--json` fail instead of listing them for the agent. An account
  whose alias is `next` or `other` is that account, with or without `--json`.

### Fixed
- Works with agy 1.5.30's unified session. While `~/.gemini/antigravity-unified-session` exists, agy reads only
  its `gemini`/`antigravity-unified` keychain item and ignored the account Agyx switched to. Switching now removes
  the unified-session marker, keychain item and token files, so agy starts as the chosen account.
- `agyx ls` and the menu bar show the account agy will really use, including "signed out" when the unified marker
  is left without its credential.
- `agyx start` puts the chosen account back before starting agy when agy has no usable sign-in (for example a
  leftover unified marker), instead of dropping into agy's sign-in page; failures only print a warning.
- The menu bar app notices the unified marker and its keychain item, and with "keep chosen account" on restores the
  chosen account when the marker is left without a credential: at launch, when the option is turned on, and on
  every check after that, retrying after 16, 32, then every 64 seconds while it fails (for example offline).
- Automatic repairs (`agyx start`, the menu bar) only act when agy's credential is confirmed missing. A credential
  that cannot be read (a keychain error, an unexpected format) is left as it is with a warning, and a sign-in or
  switch that completes while the chosen account's token is refreshed is kept instead of being overwritten, even
  a new sign-in with the account agy already used.
- A switch first makes sure the chosen account can be saved (`~/.config/agyx` is writable) and otherwise fails
  without touching agy. Once it has taken effect (the unified marker is gone), the chosen account follows it even
  if leftovers of the old unified session cannot be removed; those, and a choice that could still not be saved,
  are reported as a warning naming the account agy now starts as, instead of failing the switch.
- `agyx import` refuses a unified-session sign-in, which agyx cannot refresh, and points to
  `agyx add --hint EMAIL` instead.

## [0.1.1] - 2026-12-09

### Fixed
- Switching accounts from inside agy works with agy's terminal sandbox. Agyx adds `command(agyx)` to agy's allow
  list (`~/.gemini/antigravity-cli/settings.json`), and the skill runs agyx outside the sandbox on the first try,
  so there is no approval prompt and no misleading "no accounts yet" from a blocked config read.
- A config file agyx cannot read is reported as such instead of as an empty account list.

### Added
- `next` (or `other`) as an account: the account after the one agy uses now. "Switch to another account" now
  takes a single command.
- With more than one other account, `agyx restart next` switches nothing and lists the accounts with their quota,
  and the agent asks which one to use.
- `agyx setup-agy` adds the allow rule by hand.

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
