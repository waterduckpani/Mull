// A friend request sent by email, then a QR or link that makes the same two
// people friends: the request is answered, not left pending beside them.
// See 20261130120000_befriend_clears_email_requests.sql.
import { world, as, q, expect, done } from './harness.mjs';
const db = await world();
let seq = 0;
async function person(name, email = `${name.toLowerCase()}@r.in`) {
  const id = `00000000-0000-0000-0000-${String(++seq).padStart(12, '7')}`;
  await db.exec(`insert into auth.users (id, email, email_confirmed_at) values ('${id}', '${email}', now());
    update public.profiles set name = '${name}' where id = '${id}';`);
  return id;
}
const call = async (user, sql) => { const r = await as(db, user, `select ${sql} as v`); return r[r.length - 1].rows[0].v; };
const between = (a, b) => q(db, `select status, addressee_email is not null as by_email from public.friendships
  where (requester_id = '${a}' and (addressee_id = '${b}' or addressee_email = (select email from public.profiles where id = '${b}')))
     or (requester_id = '${b}' and (addressee_id = '${a}' or addressee_email = (select email from public.profiles where id = '${a}')))
  order by status`);

// Bharat asks Neel by email before Neel has an account. Neel signs up, the
// app claims his invitations, then he scans Bharat's QR.
const bharat = await person('Bharat');
await expect('the request goes out to an address', () => call(bharat, `public.send_friend_request('neel@r.in')`), 'sent');
const neel = await person('Neel');
await as(db, neel, `select public.claim_invitations()`);
await call(neel, `public.accept_invite_link('${await call(bharat, 'public.my_invite_link()')}')`);
await expect('claimed first, then the QR: one friendship, nothing pending', () => between(bharat, neel), [{ status: 'accepted', by_email: false }]);

// Same, but the QR comes before the claim runs.
const asha = await person('Asha');
await call(bharat, `public.send_friend_request('ravi@r.in')`);
const ravi = await person('Ravi');
await call(ravi, `public.accept_invite_link('${await call(bharat, 'public.my_invite_link()')}')`);
await expect('QR first: the address request is gone', () => between(bharat, ravi), [{ status: 'accepted', by_email: false }]);
await as(db, ravi, `select public.claim_invitations()`);
await expect('and claiming afterwards brings nothing back', () => between(bharat, ravi), [{ status: 'accepted', by_email: false }]);

// The other way round: Neel had asked Asha by email; Asha scans Neel's QR.
await call(neel, `public.send_friend_request('asha@r.in')`);
await call(asha, `public.accept_invite_link('${await call(neel, 'public.my_invite_link()')}')`);
await expect('a request from the person whose link it is clears too', () => between(neel, asha), [{ status: 'accepted', by_email: false }]);

// Someone else's request to the same address is not touched.
const kabir = await person('Kabir');
await call(kabir, `public.send_friend_request('meera@r.in')`);
const meera = await person('Meera');
await call(meera, `public.accept_invite_link('${await call(bharat, 'public.my_invite_link()')}')`);
await expect("Kabir's own request to Meera still waits for her", () => between(kabir, meera), [{ status: 'pending', by_email: false }]);

done();
