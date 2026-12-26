// Supabase Edge Function: "event-reminders"
// Runs on a schedule (every hour, set up with pg_cron). Sends a push reminder
// about one day before each event that was posted more than a day ahead.
// Board-only events remind the board only. Each event is reminded once;
// changing an event's date or time lets it be reminded again.
//
// Also closes board votes whose deadline passed (and tells the board the result),
// and sends each member a "happy birthday" notification at about 8 AM Michigan time.
//
// Called only by the database scheduler with the x-cron-secret header,
// which must match the CRON_SECRET function secret. Deploy with verify_jwt = false.

import { createClient } from "npm:@supabase/supabase-js@2";
import webpush from "npm:web-push@3.6.7";
import nodemailer from "npm:nodemailer@6.9.16";

const SECRET = Deno.env.get("CRON_SECRET") ?? "";
const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
webpush.setVapidDetails(
  Deno.env.get("VAPID_SUBJECT") || "mailto:admin@example.org",
  Deno.env.get("VAPID_PUBLIC_KEY")!,
  Deno.env.get("VAPID_PRIVATE_KEY")!,
);
const json = (b: unknown, status = 200) => new Response(JSON.stringify(b), { status, headers: { "Content-Type": "application/json" } });

function sameSecret(a: string, b: string) {
  if (!a || !b || a.length !== b.length) return false;
  let d = 0; for (let i = 0; i < a.length; i++) d |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return d === 0;
}

Deno.serve(async (req) => {
  if (req.method !== "POST" || !sameSecret(req.headers.get("x-cron-secret") ?? "", SECRET)) return json({ error: "Not allowed" }, 403);
  try {
    const now = new Date(), in24 = new Date(now.getTime() + 24 * 3600_000);
    const { data: events, error } = await db.from("events")
      .select("id, title, starts_at, all_day, location, audience, created_at")
      .is("reminded_at", null).gt("starts_at", now.toISOString()).lte("starts_at", in24.toISOString());
    if (error) throw error;
    let sent = 0, removed = 0, reminded = 0;
    for (const e of events ?? []) {
      // Claim it first so two runs can't both send.
      const { data: claimed } = await db.from("events").update({ reminded_at: now.toISOString() }).eq("id", e.id).is("reminded_at", null).select("id");
      if (!claimed?.length) continue;
      // Posted less than a day ahead: the "new event" notification already covered it.
      if (new Date(e.starts_at).getTime() - new Date(e.created_at).getTime() < 24 * 3600_000) continue;
      reminded++;
      const when = new Date(e.starts_at).toLocaleString("en-US", { timeZone: "America/Detroit", weekday: "short", month: "short", day: "numeric", ...(e.all_day ? {} : { hour: "numeric", minute: "2-digit" }) });
      const msg = { title: (e.audience === "board" ? "⏰ Board only, tomorrow: " : "⏰ Tomorrow: ") + e.title, body: when + (e.location ? " · " + e.location : ""), url: "#/events", tag: "event-" + e.id };
      let q = db.from("push_subscriptions").select("id, endpoint, p256dh, auth, profiles!inner(role, active)").eq("profiles.active", true);
      if (e.audience === "board") q = q.in("profiles.role", ["board", "admin"]);
      const { data: subs } = await q;
      await Promise.allSettled((subs ?? []).map(async (s) => {
        try { await webpush.sendNotification({ endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } }, JSON.stringify(msg), { TTL: 60 * 60 * 12 }); sent++; }
        catch (err) {
          const code = (err as { statusCode?: number }).statusCode;
          if (code === 404 || code === 410) { await db.from("push_subscriptions").delete().eq("id", s.id); removed++; }
        }
      }));
    }
    const birthdays = await sendBirthdays(now);
    const boardVotes = await closeBoardVotes();
    const voteReminders = await remindVoters(now);
    const nominationsOpened = await announceNominations(now);
    return json({ checked: events?.length ?? 0, reminded, sent, removed, birthdays, boardVotes, voteReminders, nominationsOpened });
  } catch (e) {
    console.error(e);
    return json({ error: String((e as Error).message ?? e) }, 500);
  }
});

