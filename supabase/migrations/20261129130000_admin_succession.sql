-- A group always has an admin who is still on Mull, if anyone in it is.
--
-- Being an admin is a role on a seat, and checked as "your seat, with
-- role = admin" (is_group_admin). When the person goes, the role stays on a
-- seat nobody holds any more:
--
--   * Deleting your account nulls members.user_id through the foreign key and
--     leaves role = 'admin' behind. Nobody can be that seat, so nobody can
--     rename the group, add people or remove anyone, ever.
--   * leave_group() counted those ghost admins as "admins left", so the last
--     real admin could leave a group that already had one, with nobody in
--     charge afterwards.
--   * A lone admin who left a group of placeholders kept the role on the
--     seat they left; anyone who claimed a placeholder later had no admin.
--
-- So one rule, held in one place: after any seat changes hands, changes role
-- or goes, if the group has no admin who is on Mull and someone in it is, the
-- person who has been in the group longest becomes its admin, and the role
-- comes off the seats nobody holds. Longest rather than random so everyone
-- can tell in advance who it will be.
--
-- leave_group() still asks the last real admin to hand over first (the app
-- has a screen for that choice); it now counts only admins who are on Mull.

-- ------------------------------------------------------------- the rule

create or replace function public.ensure_live_admin(target uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  heir uuid;
begin
  if not exists (
    select 1 from public.members m
     where m.group_id = target and m.role = 'admin' and m.user_id is not null
  ) then
    select m.id into heir from public.members m
     where m.group_id = target and m.user_id is not null and m.removed_at is null
     order by m.created_at, m.id
     limit 1;
    if heir is null then
      return;                          -- nobody on Mull left to hand it to
    end if;
  end if;

  perform set_config('mull.succession', target::text, true);
  if heir is not null then
    update public.members set role = 'admin' where id = heir;
  end if;
  -- With someone on Mull running the group, a seat nobody holds is no admin.
  update public.members set role = 'member'
   where group_id = target and role = 'admin' and user_id is null;
  perform set_config('mull.succession', '', true);
end;
$$;

revoke all on function public.ensure_live_admin(uuid) from public, anon, authenticated;

create or replace function public.keep_a_live_admin()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if tg_op = 'DELETE' then
    perform public.ensure_live_admin(old.group_id);
  else
    perform public.ensure_live_admin(new.group_id);
  end if;
  return null;
end;
$$;

revoke all on function public.keep_a_live_admin() from public, anon, authenticated;

-- After, so it sees the row as it landed, including a user_id nulled by the
-- profile's foreign key when an account is deleted.
drop trigger if exists keep_a_live_admin on public.members;
create trigger keep_a_live_admin
  after update of user_id, role or delete on public.members
  for each row
  when (pg_trigger_depth() < 3)
  execute function public.keep_a_live_admin();

-- ----------------------------------------------------- guard_member_role

-- Based on 20260920180000's body, which is live. Two changes: the
-- succession above may move the role without anyone's say, because by then
-- there is nobody left who could give it; and "admins left" counts only
-- admins who are on Mull.
--
-- The succession switch is honoured only from inside another trigger (the
-- trigger above) or with no signed-in user (this migration's backfill). A
-- session that sets it by hand is still judged like anyone else.
create or replace function public.guard_member_role()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  admins_left integer;
begin
  if coalesce(current_setting('mull.succession', true), '') = new.group_id::text
     and (pg_trigger_depth() > 1 or auth.uid() is null) then
    return new;
  end if;

  if tg_op = 'INSERT' then
    -- The wholesale push lands here, because an upsert runs this branch for
    -- rows it is about to update. Re-sending a seat with the role it already
    -- has is not adding an admin.
    if exists (
      select 1 from public.members m
       where m.id = new.id and m.role = new.role
    ) then
      return new;
    end if;

    -- The first seat in a brand new group is its creator's, and there is
    -- nobody to have granted it anything yet.
    if new.role = 'admin'
       and not public.is_group_admin(new.group_id)
       and not exists (
         select 1 from public.groups g
          where g.id = new.group_id and g.created_by = auth.uid()
       ) then
      raise exception 'only an admin can add an admin' using errcode = '42501';
    end if;
    return new;
  end if;

  if new.role is not distinct from old.role then
    return new;                        -- the wholesale push lands here
  end if;

  if not public.is_group_admin(new.group_id) then
    raise exception 'only an admin can change who runs a group'
      using errcode = '42501';
  end if;

  if old.role = 'admin' and new.role <> 'admin' then
    select count(*) into admins_left
      from public.members m
     where m.group_id = old.group_id and m.role = 'admin' and m.id <> old.id
       and m.user_id is not null;
    if admins_left = 0 then
      raise exception 'a group needs at least one admin'
        using errcode = '23514';
    end if;
  end if;

  return new;
end;
$$;

-- ----------------------------------------------------------- leave_group

-- Based on 20261027100000's body, which is live. Only admins who are on Mull
-- count as admins left.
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

  select count(*) into admins_left from public.members m
   where m.group_id = target_group and m.role = 'admin' and m.id <> seat.id
     and m.user_id is not null;
  if seat.role = 'admin' and admins_left = 0 and exists (
    select 1 from public.members m
     where m.group_id = target_group and m.id <> seat.id and m.user_id is not null
  ) then
    raise exception 'make someone else an admin before leaving' using errcode = '23514';
  end if;

  if not exists (select 1 from public.expenses e where e.payer_member_id = seat.id)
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
revoke all on function public.leave_group(uuid) from public, anon;
grant execute on function public.leave_group(uuid) to authenticated;

-- -------------------------------------------------------------- backfill

-- Every group already stranded by a deleted or departed admin.
do $$
declare
  g uuid;
begin
  for g in
    select distinct m.group_id from public.members m
     where m.user_id is not null
       and not exists (
         select 1 from public.members a
          where a.group_id = m.group_id and a.role = 'admin' and a.user_id is not null
       )
  loop
    perform public.ensure_live_admin(g);
  end loop;
end;
$$;
