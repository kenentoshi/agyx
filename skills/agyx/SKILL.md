---
name: agyx
description: Switch the Google account this agy session uses, or check how much quota each saved account has left. Use when the user asks to switch/change account (切换帐号, 换号, use account X), asks which account has quota left, or the current account is out of quota.
---

# agyx: switch agy accounts

`agyx` keeps several Google accounts for agy and can restart
this session as another account, resuming this same conversation.

If `agyx` is not on PATH, use `/Applications/Agyx.app/Contents/MacOS/agyx`.

## Commands

- `agyx ls`: saved accounts. `*` marks the account agy uses now. Each line shows a
  number, the email and an alias.
- `agyx usage --json`: quota left for every account. For each account: `groups[]`
  (`displayName` such as "Gemini Models" or "Claude and GPT models"), each with
  `buckets[]` holding `window` ("5h" or "weekly"), `remainingFraction` (0-1) and
  `resetTime`. A per-account `error` means it could not be checked.
- `agyx restart ACCOUNT`: switch to ACCOUNT and restart this agy session on the
  same conversation. ACCOUNT is a number, alias, email or unique email prefix.

## Switching

1. If the user did not name an account clearly, run `agyx ls` (and `agyx usage --json`
   when they ask for the one with the most quota) and pick. For "most quota", compare
   the bucket for the model group in use: the 5h window first, then weekly.
2. Run `agyx restart ACCOUNT`.
3. Do what its output says. When it says agy will restart, reply with one short line
   (for example "Switching to b, restarting…") and stop. Do not call any other tool
   after it: agy restarts once that reply is done, and the conversation resumes
   under the new account.
4. If the output says the session was not started through agyx, relay its
   instructions to the user: the account is switched for new sessions, and they
   resume this conversation themselves with the command it prints.

Never run `/logout` or sign in inside agy to change accounts; use agyx.
To add a new account the user runs `agyx add` themselves (it opens a browser).
