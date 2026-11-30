// Emails someone who is not on Mull yet that a friend added them.
//
// Called by the database, not the app: queue_invite_email() (migration
// 20261129100000_invite_emails.sql) has already decided this address may be
// emailed (no account, not unsubscribed, within the weekly, lifetime and
// per-sender limits), written a row to public.invite_emails and posted
// `{ invite_id }` here through pg_net with the push function's shared secret
// in `x-mull-push-secret`. JWT verification is off (config.toml) for that
// reason, and for the unsubscribe link, which a mail client opens with no
// session at all.
//
// Secrets (supabase secrets set ...):
//   RESEND_API_KEY       a sending key from resend.com → API Keys, on the
//                        mullapp.in domain that sign-in codes already use
//   PUSH_WEBHOOK_SECRET  already set for push
//   MAIL_FROM            optional; defaults to "Mull <hello@mullapp.in>"

import { createClient } from "npm:@supabase/supabase-js@2";
import { ANDROID, appStore, render, sameSecret, sendMail, unsubscribe, unsubscribeUrl } from "../_shared/mail.ts";

const db = createClient(
  Deno.env.get("SUPABASE_URL")!,
  Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
  { auth: { persistSession: false } },
);

/** A first name a stranger can read, never an address. */
function firstName(name: string | null | undefined): string {
  const first = (name ?? "").trim().split(/\s+/)[0] ?? "";
  return first && !first.includes("@") ? first.slice(0, 40) : "A friend";
}

async function send(inviteId: string): Promise<string> {
  const { data: invite } = await db
    .from("invite_emails")
    .select("id, email, sender_id, kind, group_id, sent_at")
    .eq("id", inviteId)
    .maybeSingle().throwOnError();
  if (!invite) return "no such invite";
  if (invite.sent_at) return "already sent";

  // They may have signed up between the queue and now.
  const { count } = await db.from("profiles").select("id", { count: "exact", head: true }).eq("email", invite.email).throwOnError();
  if (count) return "has an account now";

  const { data: sender } = await db.from("profiles").select("name").eq("id", invite.sender_id).maybeSingle().throwOnError();
  let group: string | null = null;
  if (invite.kind === "group" && invite.group_id) {
    const { data: g } = await db.from("groups").select("name, deleted_at").eq("id", invite.group_id).maybeSingle().throwOnError();
    if (!g || g.deleted_at) return "group gone";
    group = (g.name ?? "").trim().slice(0, 60) || "a group";
  }

  const who = firstName(sender?.name);
  const subject = group ? `${who} added you to “${group}” on Mull` : `${who} wants to split bills with you on Mull`;
  const unsub = await unsubscribeUrl("invite-email", invite.email);
  const { text, html } = render({
    heading: subject,
    paragraphs: [
      group
        ? `${who} is keeping track of who paid for what in “${group}”, and added you.`
        : `${who} added you as a friend on Mull, the app for splitting bills with friends and settling up over UPI.`,
      group
        ? `Sign up with this address (${invite.email}) and the group, with anything you owe or are owed, is already there.`
        : `Sign up with this address (${invite.email}) and ${who}'s request will be waiting.`,
    ],
    button: { label: "Get Mull on the App Store", href: appStore("invite-email") },
    aside: { text: "On Android?", link: "Join the test", href: ANDROID },
    footer: `You got this because ${who} typed your address into Mull. If you don't know them, ignore it; ` +
      `Mull emails an address at most three times a year.`,
    unsubscribe: unsub,
  });

  const { count: optedOut } = await db.from("email_optouts")
    .select("email", { count: "exact", head: true }).eq("email", invite.email).throwOnError();
  if (optedOut) return "unsubscribed";

  const error = await sendMail({
    to: invite.email, subject, text, html, unsubscribe: unsub,
    idempotencyKey: `invite-${invite.id}`, tag: `invite_${invite.kind}`,
  });
  await db.from("invite_emails")
    .update(error ? { error } : { sent_at: new Date().toISOString(), error: null })
    .eq("id", invite.id).throwOnError();
  if (error) throw new Error(error);
  return "sent";
}

Deno.serve(async (req) => {
  const url = new URL(req.url);
  if (url.searchParams.has("u")) return unsubscribe(db, url);

  if (!sameSecret(req.headers.get("x-mull-push-secret"), Deno.env.get("PUSH_WEBHOOK_SECRET"))) {
    return new Response("forbidden", { status: 403 });
  }
  if (!Deno.env.get("RESEND_API_KEY")) {
    // Deployed before the key exists. The row stays unsent, nothing breaks.
    return Response.json({ skipped: "RESEND_API_KEY not set" });
  }
  const body = (await req.json().catch(() => null)) ?? {};
  if (typeof body.invite_id !== "string") return new Response("bad request", { status: 400 });
  try {
    return Response.json({ result: await send(body.invite_id) });
  } catch (e) {
    console.error(`invite ${body.invite_id}: ${e}`);
    return Response.json({ result: "error" }, { status: 500 });
  }
});
