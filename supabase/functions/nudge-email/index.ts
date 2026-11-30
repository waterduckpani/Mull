// The email version of a nudge, for someone with no phone registered for
// notifications (they never allowed them, or use Mull on a phone that lost
// its token).
//
// Called by the database: run_nudges() (migration 20261129110000_nudges.sql)
// has already decided who gets what, today, and written the words into
// public.nudges_sent. This only lays them out and sends them, so the email and
// the push can never say different things. Same shared secret as push and
// invite-email; JWT verification off in config.toml.
//
// Secrets: RESEND_API_KEY and PUSH_WEBHOOK_SECRET, as for invite-email.

import { createClient } from "npm:@supabase/supabase-js@2";
import { appStore, render, sameSecret, sendMail, unsubscribe, unsubscribeUrl } from "../_shared/mail.ts";

const db = createClient(
  Deno.env.get("SUPABASE_URL")!,
  Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
  { auth: { persistSession: false } },
);

async function send(nudgeId: string): Promise<string> {
  const { data: nudge } = await db
    .from("nudges_sent")
    .select("id, user_id, group_id, kind, title, body, channel, sent_at")
    .eq("id", nudgeId)
    .maybeSingle().throwOnError();
  if (!nudge || nudge.channel !== "email") return "no such email nudge";
  if (nudge.sent_at) return "already sent";

  const { data: person } = await db.from("profiles").select("email, nudges").eq("id", nudge.user_id).maybeSingle().throwOnError();
  const to = (person?.email ?? "").trim().toLowerCase();
  if (!to || !person?.nudges) return "no address, or nudges off";
  const { count } = await db.from("email_optouts").select("email", { count: "exact", head: true }).eq("email", to).throwOnError();
  if (count) return "unsubscribed";

  if (nudge.group_id) {
    const { count: seated } = await db.from("members")
      .select("id, groups!inner(deleted_at)", { count: "exact", head: true })
      .eq("group_id", nudge.group_id).eq("user_id", nudge.user_id)
      .is("removed_at", null).is("groups.deleted_at", null).throwOnError();
    if (!seated) return "left group";
  }

  const unsub = await unsubscribeUrl("nudge-email", to);
  const { text, html } = render({
    heading: nudge.title,
    paragraphs: [nudge.body],
    // Opens Mull if it is installed; the App Store page if not.
    button: { label: "Open Mull", href: appStore("nudge-email") },
    footer: "You got this because you have a Mull account and Mull can't send notifications to your phone. " +
      "Turn these off any time in Mull, under You → Reminders from Mull.",
    unsubscribe: unsub,
  });

  const error = await sendMail({
    to, subject: nudge.title, text, html, unsubscribe: unsub,
    idempotencyKey: `nudge-${nudge.id}`, tag: `nudge_${nudge.kind}`,
  });
  await db.from("nudges_sent")
    .update(error ? { error } : { sent_at: new Date().toISOString(), error: null })
    .eq("id", nudge.id).throwOnError();
  if (error) throw new Error(error);
  return "sent";
}

Deno.serve(async (req) => {
  const url = new URL(req.url);
  if (url.searchParams.has("u")) return unsubscribe(db, url);

  if (!sameSecret(req.headers.get("x-mull-push-secret"), Deno.env.get("PUSH_WEBHOOK_SECRET"))) {
    return new Response("forbidden", { status: 403 });
  }
  if (!Deno.env.get("RESEND_API_KEY")) return Response.json({ skipped: "RESEND_API_KEY not set" });
  const body = (await req.json().catch(() => null)) ?? {};
  if (typeof body.nudge_id !== "string") return new Response("bad request", { status: 400 });
  try {
    return Response.json({ result: await send(body.nudge_id) });
  } catch (e) {
    console.error(`nudge ${body.nudge_id}: ${e}`);
    return Response.json({ result: "error" }, { status: 500 });
  }
});
