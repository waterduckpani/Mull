-- The schedule and generated bills become visible at one commit. Other
-- phones can retry the same occurrence ID without replacing a later edit.
create function public.post_recurring_occurrences(schedule jsonb, allocation jsonb, bills jsonb)
returns void language plpgsql security invoker set search_path = public as $$
declare
  r public.recurring_expenses;
  e public.expenses;
  bill jsonb;
  existing public.recurring_expenses;
begin
  r := jsonb_populate_record(null::public.recurring_expenses, schedule);
  if jsonb_typeof(bills) is distinct from 'array' or jsonb_array_length(bills) = 0 then
    raise exception 'expected at least one occurrence';
  end if;
  if (select sum(value::integer) from jsonb_each_text(allocation)) is distinct from r.amount::bigint then
    raise exception 'the schedule shares must add up';
  end if;
  perform pg_advisory_xact_lock(hashtextextended(r.id::text, 0));
  select * into existing from public.recurring_expenses where id = r.id for update;
  if found and (existing.group_id <> r.group_id or existing.deleted_at is not null) then
    raise exception 'this schedule is no longer available';
  end if;

  -- The same period again is an edit (the rent went up), not a replay: the
  -- row is applied, and only a newer period on the server wins over it.
  if existing.id is null or existing.last_added_on is null or existing.last_added_on <= r.last_added_on then
    insert into public.recurring_expenses(id,group_id,description,amount,payer_member_id,method,frequency,
      next_due,ends_on,paused,auto_add,last_added_on,anchor_day,created_by)
    values(r.id,r.group_id,r.description,r.amount,r.payer_member_id,r.method,r.frequency,
      r.next_due,r.ends_on,r.paused,r.auto_add,r.last_added_on,r.anchor_day,auth.uid())
    on conflict(id) do update set description=excluded.description, amount=excluded.amount,
      payer_member_id=excluded.payer_member_id, method=excluded.method, frequency=excluded.frequency,
      next_due=excluded.next_due, ends_on=excluded.ends_on, paused=excluded.paused, auto_add=excluded.auto_add,
      last_added_on=excluded.last_added_on, anchor_day=excluded.anchor_day;
    delete from public.recurring_shares where recurring_id = r.id;
    insert into public.recurring_shares(recurring_id,member_id,amount)
      select r.id,key::uuid,value::integer from jsonb_each_text(allocation);
  end if;
  for bill in select value from jsonb_array_elements(bills) loop
    e := jsonb_populate_record(null::public.expenses, bill);
    if e.recurring_id is distinct from r.id or e.group_id is distinct from r.group_id
       or e.game_id is not null or
       (select sum(value::integer) from jsonb_each_text(bill->'shares')) is distinct from e.amount::bigint then
      raise exception 'invalid occurrence';
    end if;
    insert into public.expenses(id,group_id,description,amount,payer_member_id,method,spent_on,repeats_monthly,
      recurring_id,note,receipt_path,receipt_requested_by,created_by)
    values(e.id,r.group_id,e.description,e.amount,e.payer_member_id,e.method,e.spent_on,e.repeats_monthly,
      r.id,e.note,e.receipt_path,e.receipt_requested_by,auth.uid())
    on conflict(id) do nothing;
    if found then
      insert into public.expense_shares(expense_id,member_id,amount)
        select e.id,key::uuid,value::integer from jsonb_each_text(bill->'shares');
    elsif not exists(select 1 from public.expenses x where x.id=e.id and x.recurring_id=r.id and x.group_id=r.group_id) then
      raise exception 'conflicting occurrence id';
    end if;
  end loop;
end;
$$;
revoke all on function public.post_recurring_occurrences(jsonb,jsonb,jsonb) from public, anon;
grant execute on function public.post_recurring_occurrences(jsonb,jsonb,jsonb) to authenticated;