// Birthday messages: once a day, in the 8 AM hour (Michigan time), to each active member
// whose birthday is today. Feb 29 birthdays are celebrated on Feb 28 in other years.
async function sendBirthdays(now: Date) {
  const parts = Object.fromEntries(new Intl.DateTimeFormat("en-US", { timeZone: "America/Detroit", year: "numeric", month: "2-digit", day: "2-digit", hour: "2-digit", hourCycle: "h23" })
    .formatToParts(now).map(p => [p.type, p.value]));
  if (+parts.hour !== 8) return 0;
  const y = +parts.year, md = `${parts.month}-${parts.day}`, today = `${y}-${md}`;
  const leap = new Date(Date.UTC(y, 1, 29)).getUTCMonth() === 1;
  const { data: rows, error } = await db.from("member_private")
    .select("user_id, birth_date, bday_sent_on, profiles!inner(full_name, preferred_name, active)")
    .eq("profiles.active", true).not("birth_date", "is", null);
  if (error) throw error;
  let n = 0;
  for (const r of rows ?? []) {
    const b = String(r.birth_date).slice(5);
    if (!(b === md || (!leap && md === "02-28" && b === "02-29"))) continue;
    if (r.bday_sent_on === today) continue;
    const { data: claimed } = await db.from("member_private").update({ bday_sent_on: today }).eq("user_id", r.user_id)
      .or(`bday_sent_on.is.null,bday_sent_on.neq.${today}`).select("user_id");
    if (!claimed?.length) continue;
    const p = r.profiles as unknown as { full_name: string; preferred_name: string | null };
    const first = ((p.preferred_name || "").trim() || (p.full_name || "").trim()).split(" ")[0] || "there";
    const msg = { title: `🎂 Happy birthday, ${first}!`, body: "Wishing you a great day. From your KCSO FOPLC.", url: "#/home", tag: "bday-" + today };
    const { data: subs } = await db.from("push_subscriptions").select("id, endpoint, p256dh, auth").eq("user_id", r.user_id);
    await Promise.allSettled((subs ?? []).map(async (s) => {
      try { await webpush.sendNotification({ endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } }, JSON.stringify(msg), { TTL: 60 * 60 * 12 }); }
      catch (err) { const code = (err as { statusCode?: number }).statusCode; if (code === 404 || code === 410) await db.from("push_subscriptions").delete().eq("id", s.id); }
    }));
    n++;
  }
  return n;
}

// Board votes past their deadline: close them and send the result to everyone who voted on it.
async function closeBoardVotes() {
  const { data: ids, error } = await db.rpc("board_votes_close_expired");
  if (error) throw error;
  const execTitle = (t: string | null) => ["president", "vice president", "secretary", "treasurer", "secretary treasurer"].includes((t ?? "").trim().replace(/[^A-Za-z]+/g, " ").trim().toLowerCase());
  for (const id of (ids ?? []) as string[]) {
    const { data: v } = await db.from("board_votes").select("title, audience, result, options").eq("id", id).single();
    if (!v) continue;
    const { data: ballots } = await db.from("board_vote_ballots").select("choice").eq("vote_id", id);
    const { data: everyone } = await db.from("profiles").select("id, title").eq("active", true).in("role", ["board", "admin"]);
    const anyExec = (everyone ?? []).some((b: { title: string | null }) => execTitle(b.title));
    const voters = (everyone ?? []).filter((b: { title: string | null }) => v.audience !== "exec" || !anyExec || execTitle(b.title)).map((b: { id: string }) => b.id);
    const tally = (v.options as string[]).map((o, i) => `${(ballots ?? []).filter((b: { choice: number }) => b.choice === i).length} ${o}`).join(", ");
    const msg = { title: `🗳️ ${v.audience === "exec" ? "Executive board vote" : "Board vote"} closed: ${v.result}`, body: `${String(v.title).slice(0, 90)} · ${tally}`, url: "#/bvotes/" + id, tag: "bvote-" + id };
    if (!voters.length) continue;
    const { data: subs } = await db.from("push_subscriptions").select("id, endpoint, p256dh, auth").in("user_id", voters);
    await Promise.allSettled((subs ?? []).map(async (s) => {
      try { await webpush.sendNotification({ endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } }, JSON.stringify(msg), { TTL: 60 * 60 * 12 }); }
      catch (err) { const code = (err as { statusCode?: number }).statusCode; if (code === 404 || code === 410) await db.from("push_subscriptions").delete().eq("id", s.id); }
    }));
  }
  return (ids ?? []).length;
}

