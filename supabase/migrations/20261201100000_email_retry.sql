-- An email Resend refused is tried again while it is fresh: three times at
-- most, inside three days, every half hour. The row is the queue; the edge
-- function clears the error when a send lands.

alter table public.invite_emails add column if not exists attempts integer not null default 0;
alter table public.nudges_sent   add column if not exists attempts integer not null default 0;

create or replace function public.retry_failed_emails()
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  base   text;
  secret text;
  r      record;
  n      integer := 0;
begin
  select decrypted_secret into base from vault.decrypted_secrets where name = 'push_function_url';
  select decrypted_secret into secret from vault.decrypted_secrets where name = 'push_webhook_secret';
  if base is null or secret is null then
    return 0;
  end if;

  for r in
    update public.invite_emails set attempts = attempts + 1
     where sent_at is null and error is not null and attempts < 3
       and created_at > now() - interval '3 days'
    returning id
  loop
    perform net.http_post(
      url := replace(base, '/functions/v1/push', '/functions/v1/invite-email'),
      body := jsonb_build_object('invite_id', r.id),
      headers := jsonb_build_object('Content-Type', 'application/json', 'x-mull-push-secret', secret),
      timeout_milliseconds := 8000
    );
    n := n + 1;
  end loop;

  for r in
    update public.nudges_sent set attempts = attempts + 1
     where channel = 'email' and sent_at is null and error is not null and attempts < 3
       and created_at > now() - interval '3 days'
    returning id
  loop
    perform net.http_post(
      url := replace(base, '/functions/v1/push', '/functions/v1/nudge-email'),
      body := jsonb_build_object('nudge_id', r.id),
      headers := jsonb_build_object('Content-Type', 'application/json', 'x-mull-push-secret', secret),
      timeout_milliseconds := 8000
    );
    n := n + 1;
  end loop;
  return n;
end;
$$;
revoke all on function public.retry_failed_emails() from public, anon, authenticated;

select cron.unschedule(jobid) from cron.job where jobname = 'mull-retry-emails';
select cron.schedule('mull-retry-emails', '*/30 * * * *', $$select public.retry_failed_emails()$$);
