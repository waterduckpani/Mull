-- What a link is, for the website to say in a WhatsApp preview, signed out:
-- the sender's first name, or the group's name, and nothing else. A dead,
-- reset or switched-off link says only that it is gone. The code is the
-- only key, and it is as hard to guess as before.

create or replace function public.invite_preview(link text)
returns json
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  l     public.invite_links%rowtype;
  first text;
  g     public.groups%rowtype;
begin
  select * into l from public.invite_links
   where code = lower(trim(coalesce(link, ''))) and revoked_at is null;
  if not found then
    return json_build_object('kind', 'gone');
  end if;
  select nullif(split_part(trim(p.name), ' ', 1), '') into first
    from public.profiles p where p.id = l.owner_id;
  if l.group_id is null then
    return json_build_object('kind', 'friend', 'name', coalesce(first, 'Someone'));
  end if;
  select * into g from public.groups where id = l.group_id and deleted_at is null;
  if not found or g.kind = 'direct' or not public.is_seated(g.id, l.owner_id)
     or exists (select 1 from public.group_links_off o where o.group_id = g.id) then
    return json_build_object('kind', 'gone');
  end if;
  return json_build_object('kind', 'group', 'name', coalesce(first, 'Someone'), 'group', left(g.name, 60));
end;
$$;
revoke all on function public.invite_preview(text) from public;
grant execute on function public.invite_preview(text) to anon, authenticated;
