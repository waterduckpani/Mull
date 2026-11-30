-- A friend request sent by email stayed "pending" after the same two people
-- became friends through a link or QR code.
--
-- A request to an address with no account yet is stored against the address.
-- When the person then signed up through a link, befriend() made them friends
-- with a new row, and claim_invitations() (rightly) refused to turn the old
-- request into a second row for the pair, which left it as it was: a pending
-- request to someone who was already a friend, on the sender's screen.
--
-- befriend() now answers those requests too: when two people become friends,
-- any pending request between them still addressed to one of their emails
-- goes. Requests from anyone else are not touched. Then the rows already
-- stuck on the live database are cleared the same way.

create or replace function public.befriend(a uuid, b uuid)
returns boolean                       -- true if they were not friends before
language plpgsql
security definer
set search_path = public
as $$
declare
  existing public.friendships%rowtype;
begin
  -- Requests between these two still waiting on an address, not an account.
  delete from public.friendships f
   where f.addressee_id is null
     and f.status = 'pending'
     and (
       (f.requester_id = a and f.addressee_email = (select p.email from public.profiles p where p.id = b))
       or (f.requester_id = b and f.addressee_email = (select p.email from public.profiles p where p.id = a))
     );

  select * into existing from public.friendships f
   where f.addressee_id is not null
     and least(f.requester_id, f.addressee_id) = least(a, b)
     and greatest(f.requester_id, f.addressee_id) = greatest(a, b);
  if found then
    if existing.status = 'accepted' then
      return false;
    end if;
    update public.friendships set status = 'accepted', responded_at = now() where id = existing.id;
    return true;
  end if;
  insert into public.friendships (requester_id, addressee_id, status, responded_at)
  values (a, b, 'accepted', now());
  return true;
end;
$$;
revoke all on function public.befriend(uuid, uuid) from public, anon, authenticated;

-- The ones already stuck: a pending request to an address whose owner is
-- already friends with the sender.
delete from public.friendships stale
 where stale.addressee_id is null
   and stale.status = 'pending'
   and exists (
     select 1
       from public.profiles p
       join public.friendships f
         on f.addressee_id is not null
        and least(f.requester_id, f.addressee_id) = least(stale.requester_id, p.id)
        and greatest(f.requester_id, f.addressee_id) = greatest(stale.requester_id, p.id)
      where p.email = stale.addressee_email
   );
