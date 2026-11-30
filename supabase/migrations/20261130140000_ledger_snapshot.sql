-- One JSON value per requested ledger. PostgREST can cap a row set,
-- including an embedded relation, but cannot truncate arrays in a value.
create function public.ledger_snapshot(target uuid)
returns jsonb language sql stable security invoker set search_path = public as $$
  select jsonb_build_object(
     'id', g.id, 'name', g.name, 'created_at', g.created_at, 'kind', g.kind, 'icon', g.icon, 'poker', g.poker,
     'members', (
       select jsonb_agg(to_jsonb(row_data)) from (
         select t.id, t.user_id, t.name, t.email, t.phone, t.upi_id, t.role, t.removed_at, jsonb_build_object('name', p.name, 'upi_id', p.upi_id) as account
           from public.members t
           left join public.profiles p on p.id = t.user_id
          where t.group_id = g.id order by t.created_at, t.id
       ) row_data
     ),
     'expenses', (
       select jsonb_agg(to_jsonb(row_data)) from (
         select t.id, t.description, t.amount, t.payer_member_id, t.method, t.created_at, t.repeats_monthly, t.spent_on, t.recurring_id, t.note, t.receipt_path, t.receipt_requested_by, t.game_id,
                (select jsonb_agg(jsonb_build_object('member_id', s.member_id, 'amount', s.amount))
                   from public.expense_shares s where s.expense_id = t.id) as expense_shares
           from public.expenses t
          where t.group_id = g.id and t.deleted_at is null order by t.id
       ) row_data
     ),
     'recurring_expenses', (
       select jsonb_agg(to_jsonb(row_data)) from (
         select t.id, t.description, t.amount, t.payer_member_id, t.method, t.frequency, t.next_due, t.ends_on, t.paused, t.auto_add, t.last_added_on, t.created_at, t.anchor_day,
                (select jsonb_agg(jsonb_build_object('member_id', s.member_id, 'amount', s.amount))
                   from public.recurring_shares s where s.recurring_id = t.id) as recurring_shares
           from public.recurring_expenses t
          where t.group_id = g.id and t.deleted_at is null order by t.id
       ) row_data
     ),
     'settlements', (
       select jsonb_agg(to_jsonb(row_data)) from (
         select t.id, t.from_member_id, t.to_member_id, t.amount, t.status, t.utr, t.claimed_at, t.confirmed_at, t.is_offset
           from public.settlements t
          where t.group_id = g.id and t.deleted_at is null order by t.id
       ) row_data
     ),
     'poker_games', (
       select jsonb_agg(to_jsonb(row_data)) from (
         select t.id, t.name, t.started_at, t.ended_at, t.buy_in, t.chips_per_buy_in, t.chip_set, t.gap_split, t.started_by
           from public.poker_games t
          where t.group_id = g.id and t.deleted_at is null order by t.id
       ) row_data
     ),
     'poker_buyins', (
       select jsonb_agg(to_jsonb(row_data)) from (
         select t.id, t.game_id, t.member_id, t.amount, t.at, t.logged_by, t.lender_member_id
           from public.poker_buyins t
          where t.group_id = g.id and t.deleted_at is null order by t.id
       ) row_data
     ),
     'poker_cashouts', (
       select jsonb_agg(to_jsonb(row_data)) from (
         select t.id, t.game_id, t.member_id, t.chips, t.breakdown, t.at, t.logged_by
           from public.poker_cashouts t
          where t.group_id = g.id and t.deleted_at is null order by t.id
       ) row_data
     )
  ) from public.groups g where g.id = target and g.deleted_at is null;
$$;
revoke all on function public.ledger_snapshot(uuid) from public, anon;
grant execute on function public.ledger_snapshot(uuid) to authenticated;

create function public.ledger_revisions()
returns jsonb language sql stable security invoker set search_path = public as $$
  select coalesce(jsonb_agg(to_jsonb(r)), '[]'::jsonb) from public.my_group_revs() r;
$$;
revoke all on function public.ledger_revisions() from public, anon;
grant execute on function public.ledger_revisions() to authenticated;

-- Several ledgers in one request, in the order asked for; one the caller
-- cannot see is simply left out. A first sign-in with forty groups was forty
-- round trips.
create function public.ledger_snapshots(targets uuid[])
returns jsonb language sql stable security invoker set search_path = public as $$
  select coalesce(jsonb_agg(s.ledger order by t.ord), '[]'::jsonb)
    from unnest(targets) with ordinality as t(id, ord)
    cross join lateral (select public.ledger_snapshot(t.id) as ledger) s
   where s.ledger is not null;
$$;
revoke all on function public.ledger_snapshots(uuid[]) from public, anon;
grant execute on function public.ledger_snapshots(uuid[]) to authenticated;
