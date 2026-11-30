-- Links and QR codes: add a friend, or join a group, in one tap.
--
-- Typing someone's email was the only way to reach them, and it was the
-- slowest part of starting a group. Now everyone has a link
-- (www.mullapp.in/i/<code>) and the same link as a QR code: send it on
-- WhatsApp or hold up your phone. Opening it and tapping Add makes you
-- friends at once. Sharing the link was the consent that an accepted
-- request used to stand for, and the tap on the other end is the other half.
--
-- A group has links too, one per member, so whoever shares it is known:
-- opening it puts you in the group and makes you friends with that person
-- (not with everyone in it). If the group already has a seat waiting for you
-- (a "not on Mull" Rahul with history, or the seat you left), you may take
-- it yourself — Bharat's call, 2026-11-29, over admin approval.
--
-- What keeps it safe:
--   * Codes are 10 characters from 31 (≈50 bits) and lookups are capped per
--     account per day, so they cannot be guessed.
--   * Anyone can reset their link, and an admin can reset a group's links or
--     turn them off. A reset link stops working at once.
--   * Blocks hold: a link between two people who blocked each other reads as
--     gone, the same answer as a code that never existed.
--   * Nothing here is reachable by the client except through these
--     functions; the table itself is invisible to it.

-- ------------------------------------------------------------- the table

create table if not exists public.invite_links (
  code        text primary key,
  owner_id    uuid not null references public.profiles(id) on delete cascade,
  -- Null for your own link; set for your link to a group.
  group_id    uuid references public.groups(id) on delete cascade,
  created_at  timestamptz not null default now(),
  revoked_at  timestamptz
);

create unique index if not exists invite_links_one_live_friend
  on public.invite_links (owner_id) where group_id is null and revoked_at is null;
create unique index if not exists invite_links_one_live_group
  on public.invite_links (group_id, owner_id) where group_id is not null and revoked_at is null;
create index if not exists invite_links_group_idx on public.invite_links (group_id) where group_id is not null;

alter table public.invite_links enable row level security;
revoke all on public.invite_links from anon, authenticated;

-- A group whose admin has turned its links off. Presence is the switch.
create table if not exists public.group_links_off (
  group_id   uuid primary key references public.groups(id) on delete cascade,
  turned_off_by uuid references public.profiles(id) on delete set null,
  created_at timestamptz not null default now()
);
alter table public.group_links_off enable row level security;
revoke all on public.group_links_off from anon, authenticated;

-- Every lookup, so codes cannot be guessed by trying them. Pruned as it goes.
create table if not exists public.invite_lookups (
  user_id uuid not null references public.profiles(id) on delete cascade,
  at      timestamptz not null default now()
);
create index if not exists invite_lookups_user_idx on public.invite_lookups (user_id, at);
alter table public.invite_lookups enable row level security;
revoke all on public.invite_lookups from anon, authenticated;

-- A one-time pass for accept_invite_link to seat you in a group you are
-- not an admin of: written and removed inside that one call, for that one
-- transaction. A table the app cannot touch rather than a session setting,
-- so it cannot be forged from any session.
create table if not exists public.seat_passes (
  group_id uuid not null,
  user_id  uuid not null,
  tx       bigint not null default txid_current()
);
alter table public.seat_passes enable row level security;
revoke all on public.seat_passes from anon, authenticated;

alter type public.notice_kind add value if not exists 'friend_added';

-- ------------------------------------------------------------- internals

-- No 0/O, 1/l/I: these get read off screens and typed.
create or replace function public.new_invite_code()
returns text
language plpgsql
volatile
set search_path = public, extensions
as $$
declare
  alphabet constant text := 'abcdefghijkmnpqrstuvwxyz23456789';
  bytes bytea := extensions.gen_random_bytes(10);
  out text := '';
  i int;
begin
  for i in 0..9 loop
    out := out || substr(alphabet, (get_byte(bytes, i) % 31) + 1, 1);
  end loop;
  return out;
end;
$$;
revoke all on function public.new_invite_code() from public, anon, authenticated;

