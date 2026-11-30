// An email Resend refused is tried again, a few times, while it is fresh.
// See 20261130125000_poker_loans.sql's neighbour, 20261201100000_email_retry.sql.
import { world, as, q, expect, done, U } from './harness.mjs';
const db = await world();
await db.exec(`insert into vault.decrypted_secrets (name, decrypted_secret) values
  ('push_function_url', 'https://x.supabase.co/functions/v1/push'), ('push_webhook_secret', 's')`);
await as(db, U.A, `select public.send_friend_request('nobody@y.in')`);
const invite = async () => (await q(db, `select attempts, error from public.invite_emails where email = 'nobody@y.in'`))[0];
const retry = () => db.exec(`select public.retry_failed_emails()`);

await expect('a queued email starts with no attempts', invite, { attempts: 0, error: null });
await expect('one that went out is left alone', async () => {
  await db.exec(`update public.invite_emails set sent_at = now()`);
  await retry();
  return invite();
}, { attempts: 0, error: null });
await expect('one Resend refused is posted again', async () => {
  await db.exec(`update public.invite_emails set sent_at = null, error = 'resend 500: busy'`);
  await retry();
  return invite();
}, { attempts: 1, error: 'resend 500: busy' });
await expect('three times at most', async () => {
  await retry(); await retry(); await retry(); await retry();
  return (await invite()).attempts;
}, 3);
await expect('and not once it is stale', async () => {
  await db.exec(`update public.invite_emails set attempts = 0, created_at = now() - interval '4 days'`);
  await retry();
  return (await invite()).attempts;
}, 0);
await expect('a nudge email is retried the same way', async () => {
  await db.exec(`insert into public.nudges_sent (user_id, kind, ref, channel, title, body, error)
    values ('${U.V}', 'rent_due', 'rent:x', 'email', 'Rent is due', 'Add it', 'resend 502')`);
  await retry();
  return (await q(db, `select attempts from public.nudges_sent`))[0].attempts;
}, 1);
done();
