-- Publish one outcome for a game. Locking also orders input writes against
-- the final count, so that a late rebuy cannot change a finished pot.
alter table public.poker_games add column atomic_finish boolean not null default false;
grant update (atomic_finish) on public.poker_games to authenticated;

create or replace function public.lock_poker_input()
returns trigger language plpgsql set search_path = public as $$
declare
  game public.poker_games%rowtype;
begin
  if current_setting('mull.erasing', true) = 'on' then return new; end if;
  select * into game from public.poker_games where id = new.game_id for update;
  if tg_op = 'UPDATE' and (old.game_id <> new.game_id or old.member_id <> new.member_id) then
    raise exception 'a poker input cannot move between players or games';
  end if;
  if game.atomic_finish and game.ended_at is not null and game.deleted_at is null then
    -- Delete-game marks its parent first. A late input write is superseded.
    return null;
  end if;
  return new;
end;
$$;
create trigger lock_poker_input before insert or update on public.poker_buyins
  for each row execute function public.lock_poker_input();
create trigger lock_poker_input before insert or update on public.poker_cashouts
  for each row execute function public.lock_poker_input();

create function public.finish_poker_game(
  target uuid, finished_at timestamptz, expected_stakes jsonb, expected_counts jsonb,
  split_gap boolean, result_ids jsonb
) returns text language plpgsql security invoker set search_path = public as $$
declare
  game public.poker_games%rowtype;
  stakes jsonb;
  counts jsonb;
  seats uuid[];
  stake bigint[];
  stack bigint[];
  net bigint[];
  fractions bigint[];
  winners integer[];
  losers integer[];
  pot bigint;
  gap bigint;
  remaining bigint;
  eligible integer[];
  adjustment bigint;
  share bigint;
  residue bigint;
  payment integer;
  row_id uuid;
  i integer;
  k integer;
  w integer := 1;
  l integer := 1;