-- The live code for (owner, group), made if there is none.
create or replace function public.live_invite_code(who uuid, target uuid)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  found_code text;
begin
  select l.code into found_code from public.invite_links l
   where l.owner_id = who and l.group_id is not distinct from target and l.revoked_at is null;
  if found_code is not null then
    return found_code;
  end if;
  loop
    begin
      insert into public.invite_links (code, owner_id, group_id)
      values (public.new_invite_code(), who, target)
      returning code into found_code;
      return found_code;
    exception when unique_violation then
      -- Either the code was taken (try another) or a parallel call just made
      -- this person's live link (use it).
      select l.code into found_code from public.invite_links l
       where l.owner_id = who and l.group_id is not distinct from target and l.revoked_at is null;
      if found_code is not null then
        return found_code;
      end if;
    end;
  end loop;
end;
$$;
revoke all on function public.live_invite_code(uuid, uuid) from public, anon, authenticated;

create or replace function public.count_invite_lookup()
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  delete from public.invite_lookups
   where user_id = auth.uid() and at < now() - interval '1 day';
  if (select count(*) from public.invite_lookups where user_id = auth.uid()) >= 60 then
    raise exception 'too many links opened today, try again tomorrow' using errcode = '54000';
  end if;
  insert into public.invite_lookups (user_id) values (auth.uid());
end;
$$;
revoke all on function public.count_invite_lookup() from public, anon, authenticated;

create or replace function public.is_seated(target uuid, who uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.members m
     where m.group_id = target and m.user_id = who and m.removed_at is null
  );
$$;
revoke all on function public.is_seated(uuid, uuid) from public, anon, authenticated;

-- Makes two people friends, whatever state they were in. Internal.
create or replace function public.befriend(a uuid, b uuid)
returns boolean                       -- true if they were not friends before
language plpgsql
security definer
set search_path = public
as $$
declare
  existing public.friendships%rowtype;
begin
  select * into existing from public.friendships f
   where f.addressee_id is not null
     and least(f.requester_id, f.addressee_id) = least(a, b)
     and greatest(f.requester_id, f.addressee_id) = greatest(a, b);
  if found then
    if existing.status = 'accepted' then
      return false;
    end if;
    update public.friendships set status = 'accepted', responded_at = now() where id = existing.id;
    return true;
  end if;
  insert into public.friendships (requester_id, addressee_id, status, responded_at)
  values (a, b, 'accepted', now());
  return true;
end;
$$;
revoke all on function public.befriend(uuid, uuid) from public, anon, authenticated;

-- ----------------------------------------------------- your own link

create or replace function public.my_invite_link()
returns text
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null then
    raise exception 'sign in first' using errcode = '42501';
  end if;
  return public.live_invite_code(auth.uid(), null);
end;
$$;
revoke all on function public.my_invite_link() from public, anon;
grant execute on function public.my_invite_link() to authenticated;

create or replace function public.reset_my_invite_link()
returns text
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null then
    raise exception 'sign in first' using errcode = '42501';
  end if;
  update public.invite_links set revoked_at = now()
   where owner_id = auth.uid() and group_id is null and revoked_at is null;
  return public.live_invite_code(auth.uid(), null);
end;
$$;
revoke all on function public.reset_my_invite_link() from public, anon;
grant execute on function public.reset_my_invite_link() to authenticated;

-- ---------------------------------------------------- a group's links

-- Your link to a group you are in: {code, off, admin}. code is null while
-- an admin has links turned off.
create or replace function public.group_invite_link(target uuid)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  off boolean;
begin
  if auth.uid() is null or not public.is_seated(target, auth.uid()) then
    raise exception 'not in this group' using errcode = '42501';
  end if;
  if exists (select 1 from public.groups g where g.id = target and g.kind = 'direct') then
    raise exception 'a one-to-one ledger has no link' using errcode = '22023';
  end if;
  off := exists (select 1 from public.group_links_off o where o.group_id = target);
  return json_build_object(
    'code', case when off then null else public.live_invite_code(auth.uid(), target) end,
    'off', off,
    'admin', public.is_group_admin(target)
  );
end;
$$;
revoke all on function public.group_invite_link(uuid) from public, anon;
grant execute on function public.group_invite_link(uuid) to authenticated;

