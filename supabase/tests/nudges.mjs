// Nudges: what Mull says on its own, to whom, and how rarely. Time is passed
// to run_nudges(at) rather than waited for: `day(n)` is n days from now.
import { world, as, q, expect, done, U } from './harness.mjs';
const db = await world();
const day = (n) => `now() + interval '${n} days'`;
const run = (n) => q(db, `select public.run_nudges(${day(n)}) as n`).then((r) => r[0].n);
const nudgesFor = (id) => q(db, `select kind, channel, title from public.nudges_sent where user_id = '${id}' order by created_at, kind`);
const kinds = async (id) => (await nudgesFor(id)).map((r) => r.kind);
let seq = 0;
async function person(email, { push = true, daysAgo = 2 } = {}) {
  const id = `00000000-0000-0000-0000-${String(++seq).padStart(12, '7')}`;
  await db.exec(`insert into auth.users (id, email, email_confirmed_at) values ('${id}', '${email}', now());
    update public.profiles set name = 'P${seq}', created_at = now() - interval '${daysAgo} days' where id = '${id}';`);
  // A phone that last opened Mull a while ago.
  if (push) await db.exec(`insert into public.push_tokens (token, user_id, environment, created_at, updated_at)
    values ('tok-${id}', '${id}', 'production', now() - interval '${daysAgo} days', now() - interval '${daysAgo} days')`);
  return id;
}
async function group(owner, name, { others = [], linked = [], daysAgo = 3 } = {}) {
  // Made the way the app makes it: as the owner, with friends for anyone linked.
  for (const u of linked) await db.exec(`insert into public.friendships (requester_id, addressee_id, status) values ('${owner}', '${u}', 'accepted')`);
  const g = (await q(db, `select gen_random_uuid() as id`))[0].id;
  const me = (await q(db, `select gen_random_uuid() as id`))[0].id;
  await as(db, owner, `insert into public.groups (id, name, created_by) values ('${g}', '${name}', '${owner}');
    insert into public.members (id, group_id, user_id, name, role) values ('${me}', '${g}', '${owner}', 'Owner', 'admin');`);
  for (const n of others) await as(db, owner, `insert into public.members (group_id, name, role) values ('${g}', '${n}', 'member')`);
  const seats = [];
  for (const u of linked) {
    const id = (await q(db, `select gen_random_uuid() as id`))[0].id;
    await as(db, owner, `insert into public.members (id, group_id, user_id, name, role) values ('${id}', '${g}', '${u}', 'Linked', 'member')`);
    seats.push(id);
  }
  await db.exec(`update public.groups set created_at = now() - interval '${daysAgo} days' where id = '${g}'`);
  return { g, me, seats };
}
// The world's own users and groups are not part of these stories.
await db.exec(`update public.profiles set nudges = false`);

await expect('inr writes rupees the Indian way', () =>
  q(db, `select public.inr(500) a, public.inr(18000) b, public.inr(1234567) c`), [{ a: '₹500', b: '₹18,000', c: '₹12,34,567' }]);

const lone = await person('lone@y.in');
await expect('signed up two days ago, in no group: one "start your first group"', async () => {
  await run(0);
  return nudgesFor(lone);
}, [{ kind: 'no_group', channel: 'push', title: 'Start your first group' }]);
await expect('it went out as a notice, which is what pushes', () =>
  q(db, `select kind, actor_id, title from public.notices where recipient_id = '${lone}'`),
  [{ kind: 'nudge', actor_id: null, title: 'Start your first group' }]);
await expect('and never again, however long they stay away', async () => {
  for (const d of [1, 4, 8, 12]) await run(d);
  return kinds(lone);
}, ['no_group']);

const fresh = await person('fresh@y.in', { daysAgo: 0 });
await expect('nothing on the day you sign up', async () => { await run(0); return kinds(fresh); }, []);

const busy = await person('busy@y.in');
await db.exec(`update public.push_tokens set updated_at = now() where user_id = '${busy}'`);
await expect('nothing getting-started to someone who opened Mull today', async () => { await run(0); return kinds(busy); }, []);

const quiet = await person('quiet@y.in');
await db.exec(`update public.profiles set nudges = false where id = '${quiet}'`);
await expect('nothing at all with the switch off', async () => { await run(0); return kinds(quiet); }, []);

const old = await person('old@y.in', { daysAgo: 30 });
await expect('no getting-started nudges after the first three weeks', async () => { await run(0); return kinds(old); }, []);

const mailOnly = await person('Mail@Y.in', { push: false });
await expect('no phone registered: it goes by email instead', async () => { await run(0); return nudgesFor(mailOnly); },
  [{ kind: 'no_group', channel: 'email', title: 'Start your first group' }]);
await expect('and by email it makes no inbox notice', () =>
  q(db, `select count(*)::int n from public.notices where recipient_id = '${mailOnly}'`), [{ n: 0 }]);

const unsub = await person('unsub@y.in', { push: false });
await db.exec(`insert into public.email_optouts (email) values ('unsub@y.in')`);
await expect('an address that unsubscribed gets no email', async () => { await run(0); return kinds(unsub); }, []);

const alone = await person('alone@y.in');
await group(alone, 'Goa');
await expect('a group that is only you', async () => { await run(0); return nudgesFor(alone); },
  [{ kind: 'group_empty', channel: 'push', title: 'Goa only has you in it' }]);