// ---- Vote reminders: 7 days and 3 days before a member vote closes, and on its last day ----
// Only to members in good standing who haven't voted yet, by app and email. Each goes once.
const MAIL_USER = Deno.env.get("GMAIL_USER") ?? "";
const MAIL_PASS = (Deno.env.get("GMAIL_APP_PASSWORD") ?? "").replace(/\s+/g, "");
const MAIL_NAME = Deno.env.get("MAIL_FROM_NAME") || "KCSO FOPLC Member Hub";
const APP_URL = (Deno.env.get("APP_URL") || "").replace(/\/?$/, "/");
const mailer = MAIL_USER && MAIL_PASS
  ? nodemailer.createTransport({ host: "smtp.gmail.com", port: 465, secure: true, auth: { user: MAIL_USER, pass: MAIL_PASS } })
  : null;
const esc = (t: string) => t.replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c]!);
// ---- Email look: navy banner with the union logo, white card, gold buttons, footer ----
// notify and event-reminders carry the same copy of this block: change both together.
// Replies go to CONTACT: the sending Gmail isn't monitored.
const SIGN_OFF = "KCSO FOPLC";
const CONTACT = "kentcountylea@gmail.com";
const CONFIDENTIAL = "Union business. Confidential and for members only.";
type Mail = { subject: string; lines: string[]; button?: { label: string; url: string }; buttons?: { label: string; url: string; plain?: boolean }[]; foot?: string };
function render(m: Mail) {
  const font = "font-family:Arial,Helvetica,sans-serif";
  const btns = APP_URL ? [...(m.button ? [m.button] : []), ...(m.buttons ?? [])] as { label: string; url: string; plain?: boolean }[] : [];
  const btn = (b: { label: string; url: string; plain?: boolean }) => {
    const bg = b.plain ? "#ffffff" : "#c9a227";
    return `<table role="presentation" cellspacing="0" cellpadding="0" border="0" style="display:inline-table;margin:0 8px 10px 0"><tr><td style="border-radius:8px;background:${bg}">`
      + `<a href="${esc(b.url)}" style="display:inline-block;padding:13px 26px;${font};font-size:16px;font-weight:bold;color:#0b1f3a;text-decoration:none;border-radius:8px;border:2px solid ${b.plain ? "#0b1f3a" : "#c9a227"}">${esc(b.label)}</a></td></tr></table>`;
  };
  const [head, ...rest] = m.lines;
  const logo = APP_URL ? `<td width="64" style="vertical-align:middle;padding-right:14px"><img src="${esc(APP_URL + "icons/logo.png")}" width="56" height="56" alt="FOP" style="display:block;width:56px;height:56px;background:#ffffff;border-radius:50%;padding:4px"></td>` : "";
  const footLinks = [
    ...(APP_URL ? [`<a href="${esc(APP_URL)}" style="color:#0b1f3a;font-weight:bold;text-decoration:underline">Open the Member Hub</a>`] : []),
    `Questions? <a href="mailto:${CONTACT}" style="color:#0b1f3a;text-decoration:underline">${CONTACT}</a>`,
  ].join(" &nbsp;·&nbsp; ");
  const html = `<!DOCTYPE html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="color-scheme" content="light only"><title>${esc(m.subject)}</title></head>
<body style="margin:0;padding:0;background:#eef1f5">
<div style="display:none;max-height:0;overflow:hidden;opacity:0">${esc(rest[0] ?? "")}</div>
<table role="presentation" width="100%" cellspacing="0" cellpadding="0" border="0" style="background:#eef1f5"><tr><td align="center" style="padding:24px 12px">
<table role="presentation" width="100%" cellspacing="0" cellpadding="0" border="0" style="max-width:600px">
  <tr><td style="background:#0b1f3a;padding:18px 24px;border-radius:12px 12px 0 0">
    <table role="presentation" cellspacing="0" cellpadding="0" border="0"><tr>${logo}
      <td style="vertical-align:middle;${font}"><div style="color:#c9a227;font-size:12px;font-weight:bold;letter-spacing:1px;text-transform:uppercase">Kent County Sheriff's Office</div>
      <div style="color:#ffffff;font-size:24px;font-weight:bold;letter-spacing:1px">FOPLC</div></td></tr></table>
  </td></tr>
  <tr><td style="background:#c9a227;height:4px;line-height:4px;font-size:0">&nbsp;</td></tr>
  <tr><td style="background:#ffffff;padding:28px 28px 26px;border-radius:0 0 12px 12px;${font};color:#1f2d3d;font-size:16px;line-height:1.5">
    <h1 style="margin:0 0 16px;font-size:22px;line-height:1.3;color:#0b1f3a">${esc(head ?? "")}</h1>
    ${rest.map((l) => `<p style="margin:0 0 14px;white-space:pre-wrap">${esc(l)}</p>`).join("")}
    ${btns.length ? `<div style="margin:22px 0 6px">${btns.map(btn).join("")}</div>` : ""}
    <p style="margin:22px 0 0;padding-top:16px;border-top:1px solid #e3e8ef;font-weight:bold;color:#0b1f3a">${SIGN_OFF}</p>
  </td></tr>
  <tr><td style="padding:18px 16px 0;${font};font-size:13px;line-height:1.5;color:#5b6b80;text-align:center">
    ${m.foot ? `<p style="margin:0 0 8px">${esc(m.foot)}</p>` : ""}
    <p style="margin:0 0 8px">${footLinks}</p>
    <p style="margin:0;font-style:italic">${CONFIDENTIAL}</p>
  </td></tr>
</table></td></tr></table></body></html>`;
  const text = [...m.lines, ...btns.map((b) => b.label + ": " + b.url), SIGN_OFF, "--",
    ...(m.foot ? [m.foot] : []), ...(APP_URL ? ["Open the Member Hub: " + APP_URL] : []), "Questions? " + CONTACT, CONFIDENTIAL].join("\n\n");
  return { html, text };
}