-- Admin only. Off stops every member's link to this group from working;
-- on brings the same links back.
create or replace function public.set_group_links(target uuid, turn_on boolean)
returns json
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.is_group_admin(target) then
    raise exception 'only an admin can change the group''s links' using errcode = '42501';
  end if;
  if turn_on then
    delete from public.group_links_off where group_id = target;
  else
    insert into public.group_links_off (group_id, turned_off_by) values (target, auth.uid())
    on conflict (group_id) do nothing;
  end if;
  return public.group_invite_link(target);
end;
$$;
revoke all on function public.set_group_links(uuid, boolean) from public, anon;
grant execute on function public.set_group_links(uuid, boolean) to authenticated;

-- Admin only. Every link to this group stops working; members get new ones
-- the next time they open theirs.
create or replace function public.reset_group_links(target uuid)
returns json
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.is_group_admin(target) then
    raise exception 'only an admin can reset the group''s links' using errcode = '42501';
  end if;
  update public.invite_links set revoked_at = now()
   where group_id = target and revoked_at is null;
  return public.group_invite_link(target);
end;
$$;
revoke all on function public.reset_group_links(uuid) from public, anon;
grant execute on function public.reset_group_links(uuid) to authenticated;

-- ------------------------------------------------------ opening a link

-- What a link is, before anything is done with it. One of:
--   {kind:'gone'}                       unknown, reset, blocked, or its owner left
--   {kind:'self'}                       your own link
--   {kind:'friend', name, friends}
--   {kind:'group', group_id, group, name, off, member, people:[names], seats:[{id,name}]}
-- `seats` are the ones you may take: hand-added and never claimed, or the
-- one you left yourself.
create or replace function public.open_invite_link(link text)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  l public.invite_links%rowtype;
  owner_name text;
  g public.groups%rowtype;
begin
  if me is null then
    raise exception 'sign in first' using errcode = '42501';
  end if;
  perform public.count_invite_lookup();

  select * into l from public.invite_links
   where code = lower(trim(link)) and revoked_at is null;
  if not found or public.is_blocked_between(me, l.owner_id) then
    return json_build_object('kind', 'gone');
  end if;
  select nullif(trim(p.name), '') into owner_name from public.profiles p where p.id = l.owner_id;

  if l.group_id is null then
    if l.owner_id = me then
      return json_build_object('kind', 'self');
    end if;
    return json_build_object(
      'kind', 'friend',
      'name', coalesce(owner_name, 'Someone on Mull'),
      'friends', exists (
        select 1 from public.friendships f
         where f.status = 'accepted'
           and ((f.requester_id = me and f.addressee_id = l.owner_id)
             or (f.addressee_id = me and f.requester_id = l.owner_id))
      )
    );
  end if;

  select * into g from public.groups where id = l.group_id;
  if not found or g.kind = 'direct' or not public.is_seated(g.id, l.owner_id) then
    return json_build_object('kind', 'gone');
  end if;

  return json_build_object(
    'kind', 'group',
    'group_id', g.id,
    'group', g.name,
    'name', coalesce(owner_name, 'Someone on Mull'),
    'off', exists (select 1 from public.group_links_off o where o.group_id = g.id),
    'member', public.is_seated(g.id, me),
    'people', coalesce((
      select json_agg(coalesce(nullif(trim(p.name), ''), m.name) order by m.created_at, m.id)
        from public.members m
        left join public.profiles p on p.id = m.user_id
       where m.group_id = g.id and m.removed_at is null and (m.user_id is not null or m.left_by is null)
    ), '[]'::json),
    'seats', coalesce((
      select json_agg(json_build_object('id', m.id, 'name', m.name) order by m.created_at, m.id)
        from public.members m
       where m.group_id = g.id and m.user_id is null and m.removed_at is null
         and (m.left_by is null or m.left_by = me)
    ), '[]'::json)
  );
end;
$$;
revoke all on function public.open_invite_link(text) from public, anon;
grant execute on function public.open_invite_link(text) to authenticated;

-- Doing what the link says. `seat` is one of open_invite_link's seats, or
-- null to join as someone new. Returns {kind, group_id?, seat_id?} with kind
-- 'friend' | 'group' | 'gone' | 'self' | 'off'.
create or replace function public.accept_invite_link(link text, seat uuid default null)
returns json
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  my_name text;
  l public.invite_links%rowtype;
  g public.groups%rowtype;
  taken public.members%rowtype;
  new_friend boolean := false;
  seat_id uuid;
