import { as, done, expect, G1, SEAT, U, world } from './harness.mjs';
const db = await world();
const game = '40100000-0000-0000-0000-000000000001';
const result = '40200000-0000-0000-0000-000000000001';
await as(db, U.A, `
  insert into public.poker_games(id,group_id,name,buy_in,chips_per_buy_in,started_by)
    values ('${game}','${G1}','Friday',500,500,'${SEAT.A1}');
  insert into public.poker_buyins(group_id,game_id,member_id,amount,at)
    values ('${G1}','${game}','${SEAT.A1}',500,now()), ('${G1}','${game}','${SEAT.V1}',500,now());
  insert into public.poker_cashouts(id,group_id,game_id,member_id,chips,at)
    values (gen_random_uuid(),'${G1}','${game}','${SEAT.A1}',1200,now()),
           (gen_random_uuid(),'${G1}','${game}','${SEAT.V1}',0,now());`);
// A seat with a count but no buy-in: counted by mistake, or the buy-in was
// taken off after the count. The client ignores it; so must the finish.
const bystander = '20000000-0000-0000-0000-0000000000d1';
await as(db, U.A, `
  insert into public.members(id, group_id, name) values ('${bystander}','${G1}','Bystander');
  insert into public.poker_cashouts(id,group_id,game_id,member_id,chips,at)
    values (gen_random_uuid(),'${G1}','${game}','${bystander}',50,now());`);
const finish = async (count, user = U.A, ids = { [SEAT.A1]: result }) => {
  const stakes = { [SEAT.A1]: 500, [SEAT.V1]: 500 };
  const counts = { [SEAT.A1]: count, [SEAT.V1]: 0 };
  const rows = await as(db, user, `select public.finish_poker_game('${game}', now(),
    '${JSON.stringify(stakes)}','${JSON.stringify(counts)}', true, '${JSON.stringify(ids)}') as status`);
  return rows[0].rows[0].status;
};
await expect('a stale count asks for a recount', () => finish(1000), 'recount');
await expect('an incomplete result rolls back the whole finish', () => finish(1200, U.A, {}), r => String(r).startsWith('ERROR'));
await expect('the game stays live after rollback', async () =>
  (await db.query('select ended_at from public.poker_games')).rows[0].ended_at, null);
await expect('a complete result commits with the game', () => finish(1200), 'published');
await expect('a concurrent or retried finish keeps the committed winner', () => finish(0, U.V), 'finished');
await expect('the busted player owes exactly the stake', async () =>
  (await db.query('select amount, member_id from public.expense_shares')).rows, [{ amount: 500, member_id: SEAT.V1 }]);
await expect('reopening retires the entire result', async () => {
  await as(db, U.A, `update public.poker_games set ended_at = null where id = '${game}'`);
  return (await db.query('select count(*)::int n from public.expenses where deleted_at is null')).rows[0].n;
}, 0);
await expect('a corrected finish restores a complete outcome', () => finish(1200), 'published');
done();
