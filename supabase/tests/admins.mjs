// Admin succession: a group keeps an admin who is on Mull for as long as
// anyone in it is. See 20261129130000_admin_succession.sql.
import { world, as, q, expect, done, U } from './harness.mjs';
const db = await world();
let seq = 0;
async function person(name) {
  const id = `00000000-0000-0000-0000-${String(++seq).padStart(12, '5')}`;
  await db.exec(`insert into auth.users (id, email, email_confirmed_at) values ('${id}', '${name.toLowerCase()}@s.in', now());
    update public.profiles set name = '${name}' where id = '${id}';`);
  return id;
}
// A group made the way the app makes it: owner first, then the others in
// order, each a minute later than the last, so "longest in the group" is clear.
async function group(owner, people, { placeholders = [] } = {}) {
  for (const u of people) await db.exec(`insert into public.friendships (requester_id, addressee_id, status) values ('${owner}', '${u}', 'accepted')`);
  const g = (await q(db, `select gen_random_uuid() as id`))[0].id;
  await as(db, owner, `insert into public.groups (id, name, created_by) values ('${g}', 'G', '${owner}');
    insert into public.members (group_id, user_id, name, role) values ('${g}', '${owner}', 'Owner', 'admin');`);
  for (const u of people) await as(db, owner, `insert into public.members (group_id, user_id, name, role) values ('${g}', '${u}', 'P', 'member')`);
  for (const n of placeholders) await as(db, owner, `insert into public.members (group_id, name, role) values ('${g}', '${n}', 'member')`);
  await db.exec(`update public.members m set created_at = now() - interval '1 day' + (r.n || ' minutes')::interval
    from (select id, row_number() over (order by created_at, (user_id = '${owner}') desc) n from public.members where group_id = '${g}') r
    where m.id = r.id`);
  return g;
}
const admins = (g) => q(db, `select coalesce(p.name, '(nobody)') who from public.members m left join public.profiles p on p.id = m.user_id
  where m.group_id = '${g}' and m.role = 'admin' order by who`).then((r) => r.map((x) => x.who));
const seatOf = (g, u) => q(db, `select id from public.members where group_id = '${g}' and user_id = '${u}'`).then((r) => r[0]?.id);

// ---------------------------------------------------------------- deletion
{
  const [own, ana, ben] = [await person('Own1'), await person('Ana1'), await person('Ben1')];
  const g = await group(own, [ana, ben]);
  await as(db, own, `select public.delete_my_account()`);
  await expect('admin deletes their account: the longest-standing member takes over', () => admins(g), ['Ana1']);
  await expect('and the ghost seat they left is no longer an admin', () =>
    q(db, `select count(*)::int n from public.members where group_id = '${g}' and user_id is null and role = 'admin'`), [{ n: 0 }]);
  await expect('the new admin can actually run the group', () =>
    as(db, ana, `update public.groups set name = 'Renamed' where id = '${g}'`).then(() => q(db, `select name from public.groups where id = '${g}'`)),
    [{ name: 'Renamed' }]);
}
{
  const [own, co, ana] = [await person('Own2'), await person('Co2'), await person('Ana2')];
  const g = await group(own, [co, ana]);
  await as(db, own, `update public.members set role = 'admin' where id = '${await seatOf(g, co)}'`);
  await as(db, own, `select public.delete_my_account()`);
  await expect('a second admin still on Mull: nobody else is promoted', () => admins(g), ['Co2']);
}
{
  const own = await person('Own3');
  const g = await group(own, [], { placeholders: ['Rahul', 'Neel'] });
  await expect('a lone admin with only placeholders deletes their account without error', () =>
    as(db, own, `select public.delete_my_account()`).then(() => 'ok'), 'ok');
  await expect('nobody on Mull to hand it to, so nothing changes', () =>
    q(db, `select count(*)::int n from public.members where group_id = '${g}' and role = 'admin' and user_id is not null`), [{ n: 0 }]);
}
{
  const [own, ana] = [await person('Own4'), await person('Ana4')];
  const g = await group(own, [ana]);
  await as(db, ana, `select public.delete_my_account()`);
  await expect('a plain member deleting changes no admin', () => admins(g), ['Own4']);
}

