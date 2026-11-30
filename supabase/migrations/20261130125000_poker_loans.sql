-- Chips lent between players at the table, and anyone seating a newcomer
-- while a game is on.
--
-- "Throw me a couple of chips" is how most rebuys happen in a home game:
-- a friend passes over chips from their own stack rather than anyone
-- putting more money in. A loan is a buy-in with a lender. The borrower's
-- stake goes up by it and the lender's comes down, the pot does not change,
-- and the result repays it: the borrower's count has the lender's chips in
-- it. Sorted before the snapshot and finish migrations, which read it.

alter table public.poker_buyins
  add column if not exists lender_member_id uuid references public.members(id) on delete set null;
grant update (lender_member_id) on public.poker_buyins to authenticated;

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
  if (r ->> 'lender_member_id') is not null
     and ((r ->> 'lender_member_id') = (r ->> 'member_id')
          or not exists (select 1 from public.members m where m.id = (r ->> 'lender_member_id')::uuid and m.group_id = new.group_id)) then
    raise exception 'that seat is not in this group' using errcode = '42501';
  end if;
  return new;
end;
$$;

-- Someone new sits down at the table. Whoever is there seats them, as a
-- name with nobody behind it, while a game is on; the rest of the time
-- adding people stays an admin's job. This seat used to be dropped silently
-- from a non-admin, and the old app pushed buy-ins for it for ever.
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
  if new.user_id is null and new.role = 'member' and public.is_member(new.group_id)
     and exists (select 1 from public.poker_games g
                  where g.group_id = new.group_id and g.ended_at is null and g.deleted_at is null) then
    return new;
  end if;
  return null;
end;
$$;
