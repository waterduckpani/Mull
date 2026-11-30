// Poker groups: games, buy-ins and counts, kept like expenses.
// See 20261130100000_poker.sql.
import { world, as, q, expect, done, U, G1, G2, SEAT } from './harness.mjs';
const db = await world();

const GAME = '30000000-0000-0000-0000-000000000001';
const BUY1 = '30000000-0000-0000-0000-0000000000b1';
const BUY2 = '30000000-0000-0000-0000-0000000000b2';
const CASH = '30000000-0000-0000-0000-0000000000c1';
const rev = (user) => as(db, user, `select rev from public.my_group_revs() where group_id = '${G1}'`)
  .then((r) => Number(r[r.length - 1].rows[0].rev));

// A poker group is a group with settings. Only an admin sets them.
await expect('an admin can make a group a poker group', () =>
  as(db, U.A, `update public.groups set poker = '{"buyIn":500,"chipsPerBuyIn":500,"chips":[]}' where id = '${G1}'`)
    .then(() => q(db, `select poker->>'buyIn' as b from public.groups where id = '${G1}'`)), [{ b: '500' }]);
await expect('a member who is not an admin cannot change the chips', () =>
  as(db, U.V, `update public.groups set poker = '{"buyIn":100}' where id = '${G1}'`), (r) => String(r).startsWith('ERROR'));

// The member plays.
await expect('a member can start a game', () => as(db, U.V, `
  insert into public.poker_games (id, group_id, name, started_at, buy_in, chips_per_buy_in, chip_set, started_by)
  values ('${GAME}', '${G1}', 'Poker · Fri 28 Nov', now(), 500, 500, '[]', '${SEAT.V1}')`).then(() => 'ok'), 'ok');
const before = await rev(U.A);
await expect('and log buy-ins', () => as(db, U.V, `
  insert into public.poker_buyins (id, group_id, game_id, member_id, amount, at, logged_by) values
    ('${BUY1}', '${G1}', '${GAME}', '${SEAT.A1}', 500, now(), '${SEAT.V1}'),
    ('${BUY2}', '${G1}', '${GAME}', '${SEAT.V1}', 500, now(), '${SEAT.V1}')`).then(() => 'ok'), 'ok');
await expect('a buy-in moves the group revision, so phones pull', () => rev(U.A), (r) => r > before);
await expect('and count a stack', () => as(db, U.V, `
  insert into public.poker_cashouts (id, group_id, game_id, member_id, chips, breakdown, at, logged_by)
  values ('${CASH}', '${G1}', '${GAME}', '${SEAT.A1}', 300, '{"red":3}', now(), '${SEAT.V1}')`).then(() => 'ok'), 'ok');
await expect('a second count of the same stack lands on the same row', () => as(db, U.A, `
  insert into public.poker_cashouts (id, group_id, game_id, member_id, chips, at, logged_by)
  values ('${CASH}', '${G1}', '${GAME}', '${SEAT.A1}', 350, now(), '${SEAT.A1}')
  on conflict (id) do update set chips = excluded.chips, breakdown = excluded.breakdown, at = excluded.at, logged_by = excluded.logged_by`)
  .then(() => q(db, `select chips from public.poker_cashouts where id = '${CASH}'`)), [{ chips: 350 }]);
await expect('everyone in the group reads all three', () => as(db, U.A, `
  select (select count(*) from public.poker_games) g, (select count(*) from public.poker_buyins) b, (select count(*) from public.poker_cashouts) c`)
  .then((r) => r[r.length - 1].rows[0]), { g: 1, b: 2, c: 1 });
await expect('ending a game is an update', () => as(db, U.V, `update public.poker_games set ended_at = now(), gap_split = -100 where id = '${GAME}'`)
  .then(() => q(db, `select gap_split from public.poker_games where id = '${GAME}'`)), [{ gap_split: -100 }]);
await expect('a buy-in is removed by stamping deleted_at', () => as(db, U.V, `update public.poker_buyins set deleted_at = now() where id = '${BUY2}'`)
  .then(() => 'ok'), 'ok');
await expect('never by a hard delete', () => as(db, U.V, `delete from public.poker_buyins where id = '${BUY1}'`),
  (r) => String(r).includes('permission denied'));
await expect('so the row is still there', () => q(db, `select count(*)::int n from public.poker_buyins where id = '${BUY1}'`), [{ n: 1 }]);

// Strangers see nothing and write nothing.
await expect('someone outside the group reads no games', () => as(db, U.F, `select count(*)::int n from public.poker_games`)
  .then((r) => r[r.length - 1].rows[0].n), 0);
await expect('or buy-ins', () => as(db, U.F, `select count(*)::int n from public.poker_buyins`).then((r) => r[r.length - 1].rows[0].n), 0);
await expect('and cannot log one', () => as(db, U.F, `
  insert into public.poker_buyins (group_id, game_id, member_id, amount, at, logged_by)
  values ('${G1}', '${GAME}', '${SEAT.A1}', 500, now(), '${SEAT.A1}')`), (r) => String(r).startsWith('ERROR'));

// Rows have to belong together.
await expect('a buy-in for a seat in another group is refused', () => as(db, U.A, `
  insert into public.poker_buyins (group_id, game_id, member_id, amount, at, logged_by)
  values ('${G1}', '${GAME}', '${SEAT.A2}', 500, now(), '${SEAT.A1}')`), (r) => String(r).startsWith('ERROR'));
