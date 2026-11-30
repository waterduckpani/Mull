-- Poker groups.
--
-- A poker group is an ordinary group with settings in `groups.poker`. Its
-- games, the buy-ins logged in them and the stacks counted at the end are
-- three tables kept the way expenses are: readable and writable by the
-- group's members, soft-deleted, and bumping the group's revision so every
-- phone pulls. A finished game is written into the ledger as ordinary
-- expenses (one per winner) carrying `game_id`, so member_balance, reminders,
-- leaving and settling read it with no change here.
--
-- `groups.kind` stays 'group' on purpose: older app versions parse kind, and
-- see a poker group as a normal group whose results are normal expenses.
-- See app/docs/superpowers/specs/2026-11-29-poker-design.md.

alter type public.notice_kind add value if not exists 'game_finished';

alter table public.groups add column if not exists poker jsonb;

create table if not exists public.poker_games (
  id               uuid primary key default gen_random_uuid(),
  group_id         uuid not null references public.groups(id) on delete cascade,
  name             text not null check (length(name) between 1 and 80),
  started_at       timestamptz not null default now(),
  ended_at         timestamptz,
  buy_in           integer not null check (buy_in > 0),
  chips_per_buy_in integer not null check (chips_per_buy_in > 0),
  chip_set         jsonb not null default '[]',
  gap_split        integer not null default 0,
  -- A seat, not an account: whoever started it may not be on Mull by the
  -- time anyone looks. Cascades with the seat, like the rest of its history.
  started_by       uuid references public.members(id) on delete set null,
  created_by       uuid not null default auth.uid() references public.profiles(id),
  created_at       timestamptz not null default now(),
  deleted_at       timestamptz
);

create table if not exists public.poker_buyins (
  id         uuid primary key default gen_random_uuid(),
  group_id   uuid not null references public.groups(id) on delete cascade,
  game_id    uuid not null references public.poker_games(id) on delete cascade,
  member_id  uuid not null references public.members(id) on delete cascade,
  amount     integer not null check (amount > 0),
  at         timestamptz not null default now(),
  logged_by  uuid references public.members(id) on delete set null,
  deleted_at timestamptz
);

-- The id is derived from the game and the seat on the phone, so two phones
-- counting the same stack write one row.
create table if not exists public.poker_cashouts (
  id         uuid primary key,
  group_id   uuid not null references public.groups(id) on delete cascade,
  game_id    uuid not null references public.poker_games(id) on delete cascade,
  member_id  uuid not null references public.members(id) on delete cascade,
  chips      integer not null check (chips >= 0),
  breakdown  jsonb,
  at         timestamptz not null default now(),
  logged_by  uuid references public.members(id) on delete set null,
  deleted_at timestamptz
);

alter table public.expenses add column if not exists game_id uuid references public.poker_games(id);

create index if not exists poker_games_group_idx on public.poker_games (group_id) where deleted_at is null;
create index if not exists poker_buyins_game_idx on public.poker_buyins (game_id) where deleted_at is null;
create index if not exists poker_cashouts_game_idx on public.poker_cashouts (game_id) where deleted_at is null;
create index if not exists poker_buyins_group_idx on public.poker_buyins (group_id) where deleted_at is null;
create index if not exists poker_cashouts_group_idx on public.poker_cashouts (group_id) where deleted_at is null;

-- ------------------------------------------------------- rows belong together

-- RLS checks the row's group. This checks that the game and the seats it
-- names are in that same group, so a member of one group cannot hang a
-- buy-in for somebody's seat elsewhere off a game they can see.
create or replace function public.poker_same_group()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  r jsonb := to_jsonb(new);
begin
  if tg_table_name <> 'poker_games'
     and not exists (select 1 from public.poker_games g where g.id = (r ->> 'game_id')::uuid and g.group_id = new.group_id) then
    raise exception 'that game is not in this group' using errcode = '42501';
  end if;
  if (r ->> 'member_id') is not null
     and not exists (select 1 from public.members m where m.id = (r ->> 'member_id')::uuid and m.group_id = new.group_id) then
    raise exception 'that seat is not in this group' using errcode = '42501';
  end if;
  if (r ->> 'started_by') is not null
     and not exists (select 1 from public.members m where m.id = (r ->> 'started_by')::uuid and m.group_id = new.group_id) then
    raise exception 'that seat is not in this group' using errcode = '42501';
  end if;
  return new;
end;
$$;

-- ------------------------------------------------------------- per table

do $$
declare
  t text;