begin
  if me is null then
    raise exception 'sign in first' using errcode = '42501';
  end if;
  perform public.count_invite_lookup();

  select * into l from public.invite_links
   where code = lower(trim(link)) and revoked_at is null;
  if not found or public.is_blocked_between(me, l.owner_id) then
    return json_build_object('kind', 'gone');
  end if;
  select coalesce(nullif(trim(p.name), ''), 'Someone') into my_name from public.profiles p where p.id = me;

  -- ---------------------------------------------------------- a person
  if l.group_id is null then
    if l.owner_id = me then
      return json_build_object('kind', 'self');
    end if;
    new_friend := public.befriend(l.owner_id, me);
    if new_friend then
      insert into public.notices (recipient_id, actor_id, kind, title, body)
      values (l.owner_id, me, 'friend_added', my_name || ' added you on Mull', 'From your link.');
    end if;
    -- Seats waiting for this address in the new friend's groups.
    perform public.claim_invitations();
    return json_build_object('kind', 'friend');
  end if;

  -- ----------------------------------------------------------- a group
  select * into g from public.groups where id = l.group_id;
  if not found or g.kind = 'direct' or not public.is_seated(g.id, l.owner_id) then
    return json_build_object('kind', 'gone');
  end if;
  if exists (select 1 from public.group_links_off o where o.group_id = g.id) then
    return json_build_object('kind', 'off');
  end if;

  if l.owner_id <> me then
    new_friend := public.befriend(l.owner_id, me);
  end if;

  select m.id into seat_id from public.members m
   where m.group_id = g.id and m.user_id = me and m.removed_at is null;
  if seat_id is not null then
    return json_build_object('kind', 'group', 'group_id', g.id, 'seat_id', seat_id);
  end if;

  if seat is not null then
    select * into taken from public.members m
     where m.id = seat and m.group_id = g.id and m.user_id is null and m.removed_at is null
       and (m.left_by is null or m.left_by = me)
     for update;
    if not found then
      raise exception 'that seat is not free any more' using errcode = '23514';
    end if;
    -- mull.leaving lets keep_leaver_upi clear left_by when it is your own
    -- seat coming back to you.
    perform set_config('mull.leaving', taken.id::text, true);
    update public.members
       set user_id = me, email = null, phone = null, upi_id = null, left_by = null
     where id = taken.id;
    perform set_config('mull.leaving', '', true);
    seat_id := taken.id;
  else
    insert into public.seat_passes (group_id, user_id) values (g.id, me);
    insert into public.members (group_id, user_id, name, role)
    values (g.id, me, my_name, 'member')
    returning id into seat_id;
    delete from public.seat_passes where group_id = g.id and user_id = me;
    if seat_id is null then
      raise exception 'could not join this group' using errcode = '23514';
    end if;
  end if;

  insert into public.notices (recipient_id, actor_id, kind, group_id, title, body)
  select distinct m.user_id, me, 'added_to_group'::public.notice_kind, g.id,
         my_name || ' joined ' || g.name,
         case when seat is null then 'With a link.' else 'With a link, as ' || taken.name || '.' end
    from public.members m
   where m.group_id = g.id and m.user_id is not null and m.user_id <> me and m.removed_at is null;

  return json_build_object('kind', 'group', 'group_id', g.id, 'seat_id', seat_id);
end;
$$;
revoke all on function public.accept_invite_link(text, uuid) from public, anon;
grant execute on function public.accept_invite_link(text, uuid) to authenticated;

-- -------------------------------------------------- guard_seat_insert

-- Based on 20260929100000's body, which is live. A seat added by
-- accept_invite_link (your own, to a group whose link you opened) is let in.
create or replace function public.guard_seat_insert()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if exists (select 1 from public.members m where m.id = new.id) then
    return new;                        -- an upsert re-sending a seat
  end if;
  if public.is_group_admin(new.group_id) or public.is_group_creator(new.group_id) then
    return new;
  end if;
  if new.user_id = auth.uid() and new.role = 'member' and exists (
    select 1 from public.seat_passes p
     where p.group_id = new.group_id and p.user_id = new.user_id and p.tx = txid_current()
  ) then
    return new;
  end if;
  return null;
end;
$$;
revoke all on function public.guard_seat_insert() from public, anon, authenticated;
