---
name: agyx
description: Switch the Google account this agy session uses, or check how much quota each saved account has left. Use when the user asks to switch/change account (切换帐号, 换号, use account X), asks which account has quota left, or the current account is out of quota.
---

# agyx: switch agy accounts

`agyx` keeps several Google accounts for agy and can restart
this session as another account, resuming this same conversation.

Always run agyx with `BypassSandbox: true`, on the first try. It needs the macOS
keychain, `~/.config/agyx` and to signal the agy process, which the terminal sandbox
blocks (inside the sandbox it fails with "cannot read … blocked by a sandbox").
Agyx adds `command(agyx)` to agy's allow list, so this does not prompt the user.
If `agyx` is not on PATH, use `/Applications/Agyx.app/Contents/MacOS/agyx`.

## Commands

- `agyx ls`: saved accounts. `*` marks the account agy uses now. Each line shows a
  number, the email and an alias.
- `agyx usage --json`: quota left for every account. For each account: `groups[]`
  (`displayName` such as "Gemini Models" or "Claude and GPT models"), each with
  `buckets[]` holding `window` ("5h" or "weekly"), `remainingFraction` (0-1) and
  `resetTime`. A per-account `error` means it could not be checked.
- `agyx restart ACCOUNT`: switch to ACCOUNT and restart this agy session on the
  same conversation. ACCOUNT is a number, alias, email, unique email prefix, or
  `next` (the account after the current one).

## Switching

1. Pick ACCOUNT. If the user named an account, use that. For "another account" /
   "the other account" / 换个帐号 without a name, use `next` and do not list first.
   When they ask for the one with the most quota, run `agyx usage --json` and
   compare the bucket for the model group in use: the 5h window first, then weekly.
2. Run `agyx restart ACCOUNT`. With `next` and more than one other account, it
   switches nothing and prints the accounts with their quota instead: show that
   list to the user (number, email, plan and quota left), ask which one to switch
   to, and stop. Run `agyx restart ACCOUNT` with their answer in the next turn.
3. Do what its output says. When it says agy will restart, reply with one short line
   (for example "Switching to b, restarting…") and stop. Do not call any other tool
   after it: agy restarts once that reply is done, and the conversation resumes
   under the new account.
4. If the output says the session was not started through agyx, relay its
   instructions to the user: the account is switched for new sessions, and they
   resume this conversation themselves with the command it prints.

Never run `/logout` or sign in inside agy to change accounts; use agyx.
To add a new account the user runs `agyx add` themselves (it opens a browser).