begin
  select * into strict game from public.poker_games where id = target and deleted_at is null for update;
  if game.ended_at is not null then return 'finished'; end if;
  if finished_at is null then raise exception 'missing finish time'; end if;

  select jsonb_object_agg(member_id, paid), array_agg(member_id order by member_id),
         array_agg(paid order by member_id), sum(paid)
    into stakes, seats, stake, pot from (
      -- A loan is a buy-in with a lender: the borrower's stake, less the
      -- lender's. The pot is what was actually put in.
      select member_id, sum(amount)::bigint paid from (
        select b.member_id, b.amount from public.poker_buyins b
         where b.game_id = target and b.deleted_at is null
        union all
        select b.lender_member_id, -b.amount from public.poker_buyins b
         where b.game_id = target and b.deleted_at is null and b.lender_member_id is not null
      ) rows group by member_id
    ) s;
  select jsonb_object_agg(member_id, chips), array_agg(chips::bigint order by member_id)
    into counts, stack from public.poker_cashouts
   where game_id = target and deleted_at is null
     -- A count for a seat with no buy-in (counted by mistake, or the buy-in
     -- taken off after the count) is not part of the game, as the app reads it.
     and member_id in (select b.member_id from public.poker_buyins b where b.game_id = target and b.deleted_at is null);
  if stakes is null or counts is null or stakes is distinct from expected_stakes
     or counts is distinct from expected_counts or cardinality(stack) <> cardinality(seats)
     or exists (select 1 from unnest(seats) s where not counts ? s::text) then
    return 'recount';
  end if;

  gap := (select sum(v) from unnest(stack) v) - round(pot::numeric * game.chips_per_buy_in / game.buy_in);
  if gap <> 0 and not split_gap then return 'recount'; end if;
  remaining := -gap;
  while remaining <> 0 loop
    select array_agg(n order by n) into eligible from generate_subscripts(stack, 1) n
     where remaining > 0 or stack[n] > 0;
    share := remaining / cardinality(eligible);
    residue := remaining % cardinality(eligible);
    for k in 1..cardinality(eligible) loop
      i := eligible[k];
      adjustment := greatest(-stack[i], share + case when k <= abs(residue) then sign(residue)::int else 0 end);
      stack[i] := stack[i] + adjustment;
      remaining := remaining - adjustment;
    end loop;
  end loop;

  net := array_fill(0::bigint, array[cardinality(seats)]);
  fractions := net;
  for i in 1..cardinality(seats) loop
    net[i] := floor(stack[i]::numeric * game.buy_in / game.chips_per_buy_in)::bigint - stake[i];
    fractions[i] := mod(stack[i]::numeric * game.buy_in, game.chips_per_buy_in)::bigint;
  end loop;
  remaining := -(select sum(v) from unnest(net) v);
  if remaining <> 0 then
    select array_agg(n order by fractions[n] desc, n) into eligible from generate_subscripts(net, 1) n;
    k := case when remaining > 0 then 1 else cardinality(eligible) end;
    while remaining <> 0 loop
      i := eligible[k];
      net[i] := net[i] + sign(remaining)::int;
      k := case when remaining > 0 then k % cardinality(eligible) + 1
                else (k + cardinality(eligible) - 2) % cardinality(eligible) + 1 end;
      remaining := remaining - sign(remaining)::int;
    end loop;
  end if;
  select array_agg(n order by net[n] desc, n) into winners from generate_subscripts(net, 1) n where net[n] > 0;
  select array_agg(n order by net[n], n) into losers from generate_subscripts(net, 1) n where net[n] < 0;

  perform set_config('mull.finishing_game', target::text, true);
  update public.expenses set deleted_at = now() where game_id = target and deleted_at is null;
  foreach i in array coalesce(winners, '{}'::integer[]) loop
    row_id := (result_ids ->> seats[i]::text)::uuid;
    insert into public.expenses(id, group_id, game_id, description, payer_member_id, amount, method, spent_on, created_by)
      values (row_id, game.group_id, target, game.name, seats[i], net[i], 'exact', game.started_at::date, auth.uid())
      on conflict (id) do update set amount = excluded.amount, deleted_at = null
      where expenses.game_id = target and expenses.payer_member_id = excluded.payer_member_id;
    if not found then raise exception 'conflicting poker result id'; end if;
    delete from public.expense_shares where expense_id = row_id;
  end loop;
  while w <= coalesce(cardinality(winners), 0) and l <= coalesce(cardinality(losers), 0) loop
    payment := least(net[winners[w]], -net[losers[l]]);
    insert into public.expense_shares(expense_id, member_id, amount)
      values ((result_ids ->> seats[winners[w]]::text)::uuid, seats[losers[l]], payment);
    net[winners[w]] := net[winners[w]] - payment;
    net[losers[l]] := net[losers[l]] + payment;
    if net[winners[w]] = 0 then w := w + 1; end if;
    if net[losers[l]] = 0 then l := l + 1; end if;
  end loop;
  update public.poker_games set ended_at = finished_at, gap_split = gap, atomic_finish = true where id = target;
  if not found then raise exception 'game could not be finished'; end if;
  return 'published';
end;
$$;
revoke all on function public.finish_poker_game(uuid,timestamptz,jsonb,jsonb,boolean,jsonb) from public, anon;
grant execute on function public.finish_poker_game(uuid,timestamptz,jsonb,jsonb,boolean,jsonb) to authenticated;

-- Reopen and delete retire the complete outcome in the same transaction.
create function public.guard_poker_lifecycle() returns trigger
language plpgsql set search_path = public as $$
begin
  if new.started_by is distinct from old.started_by and new.started_by is not null then
    raise exception 'the starter cannot change' using errcode = '42501';
  end if;
  if new.atomic_finish <> old.atomic_finish and
      current_setting('mull.finishing_game', true) is distinct from old.id::text then
    raise exception 'use the finish operation' using errcode = '42501';
  end if;
  if old.atomic_finish and old.ended_at is null and new.ended_at is not null and
      current_setting('mull.finishing_game', true) is distinct from old.id::text then
    raise exception 'use the finish operation' using errcode = '42501';
  end if;
  if (old.ended_at is not null and new.ended_at is null)
     or (old.deleted_at is null and new.deleted_at is not null) then
    if not public.is_group_admin(old.group_id) and not exists (
      select 1 from public.members m where m.id = old.started_by and m.user_id = auth.uid()
    ) then raise exception 'only the starter or an admin can change the game' using errcode = '42501'; end if;
  end if;
  return new;
