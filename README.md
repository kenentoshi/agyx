# Agyx

Switch the Google account the Antigravity CLI (`agy`) signs in with, see every account's quota, and let an agy session switch itself to another account.

<p align="center"><img src="assets/screenshot.png" width="452" alt="Agyx menu bar panel with two accounts and their quota"></p>

Three parts, one Swift package:

- **Agyx.app**: menu bar app. Lists accounts with quota bars, switches with a click, adds accounts, and keeps agy on the chosen account.
- **`agyx` CLI**: the same from a terminal, plus a supervisor that can restart agy as another account on the same conversation.
- **agy skill** (`skills/agyx`): lets you tell agy "switch to account b" inside a session.

## Features

- **Quota for every account at a glance.** Gemini and Claude/GPT, weekly and 5-hour windows, with the time until each one resets. The menu bar shows the lowest remaining quota of the account in use, in red below 20%.
- **One-click switching.** Click an account (or `agyx use b`) and new agy sessions start as it. The plan (Ultra, Pro, Free) and the account in use are marked on each card.
- **Stays on the account you chose.** Every running agy session writes its own account back to the keychain about once an hour; Agyx puts the chosen one back right away. Turn this off from the `⋯` menu.
- **Switch from inside a session.** Start agy with `agyx start`, then tell the agent "switch to account b": it switches, waits for the reply to finish, and restarts agy on the same conversation.
- **Picks up accounts you already use.** An account agy signs in with that Agyx does not know yet is saved automatically, without signing in again.
- **Sign in with any browser.** Adding an account opens the default browser; copy the link to use another one, or cancel a sign-in you abandoned. `agyx add --no-browser` only prints the link.
- **Private by default.** Email addresses are masked (`99*****71@gmail.com`) everywhere in the app, and tokens stay in the macOS keychain.
- **Shareable.** Copy as Image puts a clean picture of the panel on the clipboard, light or dark.
- **Native and small.** Swift and AppKit, Liquid Glass on macOS 26, a few MB, no Electron. Updates itself with Sparkle.

## Why

agy keeps one credential in the macOS keychain (service `gemini`, account `antigravity`). Every running agy writes its refreshed token back there about once an hour, so a new session starts as whichever account refreshed last. Agyx keeps one refresh token per account (keychain service `agyx`) and writes the chosen one into agy's item. The menu bar app watches that item and puts the chosen account back when another session overwrites it. When an account Agyx does not know appears there, the app saves it; if it got there by a new sign-in inside agy, it also becomes the chosen account.

## CLI

```
agyx add [--alias NAME] [--hint EMAIL] [--no-browser]
                               sign in a Google account in the browser and save it
                               (--no-browser: only print the link, open it in any browser)
agyx import [--alias NAME]     save the account agy is signed in with right now
agyx ls                        list saved accounts (* = agy's current account)
agyx usage [ACCOUNT…] [--json] quota left for every account
agyx use ACCOUNT               make ACCOUNT agy's account for the next launch
agyx ACCOUNT [AGY ARGS]        switch and start agy (supervised)
agyx start [AGY ARGS]          start agy as the current account (supervised)
agyx restart ACCOUNT           inside a supervised agy session: switch and restart on the same conversation
agyx alias ACCOUNT NAME        set a short name
agyx rm ACCOUNT                forget an account
```

`ACCOUNT` is a number from `agyx ls`, an alias, an email, or a unique prefix.

### Switching inside a session

Start agy through agyx so it can be restarted: `agyx start …`, or `alias agy='agyx start'` in your shell. agyx then runs agy as a child process in the same terminal and sets `AGYX_SUPERVISOR`. When the agent runs `agyx restart b` (the skill tells it how), agyx switches the account, waits for the agent to finish its reply (it watches agy's log for the finished model response), stops agy, and starts it again with `--conversation=<id>` from `ANTIGRAVITY_CONVERSATION_ID`.

## Install

```
brew install --cask owo-network/brew/agyx
```

or download `Agyx-<version>.dmg` from [Releases](https://github.com/missuo/agyx/releases). The Homebrew cask also links the `agyx` CLI; with the DMG, link it yourself:

```
ln -s /Applications/Agyx.app/Contents/MacOS/agyx ~/.local/bin/agyx
```

On launch the app links the agy skill into `~/.gemini/config/skills/agyx` (if agy is set up and the skill is not there yet).

Agyx updates itself with Sparkle: it checks daily, downloads in the background, and installs and relaunches as soon as the panel is closed. Check by hand from the `⋯` menu.

### From source

```
./scripts/install.sh
```

Builds with the Xcode toolchain (`xcrun swift`), signs with the MOE AI LLC Developer ID, installs `/Applications/Agyx.app`, links `~/.local/bin/agyx` to the CLI inside it and `~/.gemini/config/skills/agyx` to `skills/agyx` in the checkout.

### Releasing

Add a section to `CHANGELOG.md`, then push a tag `v<version>`. The release workflow builds a universal app, signs and notarizes it, publishes the zip, DMG and Sparkle `appcast.xml` to the GitHub release, and installed copies pick it up.

## Notes

- Keychain access goes through `/usr/bin/security`, as agy's go-keyring does, so neither side ever triggers a keychain prompt.
- agy's OAuth client ID and secret are read from the installed agy binary at runtime (not stored in this repo) and cached in the keychain.
- Quota comes from `retrieveUserQuotaSummary`, the same call `agy usage` makes.
- Prefer `agyx add` over `import`: an imported account shares agy's refresh token, so signing out inside agy may invalidate it. Avoid `/logout` inside agy.