// ------------------------------------------------------------------ leaving
{
  const [own, ana, ben] = [await person('Own5'), await person('Ana5'), await person('Ben5')];
  const g = await group(own, [ana, ben]);
  // A ghost admin, as a deletion before this migration left behind.
  await db.exec(`alter table public.members disable trigger guard_member_role;
    insert into public.members (group_id, name, role) values ('${g}', 'Ghost', 'admin');
    alter table public.members enable trigger guard_member_role;`);
  await expect('the ghost alone is not counted as another admin: still asked to hand over', () =>
    as(db, own, `select public.leave_group('${g}')`), (r) => String(r).includes('make someone else an admin'));
  await as(db, own, `update public.members set role = 'admin' where id = '${await seatOf(g, ben)}'`);
  await expect('with a real second admin, the admin may leave', () =>
    as(db, own, `select public.leave_group('${g}')`).then(() => admins(g)), (r) => r.includes('Ben5') && !r.includes('Own5'));
}
{
  const [own, ana] = [await person('Own6'), await person('Ana6')];
  const g = await group(own, [ana]);
  const [ownSeat, anaSeat] = [await seatOf(g, own), await seatOf(g, ana)];
  await expect('the last admin cannot step down to member by hand', () =>
    as(db, own, `update public.members set role = 'member' where id = '${ownSeat}'`), (r) => String(r).includes('at least one admin'));
  await expect('nor can a member make themselves admin', () =>
    as(db, ana, `update public.members set role = 'admin' where id = '${anaSeat}'`), (r) => String(r).includes('only an admin'));
  await expect('nor reach the succession switch from a session', () =>
    as(db, ana, `select set_config('mull.succession', '${g}', true); update public.members set role = 'admin' where id = '${anaSeat}'`),
    (r) => String(r).includes('only an admin'));
  await expect('nor call the succession function directly', () =>
    as(db, ana, `select public.ensure_live_admin('${g}')`), (r) => String(r).includes('permission denied'));
}

// ---------------------------------------------------- claiming a stranded seat
{
  const [own, rahul] = [await person('Own7'), await person('Rahul7')];
  const g = await group(own, [], { placeholders: ['Rahul'] });
  // History on the owner's seat, so leaving detaches it rather than deleting it.
  const mine = await seatOf(g, own);
  await as(db, own, `insert into public.expenses (group_id, description, amount, payer_member_id, repeats_monthly) values ('${g}', 'Dinner', 100, '${mine}', false)`);
  await as(db, own, `select public.leave_group('${g}')`);
  await expect('a lone admin leaves a group of placeholders: the seat they left keeps the role for now', () =>
    q(db, `select count(*)::int n from public.members where group_id = '${g}' and role = 'admin' and user_id is null`), [{ n: 1 }]);
  // Rahul's seat is claimed (as claim_invitations does, server-side).
  // The identity guard is what claim_invitations itself is allowed past.
  await db.exec(`alter table public.members disable trigger guard_member_identity;
    update public.members set user_id = '${rahul}' where group_id = '${g}' and name = 'Rahul';
    alter table public.members enable trigger guard_member_identity;`);
  await expect('the first person to claim a seat there becomes its admin', () => admins(g), ['Rahul7']);
}

// --------------------------------------------------------------- backfill
{
  const [own, ana] = [await person('Own8'), await person('Ana8')];
  const g = await group(own, [ana]);
  // The stranded state as it exists on live today: admin seat orphaned, no
  // succession (trigger off to recreate it).
  await db.exec(`alter table public.members disable trigger keep_a_live_admin;
    alter table public.members disable trigger guard_member_identity;
    update public.members set user_id = null where id = '${await seatOf(g, own)}';
    alter table public.members enable trigger guard_member_identity;
    alter table public.members enable trigger keep_a_live_admin;`);
  await expect('stranded before the fix', () => admins(g), ['(nobody)']);
  const sql = (await import('node:fs')).readFileSync(new URL('../migrations/20261129130000_admin_succession.sql', import.meta.url), 'utf8');
  await db.exec(sql.slice(sql.indexOf('-- -------------------------------------------------------------- backfill')));
  await expect('the backfill hands it on', () => admins(g), ['Ana8']);
}

done();