const host = await person('host@y.in');
await group(host, 'Flat', { others: ['Sahil Kumar', 'Divya', 'Kabir'] });
await expect('people added, none of them on Mull: names them', async () => { await run(0); return nudgesFor(host); },
  [{ kind: 'friends_not_joined', channel: 'push', title: "Sahil and Divya and others aren't on Mull yet" }]);
await expect('one a day at most', async () => { await run(0.5); return kinds(host); }, ['friends_not_joined']);
await expect('getting-started nudges wait three days between them', async () => {
  await run(1); await run(2);
  return kinds(host);
}, ['friends_not_joined']);
await expect('then the next one, once', async () => { await run(3.1); return kinds(host); }, ['friends_not_joined', 'first_expense']);

const pair = await person('pair@y.in');
const mate = await person('mate@y.in');
await db.exec(`update public.profiles set nudges = false where id = '${mate}'`);
const flat = await group(pair, 'Room', { linked: [mate] });
await expect('people on Mull, nothing logged yet', async () => { await run(0); return nudgesFor(pair); },
  [{ kind: 'first_expense', channel: 'push', title: 'Nothing in Room yet' }]);

await db.exec(`insert into public.recurring_expenses (group_id, description, amount, payer_member_id, next_due, created_by)
  values ('${flat.g}', 'Rent', 18000, '${flat.me}', (now() at time zone 'Asia/Kolkata')::date + 4, '${pair}')`);
await expect('rent on the day it falls due, ahead of anything else', async () => { await run(4); return (await nudgesFor(pair)).at(-1); },
  { kind: 'rent_due', channel: 'push', title: 'Rent is due today: ₹18,000' });
await expect('and once for that due date, not every evening after', async () => { await run(5); await run(6); return (await kinds(pair)).filter((k) => k === 'rent_due').length; }, 1);
await expect('a paused schedule says nothing', async () => {
  await db.exec(`update public.recurring_expenses set paused = true, next_due = next_due + 30`);
  await run(34);
  return (await kinds(pair)).filter((k) => k === 'rent_due').length;
}, 1);

const lender = await person('lender@y.in', { daysAgo: 65 });
const borrower = await person('borrower@y.in', { daysAgo: 60 });
await db.exec(`update public.profiles set nudges = false where id = '${borrower}'`);
const trip = await group(lender, 'Manali', { linked: [borrower], daysAgo: 40 });
// History, written as it was then: the server's guards (pending-until-confirmed,
// server timestamps) are for live writes, so they are off for the seeding.
const seed = (sql) => db.exec(`set session_replication_role = replica; ${sql}; set session_replication_role = origin;`);
const exp = (await q(db, `insert into public.expenses (group_id, description, amount, payer_member_id, created_by, created_at)
  values ('${trip.g}', 'Hotel', 3000, '${trip.me}', '${lender}', now() - interval '11 days') returning id`))[0].id;
await seed(`update public.expenses set created_at = now() - interval '11 days' where id = '${exp}'`);
await db.exec(`insert into public.expense_shares (expense_id, member_id, amount) values ('${exp}', '${trip.me}', 1500), ('${exp}', '${trip.seats[0]}', 1500)`);
await expect('owed money in a quiet group uses email when the phone token is stale', async () => { await run(0); return nudgesFor(lender); },
  [{ kind: 'owed_idle', channel: 'email', title: "You're owed ₹1,500 in Manali" }]);
await expect('not again about that group for a month', async () => { await run(5); await run(20); return kinds(lender); }, ['owed_idle']);
await expect('a confirmed payment clears it', async () => {
  await seed(`insert into public.settlements (group_id, from_member_id, to_member_id, amount, status, claimed_at, confirmed_at)
    values ('${trip.g}', '${trip.seats[0]}', '${trip.me}', 1500, 'confirmed', now() - interval '11 days', now() - interval '11 days')`);
  await run(35);
  return kinds(lender);
}, ['owed_idle']);

await expect('the review account is never nudged', async () => {
  const r = await person('review@mull.oblunestudio.com');
  await run(0);
  return kinds(r);
}, []);

await expect('a signed-in user cannot run the nudges', () =>
  as(db, U.A, `select public.run_nudges()`), (r) => String(r).includes('permission denied'));
await expect('or read who was nudged', () =>
  as(db, U.A, `select * from public.nudges_sent`), (r) => String(r).includes('permission denied'));
await expect('but can turn their own nudges off', async () => {
  await as(db, U.A, `update public.profiles set nudges = true where id = '${U.A}'`);
  await as(db, U.A, `update public.profiles set nudges = false where id = '${U.A}'`);
  return q(db, `select nudges from public.profiles where id = '${U.A}'`);
}, [{ nudges: false }]);
await expect('and not someone else\'s', async () => {
  await as(db, U.A, `update public.profiles set nudges = true where id = '${U.V}'`).catch(() => {});
  return q(db, `select nudges from public.profiles where id = '${U.V}'`);
}, [{ nudges: false }]);
await expect('it runs every evening at 19:00 IST', () =>
  q(db, `select schedule from cron.job where jobname = 'mull-nudges'`), [{ schedule: '30 13 * * *' }]);
done();
