# Poker nights: design

2026-11-29. Status: approved by Bharat 2026-11-29.

## Why

Bharat's friends play home poker with real chips and asked for it in Mull. Today
someone keeps the bank in Notes or in their head, the count at the end takes ages,
and a dropped or miscounted chip turns into an argument. Mull is already where
these people settle up. Poker brings a weekly group into the app, and every game
is a fresh reason to open it. It also gives Mull a story competitors can't tell:
your poker losses net off against your flat debts automatically.

Mull never stands in for chips. Chips run the game. Mull is the banker's notebook:
money in, chips counted out, who pays whom.

## Goals

- A poker group: the same friends, game after game.
- Live game: log buy-ins and rebuys in one tap, from anyone's phone.
- End of game: count each stack (as a total, or by chip colour) and see a chip
  check that catches any gap before anyone pays.
- Results go into the group ledger, so settle-up, UPI, reminders and auto
  net-off across groups all work as they do today.
- Works offline (basements) and with people who aren't on Mull.

## Non-goals (v1)

- Chips inside the app, online play, card dealing, odds, timers, blinds.
- Photo chip counting.
- Tournaments, rake, tips, side bets.
- A banker who holds the cash. Buy-ins go on a tab (decided).
- Games inside ordinary groups, or turning poker on for an existing group.

## Anti-goals

- Anything that makes Mull look like a gambling app: no "bet", "wager",
  "casino", chip-stack art or gold. Copy says "game", "buy-in", "stack",
  "count". Mull never touches money.
- A game posting debts that don't add up. The chip check exists so this can't
  happen silently.
- Slowing the table down. During play the phone is touched only to log a buy-in.

## Approaches

### Where poker lives

| | Approach | Trade-off |
|---|---|---|
| **A (picked)** | **A poker group:** an ordinary group with poker settings. Its games post results into its own ledger. | Reuses members, invite links and QR, "not on Mull" seats, settle-up, UPI, sync, notices and netting. Needs one new screen family (game, count). |
| B | A separate Poker section with its own players, ledger and settle-up. | Duplicates settle-up and sync, and poker debts never net against anything else, which loses the main selling point. |
| C | Games inside any group. | Clutters every flat's and trip's + and tabs for a feature most groups never use. The data model is the same as A (a game belongs to a group), so this can be switched on later. |

### How results get into the ledger

| | Approach | Trade-off |
|---|---|---|
| **A (picked)** | **One Expense per winner:** payer = the winner, shares = what each loser pays them, tagged with `gameId`. | Every balance path already reads expenses: `Group.balances`, `pairBalance`, standings, auto net-off, settle-up, the server's `member_balance` (reminders), and the leave and remove-seat rules. None of them change. Older app versions see ordinary expenses, which degrades well. The ledger has to render these rows differently and block editing them. |
| B | A new "game result" row type. | A second source of balance for every one of those paths, in Dart and in SQL. More code, and more ways for the two to disagree. |

### Who pays whom

A pot isn't pairwise: losers owe the table, not a person. Something has to pair them up.

| | Approach | Trade-off |
|---|---|---|
| **A (picked)** | **Pair losers with winners in the fewest payments.** | What poker players expect, and at most (players − 1) payments. It is the "debt moving" Bharat removed in September, but the reason for removing it doesn't apply here: everyone sat at the same table and agreed to share the pot, so nobody is surprised to pay a winner. It runs only inside one finished game and never touches other ledgers. |
| B | The host is the bank: losers pay the host, the host pays winners. | Every debt stays between two people, but the host makes and receives most of the payments and briefly holds everyone's money. |

## Words used in this doc and on screen

- **Game:** one night's play in a poker group. It is *live* until finished.
- **Player:** a group seat that has bought in to a game.
- **Buy-in:** money a player puts in for chips. A rebuy is just another buy-in.
- **Cash-out:** the chips a player holds when they stop (at the end, or when
  leaving early), as counted.
- **Chip rate:** ₹ per buy-in and chips per buy-in, e.g. ₹500 → 500 chips.
- **Chip set:** the group's chip colours and what each is worth, in chips.
- **Gap:** chips counted minus chips bought. It should be zero.

## Data model

### Group

- New nullable `poker` jsonb column on `groups`. **Non-null means this is a
  poker group.** The server `kind` stays `group`, so older builds see a normal
  group whose game results look like ordinary expenses. (Adding a new `GroupKind`
  value risks older builds failing to parse it.)
