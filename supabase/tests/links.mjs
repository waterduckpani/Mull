// Links and QR codes: friends and groups in one tap.
// See 20261129140000_invite_links.sql.
import { world, as, q, expect, done } from './harness.mjs';
const db = await world();
let seq = 0;
async function person(name) {
  const id = `00000000-0000-0000-0000-${String(++seq).padStart(12, '6')}`;
  await db.exec(`insert into auth.users (id, email, email_confirmed_at) values ('${id}', '${name.toLowerCase()}@l.in', now());
    update public.profiles set name = '${name}' where id = '${id}';`);
  return id;
}
// Runs one statement as a user and gives back the single value it returns.
async function call(user, sql) {
  const r = await as(db, user, `select ${sql} as v`);
  return r[r.length - 1].rows[0].v;
}
const friends = (a, b) => q(db, `select status from public.friendships where addressee_id is not null
  and least(requester_id, addressee_id) = least('${a}'::uuid, '${b}'::uuid) and greatest(requester_id, addressee_id) = greatest('${a}'::uuid, '${b}'::uuid)`)
  .then((r) => r.map((x) => x.status));
const seats = (g) => q(db, `select m.name, p.name as account from public.members m left join public.profiles p on p.id = m.user_id
  where m.group_id = '${g}' order by m.created_at, m.id`);

// --------------------------------------------------------------- your link
const [bharat, rahul, neel, stranger] = [await person('Bharat'), await person('Rahul'), await person('Neel'), await person('Stranger')];
const code = await call(bharat, `public.my_invite_link()`);
await expect('everyone has a link: ten characters, no look-alikes', () => code, (c) => /^[a-km-np-z2-9]{10}$/.test(c));
await expect('asking again gives the same link', () => call(bharat, `public.my_invite_link()`), code);
await expect('opening it shows who it is from', () => call(rahul, `public.open_invite_link('${code}')`),
  { kind: 'friend', name: 'Bharat', friends: false });
await expect('opening is only a look: no friendship yet', () => friends(bharat, rahul), []);
await expect('codes are read case- and space-insensitively', () => call(rahul, `public.open_invite_link('  ${code.toUpperCase()} ')`).then((r) => r.kind), 'friend');
await expect('your own link knows it is yours', () => call(bharat, `public.open_invite_link('${code}')`), { kind: 'self' });
await expect('tapping Add makes you friends at once, no request to accept', async () => {
  await call(rahul, `public.accept_invite_link('${code}')`);
  return friends(bharat, rahul);
}, ['accepted']);
await expect('and tells the owner', () => q(db, `select kind, title from public.notices where recipient_id = '${bharat}' and kind = 'friend_added'`),
  [{ kind: 'friend_added', title: 'Rahul added you on Mull' }]);
await expect('tapping it again changes nothing and tells nobody twice', async () => {
  await call(rahul, `public.accept_invite_link('${code}')`);
  return q(db, `select count(*)::int n from public.notices where recipient_id = '${bharat}' and kind = 'friend_added'`);
}, [{ n: 1 }]);
await expect('a pending request either way becomes a friendship', async () => {
  await db.exec(`insert into public.friendships (requester_id, addressee_id, status) values ('${neel}', '${bharat}', 'pending')`);
  await call(neel, `public.accept_invite_link('${code}')`);
  return friends(bharat, neel);
}, ['accepted']);

const fresh = await call(bharat, `public.reset_my_invite_link()`);
await expect('resetting gives a new link', () => fresh !== code, true);
await expect('and the old one is gone at once', () => call(stranger, `public.accept_invite_link('${code}')`), { kind: 'gone' });
await expect('a made-up code is gone, the same answer', () => call(stranger, `public.open_invite_link('zzzzzzzzzz')`), { kind: 'gone' });

await db.exec(`insert into public.blocks (blocker_id, blocked_id) values ('${bharat}', '${stranger}')`);
await expect('someone blocked sees the link as gone', () => call(stranger, `public.open_invite_link('${fresh}')`), { kind: 'gone' });
await expect('and cannot become a friend through it', async () => {
  await call(stranger, `public.accept_invite_link('${fresh}')`);
  return friends(bharat, stranger);
}, []);

