-- Deleting your account failed for anyone who had started a poker game.
--
-- poker_games.created_by pointed at profiles with no rule for a profile
-- going away, so delete_my_account() hit a foreign-key violation and the app
-- reported "couldn't reach Mull". Every other created_by was made nullable
-- and set null on delete in 20260921100000_audit_fixes; this does the same.
-- The game stays for everyone else who played it.

alter table public.poker_games alter column created_by drop not null;

alter table public.poker_games
  drop constraint if exists poker_games_created_by_fkey,
  add constraint poker_games_created_by_fkey
    foreign key (created_by) references public.profiles(id) on delete set null;
