// What every email Mull sends has in common: the layout, the unsubscribe link,
// and the call to Resend. Used by invite-email and nudge-email.
//
// Every email carries a one-click unsubscribe (RFC 8058 List-Unsubscribe and
// List-Unsubscribe-Post), as Gmail and Yahoo require of senders, and a link in
// the footer. Unsubscribing writes public.email_optouts, which both the invite
// and the nudge queues check before writing a row. Sign-in codes go through
// Supabase Auth, not here, so unsubscribing never locks anyone out.

import type { SupabaseClient } from "npm:@supabase/supabase-js@2";

export const FROM = Deno.env.get("MAIL_FROM") ?? Deno.env.get("INVITE_FROM") ?? "Mull <hello@mullapp.in>";
export const ANDROID = "https://www.mullapp.in/#android";
export const appStore = (campaign: string) =>
  `https://apps.apple.com/app/apple-store/id6814438714?pt=129470064&ct=${campaign}&mt=8`;

export function sameSecret(given: string | null, expected: string | undefined): boolean {
  if (!given || !expected) return false;
  const a = new TextEncoder().encode(given);
  const b = new TextEncoder().encode(expected);
  let diff = a.length ^ b.length;
  for (let i = 0; i < b.length; i++) diff |= (a[i % (a.length || 1)] ?? 0) ^ b[i];
  return diff === 0;
}

async function sign(address: string): Promise<string> {
  const key = await crypto.subtle.importKey(
    "raw",
    new TextEncoder().encode(Deno.env.get("PUSH_WEBHOOK_SECRET")!),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const mac = await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(`unsubscribe:${address}`));
  return btoa(String.fromCharCode(...new Uint8Array(mac))).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

/** A link that opts [address] out of every non-sign-in email Mull sends. */
export async function unsubscribeUrl(fn: string, address: string): Promise<string> {
  const base = `${Deno.env.get("SUPABASE_URL")}/functions/v1/${fn}`;
  return `${base}?u=${encodeURIComponent(address)}&t=${await sign(address)}`;
}

/**
 * Handles the unsubscribe link (GET, from the footer) and a mail client's
 * one-click unsubscribe (POST, same query string). Supabase serves function
 * GET responses as text/plain, so the confirmation is a sentence.
 */
export async function unsubscribe(db: SupabaseClient, url: URL): Promise<Response> {
  const address = (url.searchParams.get("u") ?? "").trim().toLowerCase();
  const token = url.searchParams.get("t") ?? "";
  if (!address || !sameSecret(token, await sign(address))) {
    return new Response("That unsubscribe link is not valid.", { status: 400 });
  }
  const { error } = await db.from("email_optouts").upsert({ email: address }, { onConflict: "email", ignoreDuplicates: true });
  if (error) return new Response("Could not save your preference. Please retry.", { status: 503 });
  return new Response(
    "Done. Mull will not email this address again. (Sign-in codes still arrive when you ask for one.)",
    { headers: { "Content-Type": "text/plain; charset=utf-8" } },
  );
}

const esc = (s: string) =>
  s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;");

export type Mail = {
  heading: string;
  paragraphs: string[];
  button: { label: string; href: string };
  aside?: { text: string; link: string; href: string };
  footer: string;
  unsubscribe: string;
};

export function render(m: Mail): { text: string; html: string } {
  const text = [
    ...m.paragraphs,
    `${m.button.label}: ${m.button.href}`,
    ...(m.aside ? [`${m.aside.text} ${m.aside.link}: ${m.aside.href}`] : []),
    "",
    m.footer,
    `Unsubscribe: ${m.unsubscribe}`,
  ].join("\n\n");

  const html = `<!doctype html><html><body style="margin:0;background:#f4f2ee;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,sans-serif;color:#1b1a17">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0"><tr><td align="center" style="padding:32px 16px">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="max-width:480px;background:#ffffff;border-radius:20px">
<tr><td style="padding:32px 28px 8px;font-size:15px;font-weight:600;letter-spacing:.02em">Mull</td></tr>
<tr><td style="padding:8px 28px 0;font-size:22px;line-height:1.3;font-weight:600">${esc(m.heading)}</td></tr>
${m.paragraphs.map((p) => `<tr><td style="padding:12px 28px 0;font-size:15px;line-height:1.55;color:#3d3b36">${esc(p)}</td></tr>`).join("\n")}
<tr><td style="padding:24px 28px ${m.aside ? "0" : "28px"}"><a href="${m.button.href}" style="display:inline-block;background:#1b1a17;color:#ffffff;text-decoration:none;font-size:15px;font-weight:600;padding:13px 22px;border-radius:999px">${esc(m.button.label)}</a></td></tr>
${m.aside ? `<tr><td style="padding:12px 28px 28px;font-size:13px;color:#6b6860">${esc(m.aside.text)} <a href="${m.aside.href}" style="color:#6b6860">${esc(m.aside.link)}</a>.</td></tr>` : ""}
</table>
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="max-width:480px"><tr><td style="padding:16px 28px;font-size:12px;line-height:1.5;color:#8a867c">${esc(m.footer)} <a href="${m.unsubscribe}" style="color:#8a867c">Unsubscribe</a>.</td></tr></table>
</td></tr></table></body></html>`;
  return { text, html };
}

/** Sends through Resend. Returns null on success, or the error to record. */
export async function sendMail(o: {
  to: string;
  subject: string;
  text: string;
  html: string;
  unsubscribe: string;
  idempotencyKey: string;
  tag: string;
}): Promise<string | null> {
  const res = await fetch("https://api.resend.com/emails", {
    method: "POST",
    headers: {
      Authorization: `Bearer ${Deno.env.get("RESEND_API_KEY")}`,
      "Content-Type": "application/json",
      // A retry of the same row never sends twice.
      "Idempotency-Key": o.idempotencyKey,
    },
    body: JSON.stringify({
      from: FROM,
      to: [o.to],
      subject: o.subject,
      text: o.text,
      html: o.html,
      headers: {
        "List-Unsubscribe": `<${o.unsubscribe}>`,
        "List-Unsubscribe-Post": "List-Unsubscribe=One-Click",
      },
      tags: [{ name: "kind", value: o.tag }],
    }),
  });
  if (res.ok) return null;
  return `resend ${res.status}: ${(await res.text()).slice(0, 300)}`;
}