end;
$$;
create trigger guard_poker_lifecycle before update on public.poker_games
  for each row execute function public.guard_poker_lifecycle();

create function public.retire_poker_result() returns trigger
language plpgsql set search_path = public as $$
begin
  update public.expenses set deleted_at = now() where game_id = new.id and deleted_at is null;
  if new.deleted_at is not null then
    update public.poker_buyins set deleted_at = now() where game_id = new.id and deleted_at is null;
    update public.poker_cashouts set deleted_at = now() where game_id = new.id and deleted_at is null;
  end if;
  return new;
end;
$$;
create trigger retire_poker_result after update on public.poker_games
  for each row when ((old.ended_at is not null and new.ended_at is null)
                  or (old.deleted_at is null and new.deleted_at is not null))
  execute function public.retire_poker_result();

-- Legacy expense editors must not detach, rewrite, or append shares to a
-- committed result. During a correction the game has already been reopened.
create function public.keep_poker_result() returns trigger
language plpgsql set search_path = public as $$
declare
  ids uuid[];
begin
  if current_setting('mull.erasing', true) = 'on' then
    if tg_op = 'DELETE' then return old; end if;
    return new;
  end if;
  if tg_table_name = 'expenses' then
    if tg_op <> 'INSERT' then ids := array_append(ids, old.game_id); end if;
    if tg_op <> 'DELETE' then ids := array_append(ids, new.game_id); end if;
  else
    if tg_op <> 'INSERT' then
      ids := array_append(ids, (select e.game_id from public.expenses e where e.id = old.expense_id));
    end if;
    if tg_op <> 'DELETE' then
      ids := array_append(ids, (select e.game_id from public.expenses e where e.id = new.expense_id));
    end if;
  end if;
  if exists (select 1 from public.poker_games g where g.id = any(ids) and g.atomic_finish
              and g.ended_at is not null and g.deleted_at is null) then
    raise exception 'reopen the game before editing its results' using errcode = '23514';
  end if;
  if tg_op = 'DELETE' then return old; end if;
  return new;
end;
$$;
create trigger keep_poker_result before insert or update or delete on public.expenses
  for each row execute function public.keep_poker_result();
create trigger keep_poker_result before insert or update or delete on public.expense_shares
  for each row execute function public.keep_poker_result();

-- A retry of a finish never updates the game a second time. Separate games
-- with the same name each generate their own notices.
create function public.notify_poker_finish() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into public.notices(recipient_id, actor_id, group_id, kind, title, body, amount)
  select m.user_id, auth.uid(), new.group_id, 'game_finished', new.name,
         case when n.net > 0 then 'You finished up ' || public.inr(n.net)
              when n.net < 0 then 'You finished down ' || public.inr(-n.net)
              else 'You broke even' end, abs(n.net)
    from (select distinct b.member_id from public.poker_buyins b
           where b.game_id = new.id and b.deleted_at is null) b
    join public.members m on m.id = b.member_id and m.removed_at is null
    cross join lateral (
      select (coalesce((select sum(e.amount) from public.expenses e where e.game_id = new.id
                        and e.deleted_at is null and e.payer_member_id = m.id), 0) -
              coalesce((select sum(s.amount) from public.expense_shares s join public.expenses e on e.id = s.expense_id
                        where e.game_id = new.id and e.deleted_at is null and s.member_id = m.id), 0))::int net
    ) n
   where m.user_id is not null and m.user_id <> auth.uid();
  return new;
end;
$$;
revoke all on function public.notify_poker_finish() from public, anon, authenticated;
create trigger notify_poker_finish after update on public.poker_games
  for each row when (old.ended_at is null and new.ended_at is not null and new.atomic_finish)
  execute function public.notify_poker_finish();