- `PokerSettings { buyIn: int ₹ (default 500), chipsPerBuyIn: int (default 500), chips: [{colour: key, value: int chips}] }`.
  The colour keys come from a fixed list (white, red, blue, green, black,
  yellow, purple, orange) and draw as a small dot. Chips are the one place colour
  appears in Mull, because the colour is the chip's real-world label.
- Add it to `groupPrint`, only when set (the same rule receipts follow, so existing
  groups keep their acked print).

### New rows (three tables, synced like expenses)

`poker_games`
- `id`, `group_id`, `name` (default "Poker · Fri 28 Nov"), `started_at`,
  `ended_at` (null = live), `buy_in`, `chips_per_buy_in`, `chip_set` jsonb.
  The rate and chip set are copied from the group when the game starts, so
  changing the group's settings later never rewrites old games.
- `gap_split` int (chips spread across players when finishing with a gap; 0 normally).
- `started_by` (member id).

`poker_buyins`
- `id`, `game_id`, `member_id`, `amount` (₹), `at`, `logged_by`.
- Each buy-in is its own row, so phones logging at the same moment never conflict.
  Removing one is a tombstone.

`poker_cashouts`
- `id = stableId('<gameId>|<memberId>')`, so two phones counting the same
  player write the same row (the same trick schedule occurrences use). Last
  write wins.
- `game_id`, `member_id`, `chips` int, `breakdown` jsonb (colour → count) or
  null, `at`, `logged_by`.

`expenses`: new nullable `game_id`, included in `syncPrint` only when set.

### Sync and server

- `Group.printed` gains `pg:`, `pb:` and `pc:` keys, `TombstoneKind` gains game
  and buy-in, and `hasPendingChanges` covers them. Follow the existing expense
  path in `GroupsSync` (push of dirty rows, pull merge that refills held objects
  in place, tombstones in batches).
- Server: RLS the same as expenses (group members), revision bump triggers so
  realtime pulls fire, deletes via the same tombstone pattern. Test the
  migration in the PGlite harness. Timestamps must come after `20261129140000`.
- More than one live game per group is allowed (two tables are real). No unique
  constraint, so a second phone starting a game offline never has a statement
  refused.

## The maths

All in `lib/data/poker.dart`, pure functions, unit tested.

1. **Per player:** `boughtRupees = Σ buy-in amounts`.
   `cashOutValue = chips × buyIn / chipsPerBuyIn` (exact, as a fraction).
2. **Chip check:** `gapValue = Σ cashOutValue − Σ boughtRupees`. On screen as chips
   and ₹: "200 chips missing (₹200)". Zero shows "Chips add up ✓".
3. **Finishing needs** a cash-out for every player (0 allowed: a "Busted"
   button) and either a zero gap, or the gap split:
   - **Split the gap** spreads it equally across the players. Missing chips
     add an equal share to everyone's cash-out, extra chips take one off, so
     nobody is singled out for chips no one can account for. Recorded on the game
     and shown on its result ("200 chips short, split 5 ways").
4. **To rupees:** round each cash-out to whole rupees by largest remainder, so
   `Σ cashOutRupees == Σ boughtRupees` exactly. Ties go to the earlier seat in
   member order, so it is deterministic.
5. **Result:** `net = cashOutRupees − boughtRupees` per player. Σ net = 0 by
   construction (assert it).
6. **Pairing:** losers by loss descending, winners by win descending (ties by
   name, then id). Two pointers: the biggest loser pays the biggest winner the
   smaller of the two, then move on. At most (players − 1) payments.
7. **Posting:** one Expense per winner. Payer = winner, `shares = {loser: amount}`,
   amount = their total, description = the game name, date = the game's day,
   `method = exact`, `gameId` set. If nobody won (everyone broke even), nothing
   is posted and the game is still recorded.

## Lifecycle

- **Start:** the group's + when no game is live. Step 1: who's playing (every
  seated member ticked). Step 2: buy-in and chip rate, prefilled from the group.
  **Start** logs one buy-in for every ticked player, because that is what
  happens at the table.
- **Live:** buy-ins come from any phone in the group. Players can be added
  mid-game (an existing seat, or a new name, which adds a "not on Mull" seat to
  the group, as the members screen does).
