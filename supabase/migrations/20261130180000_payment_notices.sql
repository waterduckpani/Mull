-- A claim or confirmation becomes visible to the other phone only when
-- its actual payment row commits. Replays with the same status are silent.
create function public.notify_payment_change() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  actor uuid := auth.uid();
  recipient uuid;
  kind public.notice_kind;
  note text;
  sender text;
  ledger text;
begin
  if actor is null or new.is_offset or new.deleted_at is not null
     or (tg_op = 'UPDATE' and old.status = new.status)
     or current_setting('mull.erasing', true) = 'on' then return new; end if;
  select coalesce(nullif(split_part(trim(name), ' ', 1), ''), 'Someone')
    into sender from public.profiles where id = actor;
  select name into ledger from public.groups where id = new.group_id and deleted_at is null;
  if ledger is null then return new; end if;

  if new.status = 'pending' and tg_op = 'INSERT' then
    kind := 'settlement_claimed';
    select user_id into recipient from public.members where id = new.to_member_id and removed_at is null;
    note := sender || ' says they sent you ' || public.inr(new.amount);
  elsif new.status in ('confirmed','disputed') then
    kind := case when new.status = 'confirmed' then 'settlement_confirmed'::public.notice_kind
                 else 'settlement_disputed'::public.notice_kind end;
    select user_id into recipient from public.members where id = new.from_member_id and removed_at is null;
    note := sender || case when new.status = 'confirmed' then ' confirmed your ' else ' has not seen your ' end || public.inr(new.amount);
  end if;
  if recipient is not null and recipient <> actor then
    insert into public.notices(recipient_id,actor_id,group_id,kind,title,body,amount)
      values(recipient,actor,new.group_id,kind,note,ledger,new.amount);
  end if;
  return new;
end;
$$;
revoke all on function public.notify_payment_change() from public, anon, authenticated;
create trigger notify_payment_change after insert or update on public.settlements
  for each row execute function public.notify_payment_change();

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
  if notice in ('settlement_claimed', 'settlement_confirmed', 'settlement_disputed') then
    return 0; -- the settlement trigger delivers the committed transition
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
