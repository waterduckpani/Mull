// Invite emails: who gets one, and the limits that keep Mull from being a way
// to spam strangers. The function that sends is not run here; a queued row is
// what "an email goes out" means.
import { world, as, q, expect, done, U, G1 } from './harness.mjs';
const db = await world();
const ok = (r) => !String(r).startsWith('ERROR');
const sent = async (email) => (await q(db, `select count(*)::int n from public.invite_emails where email='${email}'`))[0].n;
const backdate = (email, days) => db.exec(`update public.invite_emails set created_at = created_at - interval '${days} days' where email='${email}'`);

await expect('a friend request to someone not on Mull emails them', async () => {
  await as(db, U.A, `select public.send_friend_request('Nobody@Y.in')`);
  return sent('nobody@y.in');
}, 1);

await expect('a friend request to someone on Mull sends no email', async () => {
  await as(db, U.A, `select public.send_friend_request('somebody@x.in')`).catch(() => {});
  await db.exec(`insert into auth.users (id, email, email_confirmed_at) values ('00000000-0000-0000-0000-0000000000cc','onmull@x.in',now())`); // before newUser exists
  await as(db, U.V, `select public.send_friend_request('onmull@x.in')`);
  return sent('onmull@x.in');
}, 0);

await expect('an email typed into an unclaimed group seat emails them', async () => {
  await as(db, U.A, `insert into public.members (id, group_id, name, email, role)
    values ('20000000-0000-0000-0000-0000000000d1', '${G1}', 'Seat', 'seat@y.in', 'member')`);
  return (await q(db, `select kind, group_id from public.invite_emails where email='seat@y.in'`));
}, [{ kind: 'group', group_id: G1 }]);

await expect('saving the same seat again does not email again', async () => {
  await as(db, U.A, `update public.members set name = 'Seat renamed', email = 'seat@y.in' where id = '20000000-0000-0000-0000-0000000000d1'`);
  return sent('seat@y.in');
}, 1);

await expect('one email per address a week', async () => {
  await as(db, U.V, `select public.send_friend_request('nobody@y.in')`);
  return sent('nobody@y.in');
}, 1);

const newUser = async (id, email) => db.exec(`insert into auth.users (id, email, email_confirmed_at) values ('${id}','${email}',now())`);
await expect('after a week, another person adding them emails again', async () => {
  await backdate('nobody@y.in', 8);
  await as(db, U.F, `select public.send_friend_request('nobody@y.in')`);
  return sent('nobody@y.in');
}, 2);

await expect('three emails to one address, ever', async () => {
  for (const [id, email] of [['00000000-0000-0000-0000-0000000000dd', 'fourth@x.in'], ['00000000-0000-0000-0000-0000000000ee', 'fifth@x.in']]) {
    await backdate('nobody@y.in', 8);
    await newUser(id, email);
    await as(db, id, `select public.send_friend_request('nobody@y.in')`);
  }
  return sent('nobody@y.in');
}, 3);

await expect('an address that unsubscribed gets nothing', async () => {
  await db.exec(`insert into public.email_optouts (email) values ('gone@y.in')`);
  await as(db, U.A, `select public.send_friend_request('gone@y.in')`);
  return sent('gone@y.in');
}, 0);

await expect('ten invite emails per sender a day', async () => {
  for (let i = 0; i < 14; i++) await as(db, U.F, `select public.send_friend_request('bulk${i}@y.in')`);
  return (await q(db, `select count(*)::int n from public.invite_emails where email like 'bulk%'`))[0].n;
}, 10); // F's earlier one was backdated out of today by the tests above

await expect('a signed-in user cannot read the invite log', () =>
  as(db, U.A, `select * from public.invite_emails`), (r) => String(r).includes('permission denied'));
await expect('or write an opt-out for someone else', () =>
  as(db, U.A, `insert into public.email_optouts (email) values ('v@x.in')`), (r) => String(r).includes('permission denied'));
await expect('or queue an email directly', () =>
  as(db, U.A, `select public.queue_invite_email('${U.A}', 'direct@y.in', 'friend', null)`), (r) => String(r).includes('permission denied'));
done();