- **Leaving early:** cash a player out from their row, which counts their stack
  now. If they buy in again later, their cash-out is cleared and their row
  comes back.
- **Count:** "Count chips" starts the stepped flow (Count → Results → Finish).
- **Finish:** any player on Mull can finish (the host often leaves first). This
  writes `ended_at` and the result expenses, and sends one notice per player.
- **Reopen:** the starter or an admin. Tombstones the result expenses and goes
  back to counting. Payments already made are left alone: they are separate
  pairwise rows, and the balances simply reflect them.
- **Delete:** the starter or an admin. Removes the game, its buy-ins, its
  cash-outs and its expenses.
- Result expenses can't be edited from the ledger: tapping one opens the game.

## Screens

Poker group bar: **Overview · Ledger · + · Games · People** (Games takes
Recurring's slot; poker groups have no recurring).

- **Overview:** a live game shows a big card ("Game on · 2h 10m · ₹6,500 in ·
  7 playing" → opens it). Otherwise: Start a game, the last game's result, and
  your settle-up rows, as in any group.
- **Live game screen:** one row per player with name, "2 buy-ins · ₹1,000" and
  a trailing **+** that logs a rebuy at the default amount, with an undo toast.
  Tap a row for that player's buy-ins (remove one, log a custom amount, cash out).
  "Add player" at the bottom, then **Count chips**.
- **The + while a game is live** = log a buy-in: pick a face, the amount is
  prefilled, Log.
- **Count step:** the chip check sits at the top and updates live. Each player
  has a single number field, or steppers per colour if the game has a chip set
  ("4 × red 100, 7 × blue 25" = 575). If you're a player on Mull, your own
  row comes first: "Your stack". Counts entered on other phones appear as they
  sync.
- **Results step:** gap handling if needed, each player's up/down in ₹,
  then the payments ("Rohan pays Kabir ₹400"). **Finish**.
- **Ledger:** a game's result expenses show as one row: "Poker · Fri 28 Nov ·
  you're down ₹400". Payments show as today.
- **Games tab:** all-time table (net per player, games played), then past games,
  newest first. Tap → the finished game's buy-ins, counts and payments.
- **Group settings:** a Chips section for rate and colours. Defaults work with no
  setup: ₹500 → 500 chips, no colours, count by total.

### Getting a poker group (Bharat, 2026-11-29)

Poker is a special mode, chosen once when the group is made. Only poker groups
have any poker UI. Ordinary groups look and behave exactly as they do today.

- **Create flow, name step:** the preset chips under the name field (Flat,
  Dinner, Weekend, Trip) are **removed**. In their place is a single **Poker
  group** toggle row ("Buy-ins, chip counts and who pays whom"). On means the
  group is created with `PokerSettings` defaults. The caption under it ("A
  trip, the flat, a night out…") stays only while the toggle is off. The
  people step is unchanged.
- **Empty home tiles:** **Office is replaced by Poker**
  (`['Flat', 'Trip', 'Dinner', 'Night out', 'Poker']`). The Poker tile opens
  the create flow with the name "Poker" and the toggle already on. `onStart`
  gains a `poker` flag, passed through `showCreateGroup`.
- A new group icon `cards` (`Icons.style_outlined`, words: poker, cards, teen
  patti, chips), so "Poker" suggests it. Never the dice/casino glyph (see
  anti-goals).
- No switching it on or off later. A group is a poker group from birth or never.
  This keeps it a special mode and avoids designing what happens to a
  half-converted group.

## Notices

- One `game_finished` notice per player, instead of an `expense_added` per
  result expense: "Poker · Fri: you're up ₹600: Rohan pays you ₹400, Neel ₹200"
  / "you're down ₹400: pay Kabir". The builder checks where `expense_added`
  is generated (client or trigger) and skips it for rows with `game_id`.
- No notice per buy-in.

## Where the existing rules apply

- Amounts are whole rupees (`inr(int)`).
- Any synced field goes into `syncPrint` (see the sync notes in memory).
- A pull must never swap objects the UI holds. The live game screen will be open
  across many pulls.
- Shown amounts use `pairBalanceWithYou` and standings, never `group.balances[id]`.
- `group.total` ("₹X spent") must exclude expenses with `gameId`. A poker loss
  isn't spending. Check `overview_tab.dart:234` and the export at
  `store.dart:2354`.

## Tests

- `test/poker_math_test.dart`: chip check, gap split both ways, largest-remainder
  rounding (including fractional rates such as ₹500 → 1,000 chips), pairing
  (one loser and many winners, many and one, all even, ties), Σ net = 0.
- Sync: buy-ins logged on two phones offline both land; a cash-out counted on
  two phones resolves to one row; reopen tombstones the result expenses.
- PGlite migration test: RLS (non-member can't read or write), revision bumps.
- Widget: start → rebuy → count with a gap → split → finish posts the right
  expenses.

## Release

Built on its own branch (`feature/poker`) in a separate git worktree, so it
doesn't collide with the uncommitted fixes in the main checkout. Merged into the
release branch once those land, before the version goes to TestFlight.

## Decided by Bharat (2026-11-29)

1. **Buy-ins go on a tab** and get settled after. No "paid to host" option.
2. **Losers are paired with winners** in the fewest payments.
3. **The all-time table stays** on the Games tab.
4. **Light touch:** "don't make it invasive or tedious, it should just help
   people with their poker." This means:
   - Nothing poker appears outside poker groups, except the home Poker tile.
   - During play, the only thing anyone does is tap + for a rebuy.
   - No setup before the first game: the defaults (₹500 → 500 chips, count
     by total) just work. Chip colours are optional, in group settings.
   - One notice per player when a game finishes. Nothing per buy-in, no
     "game started" pings.
   - When choosing between a feature and fewer taps, pick fewer taps.

## Left to the builder

Exact copy and layout within the existing design system, steppers versus
fields on small screens, the undo toast's timing, and how the live card
animates.

## Revised after TestFlight (2026-11-30)

Bharat's first test of build 110 found:
- **Chip values.** "₹500 buys 500 chips" didn't fit real games, where chips
  carry face values. Stacks are now counted **in rupees**. Each chip colour
  has a rupee value (red ₹10, black ₹100), and colours are optional; without
  them a stack is one rupee total. There's no chips-per-buy-in rate:
  `chipsPerBuyIn` always equals `buyIn`, so the maths is unchanged and older
  rows still read correctly. Chip values are set on the start sheet's second
  step by anyone starting a game. An admin's choice becomes the group's
  default; anyone else's stays with that game.
- **Who's playing** uses spaced selection cards, like the create flow, and
  needs at least two players.
- **The number pad has no return key**, so number fields put the keyboard
  away on a tap outside. This applies app-wide in `BigField`.
- **Account deletion** failed for anyone who had started a game
  (`poker_games.created_by` had no on-delete rule). Fixed in
  `20261130110000_poker_account_delete.sql`.
- Found in the follow-up audit: poker results opened as editable expenses
  from Home and from the expense detail sheet; Home listed a game once per
  winner; the start sheet had no way back to step 1; and Android back on the
  results left counting.

## Revised after the 30 Nov audit

- **Two live tables stay allowed.** A unique index on live games was proposed
  and dropped: two phones starting a game offline would have been refused on
  sync with no way out. The app opens the live game it already has rather than
  starting a second one from the same phone.
- **A new name at the table is an admin's to add**, the same rule as People.
  The server already refused the seat from anyone else, silently; the old app
  then pushed buy-ins for a seat the server never had, and that group never
  synced again. Non-admins see why, and a pull now drops any input or result
  that names a seat the server does not hold, reopening the game to count
  again.
- **The finish ignores a count for a seat with no buy-in**, as the app does,
  so a stray count can never leave a game unfinishable.

## Chips lent at the table (1 Dec 2026)

Bharat: "if I run out of chips many times people won't buy in, their friend
will throw them just enough for a blind". So a **loan** is a buy-in with a
lender (`poker_buyins.lender_member_id`). No money goes in. The borrower's
stake rises by it, the lender's falls by it, the pot does not change, and the
result repays it on its own, because the lender's chips end up in the
borrower's count. Logged from the player's row: "Chips from a friend" → who →
how much. Rows say "₹200 from Kabir" and "lent ₹200". The finish on the
server counts stakes the same way, so a stray count for a seat with no buy-in
and a loan both come out right on every phone.

Also from the same day: while a game is on, anyone at the table can seat a
new name (the server allows a placeholder seat from any member of a group
with a live game), and the finished game's payment lines carry Pay for the
ones that are yours.