// ------------------------------------------------------------- the table
await expect('the links table is invisible to the app', () => as(db, rahul, `select * from public.invite_links`), (r) => String(r).includes('permission denied'));
await expect('nor can anyone write a code of their choosing', () =>
  as(db, rahul, `insert into public.invite_links (code, owner_id) values ('aaaaaaaaaa', '${bharat}')`), (r) => String(r).includes('permission denied'));

// -------------------------------------------------------------- a group
async function group(owner, name, { members = [], placeholders = [] } = {}) {
  const g = (await q(db, `select gen_random_uuid() as id`))[0].id;
  await as(db, owner, `insert into public.groups (id, name, created_by) values ('${g}', '${name}', '${owner}');
    insert into public.members (group_id, user_id, name, role) values ('${g}', '${owner}', 'Owner', 'admin');`);
  for (const u of members) {
    await db.exec(`insert into public.friendships (requester_id, addressee_id, status) values ('${owner}', '${u}', 'accepted') on conflict do nothing`);
    await as(db, owner, `insert into public.members (group_id, user_id, name, role) values ('${g}', '${u}', 'M', 'member')`);
  }
  for (const n of placeholders) await as(db, owner, `insert into public.members (group_id, name, role) values ('${g}', '${n}', 'member')`);
  return g;
}
const [asha, dev, kiran, meera] = [await person('Asha'), await person('Dev'), await person('Kiran'), await person('Meera')];
const goa = await group(asha, 'Goa', { members: [dev], placeholders: ['Kiran K'] });
// Some history on the placeholder, so taking it means taking its history.
const kiranSeat = (await q(db, `select id from public.members where group_id = '${goa}' and name = 'Kiran K'`))[0].id;
const ashaSeat = (await q(db, `select id from public.members where group_id = '${goa}' and user_id = '${asha}'`))[0].id;
await as(db, asha, `insert into public.expenses (id, group_id, description, amount, payer_member_id, repeats_monthly) values ('30000000-0000-0000-0000-000000000001', '${goa}', 'Shack', 600, '${ashaSeat}', false);
  insert into public.expense_shares (expense_id, member_id, amount) values ('30000000-0000-0000-0000-000000000001', '${kiranSeat}', 300), ('30000000-0000-0000-0000-000000000001', '${ashaSeat}', 300);`);

const devLink = await call(dev, `public.group_invite_link('${goa}')`);
await expect('any member has their own link to the group', () => devLink, (r) => r.off === false && r.admin === false && /^[a-z2-9]{10}$/.test(r.code));
await expect('an outsider cannot get one', () => call(stranger, `public.group_invite_link('${goa}')`), (r) => String(r).includes('not in this group'));
await expect('opening a group link shows the group, who sent it, and the seats free to take', () =>
  call(kiran, `public.open_invite_link('${devLink.code}')`),
  { kind: 'group', group_id: goa, group: 'Goa', name: 'Dev', off: false, member: false, people: ['Asha', 'Dev', 'Kiran K'], seats: [{ id: kiranSeat, name: 'Kiran K' }] });
await expect('opening is only a look: not in the group yet', () => seats(goa).then((r) => r.filter((s) => s.account === 'Kiran').length), 0);
await expect('Kiran takes the waiting seat himself, history and all', async () => {
  await call(kiran, `public.accept_invite_link('${devLink.code}', '${kiranSeat}')`);
  return q(db, `select user_id = '${kiran}' as mine, (select amount from public.expense_shares where member_id = '${kiranSeat}') as owes from public.members where id = '${kiranSeat}'`);
}, [{ mine: true, owes: 300 }]);
await expect('and is now friends with Dev, who shared it, but not with everyone', async () =>
  [await friends(dev, kiran), await friends(asha, kiran)], [['accepted'], []]);
