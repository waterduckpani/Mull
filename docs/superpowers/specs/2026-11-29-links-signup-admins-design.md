# Links and QR codes, email-last signup, admin succession (2026-11-29)

## Why
- Adding anyone needed their email typed in: the slowest, most annoying step in starting a group.
- Signup asked for an email before anything else, which is where people dropped off.
- Deleting an account stranded its groups: the admin role stayed on a seat nobody held.

## What was decided (Bharat)
- **Links + QR, no usernames.** A link covers "we're chatting" and a QR code covers "we're together".
  Usernames only help someone you can neither message nor stand next to. Revisit (`mullapp.in/@name`)
  only if people ask.
- **Personal link** → one tap on Add and you are friends straight away. Sharing the link is the
  consent; the tap on the other end is the other half. Resettable.
- **Group link** → join the group and become friends with whoever shared it (not everyone).
  Any member can share; admins can turn links off or reset them all.
- **Existing seats:** someone opening a group link may take a waiting "not on Mull" seat (or the seat
  they left) **themselves**, history included. No admin approval (Bharat's call over the recommendation).
  This is also how someone who deleted their account and came back gets back into their groups:
  deletion still wipes the email (erasure is the point), so it is never automatic.
- **Admin succession:** when a group has no admin on Mull, the member who has been in it longest
  becomes admin (predictable, rather than random).
- **Signup order:** welcome → name → UPI → email → code → "better with people". "Sign in" and a
  signed-out return go straight to email → code. An existing account's name wins; a typed UPI only
  fills an account that has none.

## How it is built
- `supabase/migrations/20261129130000_admin_succession.sql`: `ensure_live_admin()` + after trigger on
  `members` (user_id/role change, delete), `guard_member_role` and `leave_group` count only linked
  admins, backfill. Tests: `supabase/tests/admins.mjs`.
- `supabase/migrations/20261129140000_invite_links.sql`: `invite_links` (code, owner, group?),
  `group_links_off`, `invite_lookups` (60/day/user), `seat_passes` (one-time pass for a link join past
  `guard_seat_insert`). RPCs: `my_invite_link`, `reset_my_invite_link`, `group_invite_link`,
  `set_group_links`, `reset_group_links`, `open_invite_link`, `accept_invite_link`. Notice kind
  `friend_added`. Tests: `supabase/tests/links.mjs`.
- Links are `https://www.mullapp.in/i/<10 chars>`: iOS universal links (Associated Domains,
  `site-v3/.well-known/apple-app-site-association`), Android App Links (`assetlinks.json`),
  read by `app_links`; Flutter's own deep linking is off. Not installed → `site-v3/invite.html`
  (Vercel rewrite) says get the app, then tap the link again. The app keeps a link that arrives
  mid-signup and shows it once signup ends.
- No in-app scanner: the phone camera opens the link.
- App: `lib/data/remote/invite_links.dart`, `lib/screens/link_sheets.dart` (my link, group link,
  receiving sheet). "Add a friend" opens your link first; email is one tap further. Pasting a Mull
  link into the email field opens it.

## Not done / later
- Dynamic WhatsApp preview with the inviter's name (needs a server-rendered page; the card is generic).
- Carrying a link through a fresh install automatically (the App Store drops it; the page asks for a re-tap).