const STAGES = [
  { key: "last", hours: 24, title: "⏰ Last day to vote", lead: "Voting closes" },
  { key: "3d", hours: 72, title: "🗳️ 3 days left to vote", lead: "Voting closes" },
  { key: "7d", hours: 168, title: "🗳️ One week left to vote", lead: "Voting closes" },
];

async function remindVoters(now: Date) {
  const hour = +new Intl.DateTimeFormat("en-US", { timeZone: "America/Detroit", hour: "2-digit", hourCycle: "h23" }).format(now);
  const { data: polls, error } = await db.from("polls").select("id, title, opens_at, closes_at")
    .is("closed_early_at", null).lte("opens_at", now.toISOString()).gt("closes_at", now.toISOString());
  if (error) throw error;
  let n = 0;
  for (const p of polls ?? []) {
    const left = (new Date(p.closes_at).getTime() - now.getTime()) / 3600_000;
    const length = (new Date(p.closes_at).getTime() - new Date(p.opens_at).getTime()) / 3600_000;
    const stage = STAGES.find((s) => left <= s.hours);
    if (!stage) continue;
    if (length <= stage.hours + 12) continue;                       // the "vote is open" message already covered this point
    if ((hour < 8 || hour >= 21) && left > 10) continue;            // not overnight, unless time is running out
    const { error: dup } = await db.from("email_log").insert({ key: `poll_remind:${p.id}:${stage.key}` });
    if (dup) continue;                                              // already sent
    const { data: targets } = await db.rpc("poll_reminder_targets", { p_poll: p.id });
    const ids = (targets ?? []).map((t: { id: string }) => t.id);
    if (!ids.length) continue;
    const closes = new Date(p.closes_at).toLocaleString("en-US", { timeZone: "America/Detroit", weekday: "long", month: "short", day: "numeric", hour: "numeric", minute: "2-digit" });
    const msg = { title: stage.title, body: `${String(p.title).slice(0, 90)} · closes ${closes}`, url: "#/votes/" + p.id, tag: "poll-remind-" + p.id };
    const { data: subs } = await db.from("push_subscriptions").select("id, endpoint, p256dh, auth").in("user_id", ids);
    await Promise.allSettled((subs ?? []).map(async (s) => {
      try { await webpush.sendNotification({ endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } }, JSON.stringify(msg), { TTL: 60 * 60 * 12 }); }
      catch (err) { const code = (err as { statusCode?: number }).statusCode; if (code === 404 || code === 410) await db.from("push_subscriptions").delete().eq("id", s.id); }
    }));
    if (mailer) {
      const to = [...new Set((targets ?? []).map((t: { email: string | null }) => (t.email ?? "").toLowerCase()).filter((e: string) => /^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(e)))] as string[];
      const from = `"${MAIL_NAME.replace(/"/g, "")}" <${MAIL_USER}>`;
      const subject = `${stage.key === "last" ? "Last day to vote" : stage.key === "3d" ? "3 days left to vote" : "One week left to vote"}: ${String(p.title).slice(0, 80)}`;
      const lines = [stage.title.replace(/^\S+\s/, ""), String(p.title), `${stage.lead} ${closes}. You haven't voted yet.`, "Tap the button to open the vote in the Member Hub. Your ballot is secret."];
      const { html, text } = render({ subject, lines, button: { label: "Open the vote", url: APP_URL + "?vote=" + p.id },
        foot: "Sent because you haven't voted yet. Once you vote, the reminders stop." });
      for (let i = 0; i < to.length; i += 50) {
        const batch = to.slice(i, i + 50);
        try { await mailer.sendMail(batch.length === 1 ? { from, replyTo: CONTACT, to: batch[0], subject, html, text } : { from, replyTo: CONTACT, to: from, bcc: batch, subject, html, text }); }
        catch (e) { console.error("reminder email failed", (e as Error).message); }
      }
    }
    n++;
  }
  return n;
}

