# Reminders from Mull (nudges)

2026-11-29. Bharat asked for timed reminders ("someone signs up but doesn't add their friends or hasn't made a group") that are not annoying, follow the rules legally, and fall back to email for people without notifications. He said "fix as much as you can", so the calls below are Claude's unless marked.

## Why
Usage data on 2026-11-29: 31 people made a group, only 5 groups have a second person on Mull, 14 groups are just their creator. People stall after signing up, and nothing brings them back: every notification Mull sent was caused by another person's action.

## What goes out
One per person per day at most, at 19:00 IST (pg_cron `mull-nudges`), highest first:

| # | kind | when | to |
|---|------|------|----|
| 1 | rent_due | a non-paused, non-auto schedule's `next_due` is today or up to 3 days past | its payer if on Mull, else its creator; once per due date |
| 2 | owed_idle | your balance in a group ≥ ₹200 and nothing new in it for 10 days | you; not again for that group within 30 days |
| 3 | friends_not_joined | you made a group 24h+ ago with seats, none of them on Mull | once ever |
| 4 | group_empty | you made a group 24h+ ago and it is only you (and you have no group with others) | once ever |
| 5 | first_expense | a group with 2+ seats, 48h+ old, nothing ever logged, and you've logged nothing | once ever |
| 6 | no_group | signed up 24h+ ago, in no group | once ever |

Getting-started nudges (3–6) only go out in the first 21 days, three days apart, three in all, and never to someone active in the last 20 hours (a push-token refresh on launch, or anything they wrote).

## Rules this follows
- **App Store 4.5.4:** nudges are about the person's own groups and money, never offers or features, and there is an in-app opt-out (You → Reminders from Mull, `profiles.nudges`).
- **Email (Gmail/Yahoo sender rules, DPDP Act purpose limits):** only to account holders for their own account, one-click unsubscribe (RFC 8058) plus a footer link, `email_optouts` honoured instantly and shared with invite emails; sign-in codes unaffected.
- **Privacy policy** (site-v3/privacy.html, "Emails and reminders") says what is sent, how often, how to stop it, and that send logs are kept a year (pg_cron `mull-prune-mail-logs`).

## How
- `migrations/20261129110000_nudges.sql`: `run_nudges(at)` picks and records (`nudges_sent`, unique per user+ref). Push = an insert into `notices` with kind `nudge` and no actor, so the existing push trigger delivers it and it lands in the inbox. No push token → `nudge-email` function via pg_net.
- `member_balance(seat)` mirrors `Group.balances` in the app.
- Tests: `supabase/tests/nudges.mjs` (29 checks).

## Approaches considered
- **Server-side scheduled job (chosen):** one place for the rules, works for email, testable in PGlite, and the push pipeline already exists.
- **On-device local notifications:** no email fallback, can't see whether friends joined, and each phone would need the rules.
- **A third-party engagement tool (OneSignal, Customer.io):** another processor in the privacy policy, and costs money.

## Left open
- A tap opens the inbox, as every push does today; deep-linking a nudge to its group is a later improvement.
- Android posts nudges on the existing `notices` channel; a separate channel would let people mute nudges in Android Settings.
