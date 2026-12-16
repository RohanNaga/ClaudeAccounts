Claude Accounts 0.4.2 can keep Claude open on a Mac nobody watches, says when a seat's usage sign-in has expired, and ends a switch you click as soon as Claude opens on the seat.

## What's new

- **Keep Claude Open.** A new setting in the menu's `···`. It is opt-in and off by default. When it is on and Claude has been closed for more than a minute, because it quit or crashed, the app opens it again in the background, without taking focus. It never opens Claude while a switch runs. After 5 reopens in an hour it stops until the first of them is an hour old, and says so in the menu and in one notification. The menu shows the last reopen.
- **Sign in for usage.** A seat whose Claude Code sign-in has expired no longer shows an old percent. Its row says **Sign in for usage**, and that is the button to sign in again.
- **Not started.** A 5-hour window that hasn't started yet says "not started" in place of a reset time.
- **A switch you click ends when Claude names the seat.** It no longer waits a minute, and it no longer goes back to the old seat if Claude asks for a sign-in. It ends where Claude is and says why.

## What changes when you update from 0.4.1

- **macOS asks for Accessibility again.** Release builds are signed ad hoc, and macOS ties the permission to the signature. Click **Allow…** in the menu and turn on Claude Accounts under System Settings › Privacy & Security › Accessibility. If it already shows there as on, remove it with the minus button and click **Allow…** again.

## Known limits

Unchanged from 0.4.0; see the [0.4.0 notes](https://github.com/RohanNaga/ClaudeAccounts/blob/main/docs/release-0.4.0.md#known-limits).

Install with `brew install --cask rohannaga/tap/claudeaccounts` (or `brew upgrade --cask claudeaccounts`), or download `ClaudeAccounts-0.4.2.zip` below.
