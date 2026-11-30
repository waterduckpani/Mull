import { as, done, expect, G1, SEAT, U, world } from './harness.mjs';

const db = await world();
const schedule = {
  id: '50100000-0000-0000-0000-000000000001', group_id: G1, description: 'Rent',
  amount: 400, payer_member_id: SEAT.A1, method: 'exact', frequency: 'monthly', paused: false,
  auto_add: true, last_added_on: '2026-11-01', next_due: '2026-12-01', anchor_day: 1,
};
const bill = {
  id: '50200000-0000-0000-0000-000000000001', group_id: G1, recurring_id: schedule.id,
  description: 'November rent', amount: 400, payer_member_id: SEAT.A1, method: 'exact',
  spent_on: '2026-11-01', repeats_monthly: true,
};
const post = (amount, scheduleAmount = 400) => as(db, U.A, `select public.post_recurring_occurrences(
  '${JSON.stringify({...schedule, amount: scheduleAmount})}','${JSON.stringify({[SEAT.V1]: scheduleAmount})}',
  '${JSON.stringify([{...bill, shares: {[SEAT.V1]: amount}}])}')`);
const totals = async () => (await db.query(`select
  (select count(*)::int from recurring_expenses) schedules,
  (select count(*)::int from expenses) bills,
  (select coalesce(sum(amount),0)::int from expense_shares) allocated`)).rows[0];

await expect('invalid occurrence rolls back its schedule', () => post(399), r => String(r).startsWith('ERROR'));
await expect('nothing was advanced on failure', totals, {schedules: 0, bills: 0, allocated: 0});
await post(400);
await post(400);
await expect('retry leaves one allocated bill', totals, {schedules: 1, bills: 1, allocated: 400});
// The rent went up, changed on a phone that had already added this period.
await post(400, 450);
await expect('an edit to the schedule for the same period is kept', async () =>
  (await db.query('select amount from recurring_expenses')).rows[0].amount, 450);
await expect('and does not duplicate the bill', totals, {schedules: 1, bills: 1, allocated: 400});
done();
