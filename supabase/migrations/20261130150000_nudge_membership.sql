create or replace function public.run_nudges(at timestamptz default now())
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  today   date := (at at time zone 'Asia/Kolkata')::date;
  pick    record;
  sent    integer := 0;
  nudge   uuid;
  fn_url  text;
  secret  text;
begin
  select replace(decrypted_secret, '/functions/v1/push', '/functions/v1/nudge-email')
    into fn_url from vault.decrypted_secrets where name = 'push_function_url';
  select decrypted_secret into secret from vault.decrypted_secrets where name = 'push_webhook_secret';

  for pick in
    with people as (
      select p.id, p.email, p.created_at as signed_up,
             exists (select 1 from push_tokens t where t.user_id = p.id and t.updated_at > at - interval '60 days') as has_push,
             -- Last sign of life: a launch re-registers the push token, and
             -- anything they wrote has a timestamp.
             greatest(
               (select max(t.updated_at) from push_tokens t where t.user_id = p.id),
               (select max(e.created_at) from expenses e where e.created_by = p.id),
               (select max(g.created_at) from groups g where g.created_by = p.id),
               (select max(s.claimed_at) from settlements s where s.claimed_by = p.id),
               (select max(s.confirmed_at) from settlements s where s.confirmed_by = p.id)
             ) as last_active
        from profiles p
       where p.nudges
         and coalesce(p.email, '') not ilike 'review@%'
         and not exists (select 1 from nudges_sent n
                          where n.user_id = p.id and n.created_at > at - interval '20 hours')
    ),
    seats as (
      select m.id as seat, m.user_id, g.id as group_id, g.kind, g.created_by, g.created_at,
             coalesce(nullif(trim(g.name), ''), 'your group') as group_name,
             (select count(*) from members x where x.group_id = g.id and x.removed_at is null) as seats,
             (select count(*) from members x where x.group_id = g.id and x.removed_at is null
                                              and x.user_id is not null) as on_mull,
             (select count(*) from expenses e where e.group_id = g.id) as expenses_ever
        from members m
        join groups g on g.id = m.group_id and g.deleted_at is null
       where m.removed_at is null and m.user_id is not null
    ),
    activation as (
      -- Who may still get a getting-started nudge at all.
      select pp.* from people pp
       where pp.signed_up > at - interval '21 days'
         and (pp.last_active is null or pp.last_active < at - interval '20 hours')
         and (select count(*) from nudges_sent n where n.user_id = pp.id
               and n.kind in ('friends_not_joined', 'group_empty', 'first_expense', 'no_group')) < 3
         and not exists (select 1 from nudges_sent n where n.user_id = pp.id
               and n.kind in ('friends_not_joined', 'group_empty', 'first_expense', 'no_group')
               and n.created_at > at - interval '3 days')
    ),
    candidates as (
      -- 1. A schedule is due and has not been added. To whoever pays it, if
      --    they are on Mull, otherwise to whoever set it up.
      select coalesce(pm.user_id, r.created_by) as user_id, 1 as prio, 'rent_due' as kind,
             'rent:' || r.id || ':' || r.next_due as ref, r.group_id,
             r.description || ' is due' || case when r.next_due < today then '' else ' today' end
               || ': ' || inr(r.amount) as title,
             'Add it as it is, or change the amount first. Everyone in ' || g.name || ' sees their share.' as body
        from recurring_expenses r
        join groups g on g.id = r.group_id and g.deleted_at is null
        left join members pm on pm.id = r.payer_member_id
       where r.deleted_at is null and not r.paused and not r.auto_add
         and r.next_due between today - 3 and today
         and (r.ends_on is null or r.ends_on >= r.next_due)

      union all
      -- 2. Owed ₹200 or more in a group nobody has touched for ten days, and
      --    not nudged about this group in the last thirty.
      select s.user_id, 2, 'owed_idle', 'owed:' || s.group_id || ':' || today, s.group_id,
             'You''re owed ' || inr(member_balance(s.seat))
               || case when s.kind = 'direct'
                       then ' by ' || coalesce((select split_part(x.name, ' ', 1) from members x
                                                 where x.group_id = s.group_id and x.id <> s.seat
                                                   and x.removed_at is null limit 1), 'them')
                       else ' in ' || s.group_name end,
             'It''s been quiet for a while. Mull can send the reminder for you, so you don''t have to.'
        from seats s
       where member_balance(s.seat) >= 200
         and greatest(
               (select max(e.created_at) from expenses e where e.group_id = s.group_id),
               (select max(t.claimed_at) from settlements t where t.group_id = s.group_id),
               (select max(t.confirmed_at) from settlements t where t.group_id = s.group_id)
             ) < at - interval '10 days'
         and not exists (select 1 from nudges_sent n where n.user_id = s.user_id and n.kind = 'owed_idle'
                           and n.group_id = s.group_id and n.created_at > at - interval '30 days')

      union all
      -- 3. You set up a group with people in it and none of them has joined.
      select s.user_id, 3, 'friends_not_joined', 'friends:' || s.user_id, s.group_id,
             (select string_agg(n, ' and ') from (
                select split_part(x.name, ' ', 1) as n from members x
                 where x.group_id = s.group_id and x.user_id is null and x.removed_at is null
                 order by x.created_at limit 2) names)
               || case when s.seats - 1 > 2 then ' and others' else '' end
               || ' aren''t on Mull yet',
             'Send them the invite from ' || s.group_name || ', so they can see what they owe and pay you back.'
        from seats s join activation a on a.id = s.user_id
       where s.created_by = s.user_id and s.kind = 'group'
         and s.seats >= 2 and s.on_mull = 1
         and s.created_at < at - interval '24 hours'

      union all
      -- 4. You made a group and it is still just you.
      select s.user_id, 4, 'group_empty', 'empty:' || s.user_id, s.group_id,
             s.group_name || ' only has you in it',
             'Add who''s in. They don''t need Mull for you to split with them.'
        from seats s join activation a on a.id = s.user_id
       where s.created_by = s.user_id and s.kind = 'group' and s.seats = 1
         and s.created_at < at - interval '24 hours'
         and not exists (select 1 from seats o where o.user_id = s.user_id and o.seats >= 2)

      union all
      -- 5. A group with people in it and nothing logged yet.
      select s.user_id, 5, 'first_expense', 'first:' || s.user_id, s.group_id,
             'Nothing in ' || s.group_name || ' yet',
             'Add the first bill when you''re free. It takes a few seconds, and only the people in it see it.'
        from seats s join activation a on a.id = s.user_id
       where s.kind = 'group' and s.seats >= 2 and s.expenses_ever = 0
         and s.created_at < at - interval '48 hours'
         and not exists (select 1 from expenses e where e.created_by = s.user_id)

      union all
      -- 6. Signed up a day or more ago and in no group at all.
      select a.id, 6, 'no_group', 'nogroup:' || a.id, null::uuid,
             'Start your first group',
             'The flat, a trip, or one friend you always split with. Add what''s been paid and Mull works out who owes what.'
        from activation a
       where a.signed_up < at - interval '24 hours'
         and not exists (select 1 from seats s where s.user_id = a.id)
    )
    select distinct on (c.user_id) c.*, pp.has_push, pp.email
      from candidates c
      join people pp on pp.id = c.user_id
     where c.title is not null
       and (c.group_id is null or exists (select 1 from seats s where s.group_id = c.group_id and s.user_id = c.user_id))
       and not exists (select 1 from nudges_sent n where n.user_id = c.user_id and n.ref = c.ref)
     order by c.user_id, c.prio
  loop
    if pick.has_push then
      insert into nudges_sent (user_id, kind, ref, group_id, channel, title, body, sent_at)
      values (pick.user_id, pick.kind, pick.ref, pick.group_id, 'push', pick.title, pick.body, at)
      returning id into nudge;
      -- The notice is the push: the push_notice trigger sends it, and it waits
      -- in the inbox too. No actor, so the lock screen says the group's name
      -- or "Mull".
      insert into notices (recipient_id, actor_id, kind, group_id, title, body)
      values (pick.user_id, null, 'nudge', pick.group_id, pick.title, pick.body);
    elsif pick.email is not null
          and not exists (select 1 from email_optouts o where o.email = lower(pick.email)) then
      insert into nudges_sent (user_id, kind, ref, group_id, channel, title, body)
      values (pick.user_id, pick.kind, pick.ref, pick.group_id, 'email', pick.title, pick.body)
      returning id into nudge;
      if fn_url is not null and secret is not null then
        perform net.http_post(
          url := fn_url,
          body := jsonb_build_object('nudge_id', nudge),
          headers := jsonb_build_object('Content-Type', 'application/json', 'x-mull-push-secret', secret),
          timeout_milliseconds := 8000
        );
      end if;
    else
      continue;
    end if;
    sent := sent + 1;
  end loop;
  return sent;
end;
$$;