await expect('the group is told', () => q(db, `select title, body from public.notices where recipient_id = '${asha}' and group_id = '${goa}' order by created_at`),
  [{ title: 'Kiran joined Goa', body: 'With a link, as Kiran K.' }]);
await expect('Kiran can now read the group', () => as(db, kiran, `select name from public.groups where id = '${goa}'`).then((r) => r[r.length - 1].rows), [{ name: 'Goa' }]);
await expect('a taken seat cannot be taken again', () => call(meera, `public.accept_invite_link('${devLink.code}', '${kiranSeat}')`), (r) => String(r).includes('not free'));
await expect('nor can someone else\'s claimed seat be named', () => call(meera, `public.accept_invite_link('${devLink.code}', '${ashaSeat}')`), (r) => String(r).includes('not free'));
await expect('a seat from another group cannot be smuggled in', async () => {
  const other = await group(dev, 'Flat', { placeholders: ['Ghost'] });
  const ghost = (await q(db, `select id from public.members where group_id = '${other}' and name = 'Ghost'`))[0].id;
  return call(meera, `public.accept_invite_link('${devLink.code}', '${ghost}')`);
}, (r) => String(r).includes('not free'));
await expect('Meera joins as someone new, under her own name', async () => {
  await call(meera, `public.accept_invite_link('${devLink.code}')`);
  return q(db, `select name, role from public.members where group_id = '${goa}' and user_id = '${meera}'`);
}, [{ name: 'Meera', role: 'member' }]);
await expect('opening it again once in says so, and joining again adds nothing', async () => {
  const look = await call(meera, `public.open_invite_link('${devLink.code}')`);
  await call(meera, `public.accept_invite_link('${devLink.code}')`);
  const n = (await q(db, `select count(*)::int n from public.members where group_id = '${goa}' and user_id = '${meera}'`))[0].n;
  return [look.member, n];
}, [true, 1]);
await expect('a joiner is a member, not an admin', () => call(meera, `public.set_group_links('${goa}', false)`), (r) => String(r).includes('only an admin'));
await expect('nor can a joiner add others by hand: the old rule still holds', async () => {
  await as(db, meera, `insert into public.members (group_id, name, role) values ('${goa}', 'Sneaky', 'member')`);
  return q(db, `select count(*)::int n from public.members where group_id = '${goa}' and name = 'Sneaky'`);
}, [{ n: 0 }]);
await expect('nor seat themselves in a group they have no link to', async () => {
  const closed = await group(asha, 'Closed');
  await as(db, meera, `insert into public.members (group_id, user_id, name, role) values ('${closed}', '${meera}', 'Me', 'member')`);
  return q(db, `select count(*)::int n from public.members where group_id = '${closed}'`);
}, [{ n: 1 }]);
await expect('nor forge the one-time pass that link joins use', () =>
  as(db, meera, `insert into public.seat_passes (group_id, user_id) values ('${goa}', '${meera}')`), (r) => String(r).includes('permission denied'));

// ------------------------------------------- leaving, and coming back
{
  const flat = await group(asha, 'Flat', { members: [neel] });
  const neelSeat = (await q(db, `select id from public.members where group_id = '${flat}' and user_id = '${neel}'`))[0].id;
  await as(db, asha, `insert into public.expenses (group_id, description, amount, payer_member_id, repeats_monthly) values ('${flat}', 'Rent', 900, '${neelSeat}', false)`);
  await as(db, neel, `select public.leave_group('${flat}')`);
  const link = await call(asha, `public.group_invite_link('${flat}')`);
  await expect('someone who left is offered their own old seat back', () =>
    call(neel, `public.open_invite_link('${link.code}')`).then((r) => r.seats), [{ id: neelSeat, name: 'Neel' }]);
  await expect('but nobody else is offered a seat someone left', () =>
    call(meera, `public.open_invite_link('${link.code}')`).then((r) => r.seats), []);
  await expect('taking it back clears the "left" mark', async () => {
    await call(neel, `public.accept_invite_link('${link.code}', '${neelSeat}')`);
    return q(db, `select user_id = '${neel}' as mine, left_by from public.members where id = '${neelSeat}'`);
  }, [{ mine: true, left_by: null }]);
}

