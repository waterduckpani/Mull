create or replace function public.record_offsets(offsets jsonb)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  me        uuid := auth.uid();
  item      jsonb;
  pending   jsonb := '[]'::jsonb;
  balance   jsonb := '{}'::jsonb;
  held      public.settlements%rowtype;
  row_id    uuid;
  grp       uuid;
  from_seat uuid;
  to_seat   uuid;
  amt       integer;
  from_user uuid;
  to_user   uuid;
  other     text;
  written   integer := 0;
begin
  if me is null then
    raise exception 'sign in first' using errcode = '42501';
  end if;
  if jsonb_typeof(offsets) is distinct from 'array' or jsonb_array_length(offsets) > 500 then
    raise exception 'offsets come as a list of at most 500' using errcode = '22023';
  end if;

  -- All offset writers acquire their affected ledgers in one order. The
  -- balance checks below then see offsets committed by the preceding phone.
  perform g.id from public.groups g
    where g.id in (select (value ->> 'group_id')::uuid from jsonb_array_elements(offsets))
      and public.is_member(g.id)
    order by g.id for update;
  for item in select value from jsonb_array_elements(offsets) loop
    row_id    := (item ->> 'id')::uuid;
    grp       := (item ->> 'group_id')::uuid;
    from_seat := (item ->> 'from_member_id')::uuid;
    to_seat   := (item ->> 'to_member_id')::uuid;
    amt       := (item ->> 'amount')::integer;
    if row_id is null or grp is null or from_seat is null or to_seat is null
       or amt is null or amt <= 0 or from_seat = to_seat then
      raise exception 'an offset needs an id, a group, two seats and an amount' using errcode = '22023';
    end if;
    if not public.is_member(grp) then
      raise exception 'you are not in that group' using errcode = '42501';
    end if;

    select m.user_id into from_user from public.members m where m.id = from_seat and m.group_id = grp;
    if not found then
      raise exception 'both ends of an offset have to be in its group' using errcode = '23503';
    end if;
    select m.user_id into to_user from public.members m where m.id = to_seat and m.group_id = grp;
    if not found then
      raise exception 'both ends of an offset have to be in its group' using errcode = '23503';
    end if;
    if from_user is null or to_user is null or from_user = to_user then
      raise exception 'this is for offsets between two people on Mull' using errcode = '22023';
    end if;
    if me is distinct from from_user and me is distinct from to_user then
      raise exception 'an offset has to be yours' using errcode = '42501';
    end if;

    -- Sent again after a reply that never arrived. Already checked as part of
    -- a balanced set, so it takes no part in this one.
    select * into held from public.settlements s where s.id = row_id;
    if found then
      if held.group_id <> grp or held.from_member_id <> from_seat or held.to_member_id <> to_seat
         or held.amount <> amt or not held.is_offset then
        raise exception 'that id belongs to a different payment' using errcode = '23505';
      end if;
      continue;
    end if;

    other := case when from_user = me then to_user else from_user end::text;
    balance := jsonb_set(
      balance,
      array[other],
      to_jsonb(coalesce((balance ->> other)::bigint, 0) + case when from_user = me then amt else -amt end)
    );
    pending := pending || jsonb_build_array(item);
  end loop;

  if exists (select 1 from jsonb_each_text(balance) b where b.value::bigint <> 0) then
    raise exception 'a net-off has to cancel by the same amount both ways' using errcode = '23514';
  end if;

  if exists (
    with requested as (
      select group_id, from_member_id f, to_member_id t, sum(amount) amount
        from jsonb_to_recordset(pending) as p(group_id uuid, from_member_id uuid, to_member_id uuid, amount integer)
       group by group_id, from_member_id, to_member_id
    )
    select 1 from requested r where r.amount >
      coalesce((select sum(case when e.payer_member_id = r.t then s.amount else -s.amount end)
        from public.expense_shares s join public.expenses e on e.id = s.expense_id
        where e.group_id = r.group_id and e.deleted_at is null and
          ((e.payer_member_id = r.t and s.member_id = r.f) or (e.payer_member_id = r.f and s.member_id = r.t))), 0)
      - coalesce((select sum(case when t.from_member_id = r.f then t.amount else -t.amount end)
        from public.settlements t where t.group_id = r.group_id and t.deleted_at is null and
          ((t.from_member_id = r.f and t.to_member_id = r.t and t.status in ('confirmed','pending')) or
           (t.from_member_id = r.t and t.to_member_id = r.f and t.status = 'confirmed'))), 0)
  ) then raise exception 'offset exceeds the open balance' using errcode = 'P4090'; end if;

  perform set_config('mull.netting', 'on', true);
  for item in select value from jsonb_array_elements(pending) loop
    insert into public.settlements
      (id, group_id, from_member_id, to_member_id, amount, status, is_offset,
       claimed_by, claimed_at, confirmed_at, confirmed_by)
    values (
      (item ->> 'id')::uuid, (item ->> 'group_id')::uuid,
      (item ->> 'from_member_id')::uuid, (item ->> 'to_member_id')::uuid,
      (item ->> 'amount')::integer, 'confirmed', true,
      me, coalesce((item ->> 'claimed_at')::timestamptz, now()), now(), me
    );
    written := written + 1;
  end loop;
  perform set_config('mull.netting', '', true);
  return written;
end;
$$;