begin
  foreach t in array array['poker_games', 'poker_buyins', 'poker_cashouts'] loop
    execute format('alter table public.%I enable row level security', t);

    execute format('drop policy if exists %I on public.%I', t || '_read', t);
    execute format('create policy %I on public.%I for select to authenticated
                      using (public.is_member(group_id) or public.is_group_creator(group_id))', t || '_read', t);
    execute format('drop policy if exists %I on public.%I', t || '_insert', t);
    execute format('create policy %I on public.%I for insert to authenticated
                      with check (public.is_member(group_id) or public.is_group_creator(group_id))', t || '_insert', t);
    execute format('drop policy if exists %I on public.%I', t || '_update', t);
    execute format('create policy %I on public.%I for update to authenticated
                      using (public.is_member(group_id) or public.is_group_creator(group_id))
                      with check (public.is_member(group_id) or public.is_group_creator(group_id))', t || '_update', t);

    -- Nothing is ever hard-deleted: a balance that silently changes is a
    -- balance nobody trusts.
    execute format('revoke all on public.%I from anon, authenticated', t);
    execute format('grant select, insert on public.%I to authenticated', t);

    execute format('drop trigger if exists bump_group_rev on public.%I', t);
    execute format('create trigger bump_group_rev after insert or update or delete on public.%I
                      for each row execute function public.bump_group_rev()', t);

    execute format('drop trigger if exists pin_columns on public.%I', t);
    execute format('create trigger pin_columns before update on public.%I
                      for each row execute function public.pin_columns(''id'', ''group_id'')', t);

    execute format('drop trigger if exists poker_same_group on public.%I', t);
    execute format('create trigger poker_same_group before insert or update on public.%I
                      for each row execute function public.poker_same_group()', t);
  end loop;
end;
$$;

-- Every column an upsert sends needs an UPDATE grant, or the whole upsert
-- fails, not just that column.
grant update (id, group_id, name, started_at, ended_at, buy_in, chips_per_buy_in, chip_set, gap_split,
              started_by, deleted_at)
  on public.poker_games to authenticated;
grant update (id, group_id, game_id, member_id, amount, at, logged_by, deleted_at)
  on public.poker_buyins to authenticated;
grant update (id, group_id, game_id, member_id, chips, breakdown, at, logged_by, deleted_at)
  on public.poker_cashouts to authenticated;
grant update (game_id) on public.expenses to authenticated;
grant update (poker) on public.groups to authenticated;

-- ----------------------------------------- only an admin changes the chips

create or replace function public.guard_group_identity()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.name is not distinct from old.name
     and new.icon is not distinct from old.icon
     and new.poker is not distinct from old.poker
     and new.deleted_at is not distinct from old.deleted_at then
    return new;                        -- the wholesale push lands here
  end if;
  if not public.is_group_admin(new.id) then
    raise exception 'only an admin can rename, re-badge or delete a group'
      using errcode = '42501';
  end if;
  return new;
end;
$$;

-- ------------------------------------- one "game finished" per person, ever

-- Any player can finish a game, so two phones can finish the same one before
-- either has heard from the other. Their result rows already land on each
-- other (the ids come from the game and the winner); this does the same for
-- the notice. The rest is notify() exactly as 20260922140000 left it.
create or replace function public.notify(
  target_group uuid,
  recipients   uuid[],
  notice       public.notice_kind,
  title        text,
  body         text default '',
  amount       integer default null
)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  sent integer;
begin
  if auth.uid() is null then
    raise exception 'sign in first' using errcode = '42501';
  end if;
  if target_group is not null
     and not (public.is_member(target_group) or public.is_group_creator(target_group)) then
    raise exception 'you are not in that group' using errcode = '42501';
  end if;
  if notice = 'reminder' then
    raise exception 'reminders go through send_reminder, which counts them'
      using errcode = '42501';
  end if;
  if coalesce(array_length(recipients, 1), 0) > 50 then
    raise exception 'too many recipients' using errcode = '22023';
  end if;

  if (select count(*) from public.notices n
       where n.actor_id = auth.uid()
         and n.created_at > now() - interval '1 hour') >= 300 then
    return 0;
  end if;

  with delivered as (
    insert into public.notices (recipient_id, actor_id, kind, group_id, title, body, amount)
    select distinct r, auth.uid(), notify.notice, notify.target_group,
           left(notify.title, 140), left(coalesce(notify.body, ''), 280), notify.amount
      from unnest(recipients) as r
     where r is distinct from auth.uid()
       and (
         (notify.target_group is not null and exists (
            select 1 from public.members m
             where m.group_id = notify.target_group and m.user_id = r
         ))
         or (notify.target_group is null and public.shares_a_group(r))
       )
       -- Said once. The inbox index covers (recipient_id, created_at).
       and not exists (
         select 1 from public.notices d
          where d.recipient_id = r
            and d.created_at > now() - interval '2 minutes'
            and d.actor_id = auth.uid()
            and d.kind = notify.notice
            and d.group_id is not distinct from notify.target_group
            and d.title = left(notify.title, 140)
            and d.body = left(coalesce(notify.body, ''), 280)
       )
       -- A game's result is said once, whichever phone finished it.
       and not (notify.notice = 'game_finished' and exists (
         select 1 from public.notices d
          where d.recipient_id = r
            and d.created_at > now() - interval '12 hours'
            and d.kind = 'game_finished'
            and d.group_id is not distinct from notify.target_group
            and d.title = left(notify.title, 140)
            and d.body = left(coalesce(notify.body, ''), 280)
       ))
    returning 1
  )
  select count(*) into sent from delivered;
  return sent;
end;
$$;

revoke all on function public.notify(uuid, uuid[], public.notice_kind, text, text, integer) from public, anon;
grant execute on function public.notify(uuid, uuid[], public.notice_kind, text, text, integer) to authenticated;