// ------------------------------------------------- the admin's switches
{
  const ashaLink = await call(asha, `public.group_invite_link('${goa}')`);
  await expect('an admin sees they are one', () => ashaLink.admin, true);
  const off = await call(asha, `public.set_group_links('${goa}', false)`);
  await expect('turning links off hides everyone\'s', async () => [off.code, (await call(dev, `public.group_invite_link('${goa}')`)).code], [null, null]);
  const late = await person('Late');
  await expect('and a link opened while off says so and joins nobody', async () => {
    const look = await call(late, `public.open_invite_link('${devLink.code}')`);
    const r = await call(late, `public.accept_invite_link('${devLink.code}')`);
    return [look.off, r.kind, await seats(goa).then((s) => s.some((x) => x.account === 'Late'))];
  }, [true, 'off', false]);
  await call(asha, `public.set_group_links('${goa}', true)`);
  await expect('turning them back on brings the same links back', () => call(dev, `public.group_invite_link('${goa}')`).then((r) => r.code), devLink.code);
  const reset = await call(asha, `public.reset_group_links('${goa}')`);
  await expect('resetting kills every member\'s link', () => call(late, `public.open_invite_link('${devLink.code}')`), { kind: 'gone' });
  await expect('and members get new ones', async () => {
    const d = await call(dev, `public.group_invite_link('${goa}')`);
    return d.code !== devLink.code && reset.code !== ashaLink.code;
  }, true);
  await expect('only an admin can reset', () => call(dev, `public.reset_group_links('${goa}')`), (r) => String(r).includes('only an admin'));
}
{
  const trip = await group(asha, 'Trip', { members: [dev] });
  const link = await call(dev, `public.group_invite_link('${trip}')`);
  await as(db, dev, `select public.leave_group('${trip}')`);
  const late = await person('Later');
  await expect('a link stops working once the person who shared it has left', () => call(late, `public.open_invite_link('${link.code}')`), { kind: 'gone' });
}
{
  const d = (await q(db, `select gen_random_uuid() as id`))[0].id;
  await as(db, asha, `insert into public.groups (id, name, created_by, kind) values ('${d}', 'Asha & Dev', '${asha}', 'direct');
    insert into public.members (group_id, user_id, name, role) values ('${d}', '${asha}', 'Asha', 'admin');`);
  await expect('a one-to-one ledger has no link', () => call(asha, `public.group_invite_link('${d}')`), (r) => String(r).includes('one-to-one'));
}

// ------------------------------------------------------------ guessing
{
  const guesser = await person('Guesser');
  await expect('sixty lookups a day, then no more', async () => {
    for (let i = 0; i < 60; i++) await call(guesser, `public.open_invite_link('guess${String(i).padStart(5, 'a')}')`);
    return call(guesser, `public.open_invite_link('${fresh}')`);
  }, (r) => String(r).includes('too many'));
  await expect('the count is per person', () => call(rahul, `public.open_invite_link('${fresh}')`).then((r) => r.kind), 'friend');
}
await expect('signed out, nothing', () => q(db, `select public.open_invite_link('${fresh}')`), (r) => String(r).includes('sign in'));

// The website asks what a link is, signed out, so a WhatsApp preview can say
// who sent it: a first name, or a group's name, and nothing else.
async function anon(sql) {
  await db.exec('begin; set local role anon;');
  try { const r = await db.exec(sql); await db.exec('commit'); return r; }
  catch (e) { await db.exec('rollback'); throw e; }
}
const priya = await person('Priya Sharma');
const plink = await call(priya, `public.my_invite_link()`);
await expect('a preview names the sender by first name, signed out', () =>
  anon(`select public.invite_preview('${plink}') as v`).then((r) => r[r.length - 1].rows[0].v), { kind: 'friend', name: 'Priya' });
await expect('a dead link previews as gone', () =>
  anon(`select public.invite_preview('nope') as v`).then((r) => r[r.length - 1].rows[0].v), { kind: 'gone' });
done();
