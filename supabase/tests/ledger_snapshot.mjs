import { as, done, expect, G1, SEAT, U, world } from './harness.mjs';

const db = await world();
for (const [user, seat, count] of [[U.A, SEAT.A1, 600], [U.V, SEAT.V1, 407]]) {
  await as(db, user, `
    insert into public.expenses (group_id, description, amount, payer_member_id, repeats_monthly)
    select '${G1}', 'Bill ' || n, 2, '${seat}', false from generate_series(1, ${count}) n;`);
}
await as(db, U.A, `
  insert into public.expense_shares (expense_id, member_id, amount)
  select id, '${SEAT.V1}', 2 from public.expenses where group_id = '${G1}';`);
const snapshot = async (user) => (await as(db, user,
  `select public.ledger_snapshot('${G1}') as ledger`))[0].rows[0].ledger;
await expect('a large ledger includes every expense and its shares', async () => {
  const ledger = await snapshot(U.V);
  return [ledger.expenses.length, ledger.expenses.every(e => e.expense_shares[0]?.amount === 2),
    ledger.members.some(m => m.account?.name === 'Victim Real Name')];
}, [1007, true, true]);
await expect('an unrelated account has no snapshot', () => snapshot(U.F), null);
done();