await expect('a zero buy-in is refused', () => as(db, U.A, `
  insert into public.poker_buyins (group_id, game_id, member_id, amount, at, logged_by)
  values ('${G1}', '${GAME}', '${SEAT.A1}', 0, now(), '${SEAT.A1}')`), (r) => String(r).startsWith('ERROR'));
await expect('negative chips are refused', () => as(db, U.A, `
  insert into public.poker_cashouts (id, group_id, game_id, member_id, chips, at, logged_by)
  values (gen_random_uuid(), '${G1}', '${GAME}', '${SEAT.V1}', -5, now(), '${SEAT.A1}')`), (r) => String(r).startsWith('ERROR'));

// The result is an ordinary expense that knows its game, and balances read it.
await expect('a result expense carries its game', () => as(db, U.V, `
  insert into public.expenses (id, group_id, description, amount, payer_member_id, method, spent_on, created_by, game_id)
  values ('40000000-0000-0000-0000-000000000001', '${G1}', 'Poker · Fri 28 Nov', 200, '${SEAT.V1}', 'exact', current_date, '${U.V}', '${GAME}');
  insert into public.expense_shares (expense_id, member_id, amount) values ('40000000-0000-0000-0000-000000000001', '${SEAT.A1}', 200);`)
  .then(() => q(db, `select public.member_balance('${SEAT.A1}') a, public.member_balance('${SEAT.V1}') v`)), [{ a: -200, v: 200 }]);

// The finish notice.
await expect('a game_finished notice can be sent', () => as(db, U.V, `
  select public.notify('${G1}', array['${U.A}']::uuid[], 'game_finished', 'Poker · Fri 28 Nov', 'You''re down ₹200 · pay V ₹200', 200) as n`)
  .then((r) => r[r.length - 1].rows[0].n), 1);

// Two phones finishing the same game: the second identical notice is not
// sent, whoever sends it.
const F1 = '20000000-0000-0000-0000-0000000000f1';
await as(db, U.A, `insert into public.members (id, group_id, user_id, name) values ('${F1}', '${G1}', '${U.F}', 'F')`);
const sendFinish = (user) => as(db, user, `
  select public.notify('${G1}', array['${U.F}']::uuid[], 'game_finished', 'Poker · Sat 29 Nov', 'You''re up ₹300 · A pays you ₹300', 300) as n`)
  .then((r) => r[r.length - 1].rows[0].n);
await expect('the first phone to finish tells F', () => sendFinish(U.A), 1);
await expect('the second phone finishing the same game does not tell F again', () => sendFinish(U.V), 0);
await expect('F has one notice about it', () => q(db, `select count(*)::int n from public.notices
  where recipient_id = '${U.F}' and kind = 'game_finished' and title = 'Poker · Sat 29 Nov'`), [{ n: 1 }]);

// The starter has to be a seat in the game's own group.
// Chips lent between players at the table: a buy-in with a lender, who has
// to be in the group too.
await expect('a loan from a seat in another group is refused', () => as(db, U.A, `
  insert into public.poker_buyins (group_id, game_id, member_id, amount, lender_member_id)
  values ('${G1}', '${GAME}', '${SEAT.V1}', 100, '${SEAT.A2}')`), (r) => String(r).startsWith('ERROR'));
await expect('a loan from a seat at the table is taken', () => as(db, U.A, `
  insert into public.poker_buyins (group_id, game_id, member_id, amount, lender_member_id)
  values ('${G1}', '${GAME}', '${SEAT.V1}', 100, '${SEAT.A1}')`).then(() => 'ok'), 'ok');

// While a game is on, anyone at the table can seat someone new who is not on
// Mull. The server used to drop that seat silently from a non-admin, and the
// old app pushed buy-ins for it for ever.
const GAME2 = '30000000-0000-0000-0000-000000000002';
const walkIns = () => q(db, `select count(*)::int n from public.members where group_id = '${G2}' and name = 'Walk-in'`);
await expect('with no game on, a non-admin cannot add a seat', () =>
  as(db, U.V, `insert into public.members (group_id, name) values ('${G2}', 'Walk-in')`).then(walkIns), [{ n: 0 }]);
await as(db, U.V, `insert into public.poker_games (id, group_id, name, buy_in, chips_per_buy_in, started_by)
  values ('${GAME2}', '${G2}', 'Poker', 500, 500, '${SEAT.V2}')`);
await expect('with a game on, a non-admin can seat someone new', () =>
  as(db, U.V, `insert into public.members (group_id, name) values ('${G2}', 'Walk-in')`).then(walkIns), [{ n: 1 }]);
await expect('but still not an admin', () =>
  as(db, U.V, `insert into public.members (group_id, name, role) values ('${G2}', 'Walk-in boss', 'admin')`), (r) => String(r).startsWith('ERROR'));

await expect('a game started by a seat from another group is refused', () => as(db, U.A, `
  insert into public.poker_games (group_id, name, buy_in, chips_per_buy_in, started_by)
  values ('${G1}', 'Poker', 500, 500, '${SEAT.A2}')`), (r) => String(r).startsWith('ERROR'));

// Someone who started a game can still delete their account; the game stays
// for everyone else, with nobody's name on who made it.
await expect('V, who started a game, can delete their account', () =>
  as(db, U.V, `select public.delete_my_account()`).then(() => 'ok'), 'ok');
await expect('the game is still there for the others', () =>
  q(db, `select created_by from public.poker_games where id = '${GAME}'`), [{ created_by: null }]);

done();
