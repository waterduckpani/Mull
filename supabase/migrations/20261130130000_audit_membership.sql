create or replace function public.leave_group(target_group uuid)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  seat public.members%rowtype;
  admins_left integer;
  outcome text;
begin
  if me is null then
    raise exception 'sign in first' using errcode = '42501';
  end if;

  perform 1 from public.groups where id = target_group for update;
  select * into seat from public.members
   where group_id = target_group and user_id = me
   for update;
  if not found then
    -- Already out, possibly by an older build that left the creator behind.
    -- Letting go of the group is still what was asked for.
    perform public.forget_created_group(target_group, me);
    return 'not_member';
  end if;

  if exists (select 1 from public.groups g where g.id = target_group and g.kind = 'direct') then
    raise exception 'a one-to-one ledger is deleted, not left' using errcode = '22023';
  end if;

  if exists (
    select 1 from public.settlements t
     where t.group_id = target_group and t.deleted_at is null and t.status = 'pending'
       and t.to_member_id = seat.id
  ) then
    raise exception 'a payment to you is still waiting for you to confirm it' using errcode = '23514';
  end if;

  if exists (select 1 from public.poker_buyins b join public.poker_games g on g.id = b.game_id
              where b.member_id = seat.id and b.deleted_at is null and g.deleted_at is null and g.ended_at is null) then
    raise exception 'finish the current game first' using errcode = '23514';
  end if;

  select count(*) into admins_left from public.members m
   where m.group_id = target_group and m.role = 'admin' and m.id <> seat.id
     and m.user_id is not null;
  if seat.role = 'admin' and admins_left = 0 and exists (
    select 1 from public.members m
     where m.group_id = target_group and m.id <> seat.id and m.user_id is not null
  ) then
    raise exception 'make someone else an admin before leaving' using errcode = '23514';
  end if;

  if not exists (select 1 from public.poker_buyins b where seat.id in (b.member_id, b.logged_by))
     and not exists (select 1 from public.poker_cashouts c where seat.id in (c.member_id, c.logged_by))
     and not exists (select 1 from public.poker_games g where g.started_by = seat.id)
     and not exists (select 1 from public.expenses e where e.payer_member_id = seat.id)
     and not exists (select 1 from public.expense_shares s where s.member_id = seat.id)
     and not exists (select 1 from public.settlements t where t.from_member_id = seat.id or t.to_member_id = seat.id)
     and not exists (select 1 from public.recurring_expenses r where r.payer_member_id = seat.id)
     and not exists (select 1 from public.recurring_shares r where r.member_id = seat.id) then
    delete from public.members where id = seat.id;
    outcome := 'deleted';
  else
    perform set_config('mull.leaving', seat.id::text, true);
    update public.members m
       set user_id = null,
           name = coalesce(nullif(trim((select p.name from public.profiles p where p.id = me)), ''), m.name),
           upi_id = (select p.upi_id from public.profiles p where p.id = me),
           left_by = me,
           role = case when admins_left > 0 then 'member'::public.member_role else m.role end
     where m.id = seat.id;
    perform set_config('mull.leaving', '', true);
    outcome := 'detached';
  end if;

  perform public.forget_created_group(target_group, me);
  return outcome;
end;
$$;

create or replace function public.remove_member(target_member uuid)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  me uuid := auth.uid();
  seat public.members%rowtype;
begin
  if me is null then
    raise exception 'sign in first' using errcode = '42501';
  end if;

  select * into seat from public.members where id = target_member for update;
  if not found then
    return 'not_found';
  end if;
  if seat.removed_at is not null then
    return 'removed';
  end if;

  if not exists (
    select 1 from public.members m
     where m.group_id = seat.group_id and m.user_id = me and m.role = 'admin'
  ) then
    raise exception 'only an admin can take someone out of a group' using errcode = '42501';
  end if;

  if exists (select 1 from public.groups g where g.id = seat.group_id and g.kind = 'direct') then
    raise exception 'a one-to-one ledger has nobody to remove' using errcode = '22023';
  end if;

  if exists (select 1 from public.poker_buyins b join public.poker_games g on g.id = b.game_id
              where b.member_id = seat.id and b.deleted_at is null and g.deleted_at is null and g.ended_at is null) then
    raise exception 'finish the current game first' using errcode = '23514';
  end if;

  if seat.user_id is not null then
    raise exception 'someone on Mull leaves a group themselves' using errcode = '23514';
  end if;

  if exists (
    select 1 from public.settlements t
     where t.group_id = seat.group_id and t.deleted_at is null and t.status = 'pending'
       and seat.id in (t.from_member_id, t.to_member_id)
  ) then
    raise exception 'a payment with them is still waiting to be confirmed' using errcode = '23514';
  end if;

  if exists (
    select 1 from public.recurring_expenses r
     where r.group_id = seat.group_id and r.deleted_at is null
       and (r.payer_member_id = seat.id
            or exists (select 1 from public.recurring_shares s
                        where s.recurring_id = r.id and s.member_id = seat.id and s.amount > 0))
  ) then
    raise exception 'they are in a repeating expense' using errcode = '23514';
  end if;

  -- What each other seat owes them (positive) or they owe it, as Group.pairBalance
  -- counts it: a share of a bill someone else paid is a debt to the payer, and a
  -- confirmed payment from A to B cancels that much of what A owed B.
  if exists (
    with flows (debtor, creditor, amount) as (
      select s.member_id, e.payer_member_id, s.amount
        from public.expense_shares s
        join public.expenses e on e.id = s.expense_id
       where e.group_id = seat.group_id and e.deleted_at is null
         and s.member_id <> e.payer_member_id
      union all
      select t.to_member_id, t.from_member_id, t.amount
        from public.settlements t
       where t.group_id = seat.group_id and t.deleted_at is null and t.status = 'confirmed'
    )
    select 1
      from flows
     where seat.id in (debtor, creditor)
     group by case when creditor = seat.id then debtor else creditor end
    having sum(case when creditor = seat.id then amount else -amount end) <> 0
  ) then
    raise exception 'settle up with them first' using errcode = '23514';
  end if;

  perform set_config('mull.removing', seat.id::text, true);
  update public.members
     set removed_at = now(), email = null, phone = null
   where id = seat.id;
  perform set_config('mull.removing', '', true);
  return 'removed';
end;
$$;

create or replace function public.is_seated(target uuid, who uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.members m
     join public.groups g on g.id = m.group_id and g.deleted_at is null
     where m.group_id = target and m.user_id = who and m.removed_at is null
  );
$$;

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

  if exists (select 1 from public.group_links_off o where o.group_id = g.id) then
    return json_build_object('kind', 'group', 'off', true, 'group_id', g.id, 'group', '', 'name', '');
  end if;
  return json_build_object(
    'kind', 'group',
    'group_id', g.id,
    'group', g.name,
    'name', coalesce(owner_name, 'Someone on Mull'),
    'off', false,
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

-- A second live table cannot be routed unambiguously by the app. Existing
-- conflicts require reconciliation before this index can be deployed.
create unique index poker_one_live_game on public.poker_games(group_id)
  where deleted_at is null and ended_at is null;

-- Tie result rows to a game in their own ledger, including legacy writers.
create unique index poker_game_group_key on public.poker_games(id, group_id);
alter table public.expenses add constraint poker_expense_group_fk
  foreign key (game_id, group_id) references public.poker_games(id, group_id) not valid;