// ---- Scheduled nominations: announce them (app + email to every member) when they open ----
async function announceNominations(now: Date) {
  const hour = +new Intl.DateTimeFormat("en-US", { timeZone: "America/Detroit", hour: "2-digit", hourCycle: "h23" }).format(now);
  const { data: els, error } = await db.from("elections").select("id, seat, details, nominations_open, nominations_close, announce")
    .eq("status", "nominating").is("poll_id", null).eq("announce", true)
    .lte("nominations_open", now.toISOString()).gt("nominations_close", now.toISOString());
  if (error) throw error;
  let n = 0;
  for (const e of els ?? []) {
    const left = (new Date(e.nominations_close).getTime() - now.getTime()) / 3600_000;
    if ((hour < 8 || hour >= 21) && left > 24) continue;              // announce in the morning, not overnight
    const { error: dup } = await db.from("email_log").insert({ key: "election_open:" + e.id });
    if (dup) continue;                                                // already announced (or announced when created)
    const closes = new Date(e.nominations_close).toLocaleString("en-US", { timeZone: "America/Detroit", weekday: "short", month: "short", day: "numeric", hour: "numeric", minute: "2-digit" });
    const msg = { title: "🗳️ Nominations open: " + String(e.seat).slice(0, 60), body: "Nominate a member, or yourself, by " + closes + ".", url: "#/elections/" + e.id, tag: "election-" + e.id };
    const { data: subs } = await db.from("push_subscriptions").select("id, endpoint, p256dh, auth, profiles!inner(active)").eq("profiles.active", true);
    await Promise.allSettled((subs ?? []).map(async (s) => {
      try { await webpush.sendNotification({ endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } }, JSON.stringify(msg), { TTL: 60 * 60 * 24 }); }
      catch (err) { const code = (err as { statusCode?: number }).statusCode; if (code === 404 || code === 410) await db.from("push_subscriptions").delete().eq("id", s.id); }
    }));
    if (mailer) {
      const { data: all } = await db.from("profiles").select("email").eq("active", true);
      const to = [...new Set((all ?? []).map((x: { email: string | null }) => (x.email ?? "").toLowerCase()).filter((x: string) => /^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(x)))] as string[];
      const from = `"${MAIL_NAME.replace(/"/g, "")}" <${MAIL_USER}>`;
      const lines = ["Nominations are open for " + e.seat, `The ${e.seat} seat on the board is open. Nominate a member in good standing, or yourself, by ${closes}. A nomination doesn't need a second.`,
        ...(e.details ? [String(e.details).slice(0, 600)] : []), "Once nominations close, the board confirms who accepts. Then a secret-ballot vote opens for everyone."];
      const url = APP_URL + "?election=" + e.id;
      const subject = "Nominations open: " + String(e.seat).slice(0, 80);
      const { html, text } = render({ subject, lines, button: { label: "Make a nomination", url } });
      for (let i = 0; i < to.length; i += 50) {
        const batch = to.slice(i, i + 50);
        try { await mailer.sendMail(batch.length === 1 ? { from, replyTo: CONTACT, to: batch[0], subject, html, text } : { from, replyTo: CONTACT, to: from, bcc: batch, subject, html, text }); }
        catch (err) { console.error("nominations email failed", (err as Error).message); }
      }
    }
    n++;
  }
  return n;
}
