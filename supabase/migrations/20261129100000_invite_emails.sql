-- Invite emails: telling someone who is not on Mull yet that they were added.
--
-- Until now a friend request to an address with no account, or an email typed
-- into a group seat nobody has claimed, went nowhere: the person only found
-- out if the sender told them. Now one email goes out through Resend, sent by
-- the `invite-email` function, saying who added them and that signing up with
-- that address picks up the group (claim_seats() already matches on email).
--
-- This table decides; the function only renders and sends. Everything that
-- could make Mull a way to spam strangers is checked here, where it is tested:
--   - never to an address that already has an account (they get a push)
--   - never to an address that unsubscribed
--   - one email per address a week, three ever
--   - ten per sender a day
-- The client never learns whether an email went out, so this is no more of an
-- enumeration oracle than send_friend_request() is.

create table if not exists public.invite_emails (
  id         uuid primary key default gen_random_uuid(),
  email      text not null,
  sender_id  uuid not null references public.profiles (id) on delete cascade,
  kind       text not null check (kind in ('friend', 'group')),
  group_id   uuid references public.groups (id) on delete set null,
  created_at timestamptz not null default now(),
  sent_at    timestamptz,
  error      text
);
create index if not exists invite_emails_email_idx on public.invite_emails (email, created_at desc);
create index if not exists invite_emails_sender_idx on public.invite_emails (sender_id, created_at desc);

create table if not exists public.email_optouts (
  email      text primary key,
  created_at timestamptz not null default now()
);

-- Server only. No policies, no grants: RLS on with nothing allowed.
alter table public.invite_emails enable row level security;
alter table public.email_optouts enable row level security;
revoke all on public.invite_emails from anon, authenticated;
revoke all on public.email_optouts from anon, authenticated;

create or replace function public.queue_invite_email(sender uuid, target_email text, invite_kind text, gid uuid)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  address text := lower(trim(target_email));
  invite  uuid;
  fn_url  text;
  secret  text;
begin
  if sender is null or address is null or address !~ '^[^@\s]+@[^@\s.]+\.[^@\s]{2,}$' then
    return null;
  end if;
  if exists (select 1 from public.profiles p where lower(p.email) = address) then
    return null;
  end if;
  if exists (select 1 from public.email_optouts o where o.email = address) then
    return null;
  end if;
  if exists (select 1 from public.invite_emails i
              where i.email = address and i.created_at > now() - interval '7 days') then
    return null;
  end if;
  if (select count(*) from public.invite_emails i where i.email = address) >= 3 then
    return null;
  end if;
  if (select count(*) from public.invite_emails i
       where i.sender_id = sender and i.created_at > now() - interval '1 day') >= 10 then
    return null;
  end if;

  insert into public.invite_emails (email, sender_id, kind, group_id)
  values (address, sender, invite_kind, gid)
  returning id into invite;

  -- The push function's address with its name swapped, so there is no second
  -- URL to keep in the Vault. Same shared secret as push.
  select replace(decrypted_secret, '/functions/v1/push', '/functions/v1/invite-email')
    into fn_url from vault.decrypted_secrets where name = 'push_function_url';
  select decrypted_secret into secret from vault.decrypted_secrets where name = 'push_webhook_secret';
  if fn_url is null or secret is null then
    return invite;
  end if;

  perform net.http_post(
    url := fn_url,
    body := jsonb_build_object('invite_id', invite),
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-mull-push-secret', secret),
    timeout_milliseconds := 8000
  );
  return invite;
exception when others then
  -- An email that could not be queued never fails the friend request or the
  -- group save it rode in on.
  raise warning 'queue_invite_email: %', sqlerrm;
  return null;
end;
$$;

revoke execute on function public.queue_invite_email(uuid, text, text, uuid) from public, anon, authenticated;

-- A friend request to an address with no account yet.
create or replace function public.invite_email_on_friend_request()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.addressee_id is null and new.addressee_email is not null and new.status = 'pending' then
    perform public.queue_invite_email(new.requester_id, new.addressee_email, 'friend', null);
  end if;
  return null;
end;
$$;

drop trigger if exists invite_email_on_friend_request on public.friendships;
create trigger invite_email_on_friend_request
  after insert on public.friendships
  for each row execute function public.invite_email_on_friend_request();

-- An email typed into a group seat nobody has claimed. The sender is whoever
-- made the change; a server-side write (no auth.uid()) sends nothing.
create or replace function public.invite_email_on_seat()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.user_id is null and new.removed_at is null and new.email is not null and auth.uid() is not null
     and (tg_op = 'INSERT' or lower(new.email) is distinct from lower(old.email)) then
    perform public.queue_invite_email(auth.uid(), new.email, 'group', new.group_id);
  end if;
  return null;
end;
$$;

drop trigger if exists invite_email_on_seat on public.members;
create trigger invite_email_on_seat
  after insert or update of email on public.members
  for each row execute function public.invite_email_on_seat();

revoke execute on function public.invite_email_on_friend_request() from public, anon, authenticated;
revoke execute on function public.invite_email_on_seat() from public, anon, authenticated;
