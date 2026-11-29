-- A name, once given, is never blanked.
--
-- The app saved your name once, at the very end of onboarding, and let the
-- You tab clear it. Both are fixed in the app (2026-11-29); this is the floor
-- under them for old builds still in people's hands. An account without a
-- name shows up in everybody else's lists as a bare email, and reminders it
-- sends read " is waiting on ₹500".
--
-- Kept rather than refused: an old build sending '' should not have its whole
-- profile save fail (that would take a UPI change down with it), so the old
-- name quietly stays. A brand new account still starts with '' from the
-- signup trigger, which is why this is not a CHECK constraint.

create or replace function public.keep_profile_name()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  if trim(coalesce(new.name, '')) = '' and trim(coalesce(old.name, '')) <> '' then
    new.name := old.name;
  end if;
  return new;
end;
$$;

revoke all on function public.keep_profile_name() from public, anon, authenticated;

drop trigger if exists keep_profile_name on public.profiles;
create trigger keep_profile_name
  before update of name on public.profiles
  for each row execute function public.keep_profile_name();
