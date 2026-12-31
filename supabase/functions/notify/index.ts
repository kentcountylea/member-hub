// Supabase Edge Function: "notify"
// Sends push notifications to members' phones.
// The app calls this with { type, id }. This function decides who receives
// what and writes the text itself, so nobody can send arbitrary messages.
//
// Secrets needed (Supabase → Edge Functions → Secrets):
//   VAPID_PUBLIC_KEY, VAPID_PRIVATE_KEY   (from the app: More → Admin → Notifications setup)
//   VAPID_SUBJECT (optional)              e.g. mailto:board@yourunion.org
//   GMAIL_USER, GMAIL_APP_PASSWORD        the union Gmail and its App Password, for vote emails
//   APP_URL                               the app's web address, for links in emails
//   MAIL_FROM_NAME (optional)             sender name, e.g. KCSO FOPLC Member Hub
// Without GMAIL_USER and GMAIL_APP_PASSWORD, push notifications still work and no email is sent.
// SUPABASE_URL, SUPABASE_ANON_KEY and SUPABASE_SERVICE_ROLE_KEY are provided automatically.

import { createClient } from "npm:@supabase/supabase-js@2";
import webpush from "npm:web-push@3.6.7";
import nodemailer from "npm:nodemailer@6.9.16";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json" } });

const URL_ = Deno.env.get("SUPABASE_URL")!;
const ANON = Deno.env.get("SUPABASE_ANON_KEY")!;
const SERVICE = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
webpush.setVapidDetails(
  Deno.env.get("VAPID_SUBJECT") || "mailto:admin@example.org",
  Deno.env.get("VAPID_PUBLIC_KEY")!,
  Deno.env.get("VAPID_PRIVATE_KEY")!,
);

// ---- Email (union Gmail) ----
const MAIL_USER = Deno.env.get("GMAIL_USER") ?? "";
const MAIL_PASS = (Deno.env.get("GMAIL_APP_PASSWORD") ?? "").replace(/\s+/g, "");
const MAIL_NAME = Deno.env.get("MAIL_FROM_NAME") || "KCSO FOPLC Member Hub";
const APP_URL = (Deno.env.get("APP_URL") || "").replace(/\/?$/, "/");
const mailer = MAIL_USER && MAIL_PASS
  ? nodemailer.createTransport({ host: "smtp.gmail.com", port: 465, secure: true, auth: { user: MAIL_USER, pass: MAIL_PASS } })
  : null;
const esc = (s: string) => s.replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c]!);
const detroit = (iso: string) => new Date(iso).toLocaleString("en-US", { timeZone: "America/Detroit", weekday: "short", month: "short", day: "numeric", hour: "numeric", minute: "2-digit" });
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
// One message per 50 people, everyone in Bcc, so no one sees anyone else's address.
async function sendMail(to: string[], m: Mail): Promise<number> {
  const list = [...new Set(to.filter((e) => /^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(e)).map((e) => e.toLowerCase()))];
  if (!mailer || !list.length) return 0;
  const { html, text } = render(m);
  const from = `"${MAIL_NAME.replace(/"/g, "")}" <${MAIL_USER}>`;
  let sent = 0;
  for (let i = 0; i < list.length; i += 50) {
    const batch = list.slice(i, i + 50);
    try {
      await mailer.sendMail(batch.length === 1 ? { from, replyTo: CONTACT, to: batch[0], subject: m.subject, html, text } : { from, replyTo: CONTACT, to: from, bcc: batch, subject: m.subject, html, text });
      sent += batch.length;
    } catch (e) { console.error("email failed", (e as Error).message); }
  }
  return sent;
}
// Each email goes out once: the first caller to record its key sends it.
// deno-lint-ignore no-explicit-any
async function once(db: any, key: string): Promise<boolean> {
  const { error } = await db.from("email_log").insert({ key: key.slice(0, 200) });
  if (!error) return true;
  if (error.code !== "23505") console.error("email_log", error.message);
  return false;
}
// deno-lint-ignore no-explicit-any
async function emailsOf(db: any, ids: string[]): Promise<string[]> {
  if (!ids.length) return [];
  const { data } = await db.from("profiles").select("email").in("id", ids).eq("active", true);
  return (data ?? []).map((p: { email: string | null }) => p.email ?? "").filter(Boolean);
}

const recent = (iso: string, minutes = 5) => Date.now() - new Date(iso).getTime() < minutes * 60_000;
const short = (s: string, n = 140) => (s.length > n ? s.slice(0, n - 1) + "…" : s);

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  try {
    const { type, id, user: who, person, email: newEmail } = await req.json();

    // Someone without an account asked for an invite. The caller isn't signed in, so nothing they send is
    // used: this only runs for a new request that hasn't been announced. The alert goes to the board only.
    if (type === "invite_request") {
      const svc = createClient(URL_, SERVICE);
      const { data: fresh, error: e1 } = await svc.from("invite_requests").update({ alerted_at: new Date().toISOString() })
        .eq("status", "pending").is("alerted_at", null).gt("created_at", new Date(Date.now() - 15 * 60_000).toISOString()).select("id, full_name, note");
      if (e1) throw e1;
      if (!fresh?.length) return json({ ok: true });
      // Board members aren't on the dues list: email them their own board link, only at the address on file.
      const left: { full_name: string; note: string | null }[] = [];
      for (const q of fresh) {
        const { data: b, error: e3 } = await svc.rpc("board_join_claim", { p_request: q.id });
        if (e3) console.error("board_join_claim", e3.message);
        if (!b) { left.push(q); continue; }
        const sent = b.wait || await sendMail([b.email], { subject: "Finish joining the " + MAIL_NAME,
          lines: ["Your board member link", `${b.name}, tap the button to create your ${MAIL_NAME} account. Your board access is already set up, so no one has to approve it.`,
            "The link works once and is just for you. Please don't forward it."],
          button: { label: "Create my account", url: APP_URL + "?join=" + encodeURIComponent(b.code) },
          foot: "Sent because someone asked to join with your name. If it wasn't you, ignore this email and let the board know." }) > 0;
        const { error: e4 } = await svc.rpc("board_join_done", { p_request: q.id, p_code: b.code, p_sent: sent });
        if (e4) console.error("board_join_done", e4.message);
        if (e4 || !sent) left.push(q);
      }
      if (!left.length) return json({ ok: true });
      // The name and what's wrong, so the board can decide from the alert.
      const why = /^Tried to join with employee # \S+: (.+?)\.?$/.exec(left[0].note ?? "")?.[1] ?? "asked to join without an employee number";
      const { count } = await svc.from("invite_requests").select("id", { count: "exact", head: true }).eq("status", "pending");
      const { data: board, error: e2 } = await svc.from("push_subscriptions").select("id, endpoint, p256dh, auth, profiles!inner(role, active)")
        .eq("profiles.active", true).in("profiles.role", ["board", "admin"]);
      if (e2) throw e2;
      const text = JSON.stringify({ title: "🙋 New request to join", body: `${short(left[0].full_name, 60)}: ${short(why, 110)}. Tap to approve or decline.${(count ?? 1) > 1 ? ` ${count} people are waiting.` : ""}`, url: "#/admin/requests", tag: "invite-requests" });
      await Promise.allSettled((board ?? []).map(async (s) => {
        try { await webpush.sendNotification({ endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } }, text, { TTL: 60 * 60 * 24 }); }
        catch (e) {
          const code = (e as { statusCode?: number }).statusCode;
          if (code === 404 || code === 410) await svc.from("push_subscriptions").delete().eq("id", s.id);
        }
      }));
      return json({ ok: true });
    }

    // Who is calling?
    const userClient = createClient(URL_, ANON, { global: { headers: { Authorization: req.headers.get("Authorization") ?? "" } } });
    const { data: { user } } = await userClient.auth.getUser();
    if (!user) return json({ error: "Not signed in" }, 401);

    const db = createClient(URL_, SERVICE);
    const { data: me } = await db.from("profiles").select("id, role, active, full_name, badge_number, created_at").eq("id", user.id).single();
    if (!me?.active) return json({ error: "Not an active member" }, 403);
    const isBoard = me.role === "board" || me.role === "admin";
    const isAdmin = me.role === "admin";

    // ---- Email-only requests ----
    if (type === "email_test") {
      // An administrator checks that email works. Goes only to their own address.
      if (!isAdmin) return json({ error: "Not allowed" }, 403);
      if (!mailer) return json({ error: "Email isn't set up yet: add GMAIL_USER and GMAIL_APP_PASSWORD to the notify function's secrets." }, 400);
      const n = await sendMail([user.email ?? ""], { subject: "Test email from the " + MAIL_NAME,
        lines: ["Email is working", "This is a test from the " + MAIL_NAME + ". If you're reading it, vote emails and voting links will reach members.",
          "If it landed in spam, mark it \"Not spam\" so future emails arrive in the inbox."], foot: "Sent because an administrator tapped Send me a test email." });
      return n ? json({ emailed: n }) : json({ error: "Gmail refused the email. Check the App Password in the function's secrets." }, 502);
    }
    if (type === "add_member") {
      // A board member creates an account for someone. The database checks who is asking and the details, and
      // supplies a one-time code. The person gets an emailed link to set their own password.
      if (!isBoard) return json({ error: "Only board members can add members." }, 403);
      if (!mailer) return json({ error: "Email isn't set up, so they couldn't get their link. Send an invite instead." }, 400);
      const p = person ?? {};
      const str = (v: unknown, n: number) => String(v ?? "").trim().slice(0, n);
      const email = str(p.email, 254).toLowerCase();
      const { data: start, error: e1 } = await userClient.rpc("manual_add_start", { p_name: str(p.name, 200), p_email: email, p_phone: str(p.phone, 30), p_badge: str(p.badge, 20), p_confirm: p.confirm === true });
      if (e1) return json({ error: e1.message }, 400);
      if (start.ask) return json({ ask: start.ask });
      const { data: made, error: e2 } = await db.auth.admin.createUser({ email, email_confirm: true,
        user_metadata: { invite_code: start.code, preferred_name: str(p.preferred, 60) || null, phone: str(p.phone, 30),
          seniority_date: /^\d{4}-\d{2}-\d{2}$/.test(p.seniority ?? "") ? p.seniority : null, job: str(p.job, 40) || null } });
      if (e2 || !made?.user) {
        console.error("add_member", e2?.message);
        await db.from("invite_codes").update({ revoked: true }).eq("code", start.code).is("used_by", null);
        return json({ error: "The account couldn't be created. Check the details and try again." }, 502);
      }
      const newId = made.user.id;
      const { data: prof } = await db.from("profiles").select("full_name, dues_employee_id, seniority_check").eq("id", newId).single();
      // Only an administrator can decide someone who isn't on the dues list may vote.
      let standing = !!prof?.dues_employee_id;
      if (!standing && isAdmin && p.standing === true) {
        const { error: e3 } = await userClient.rpc("member_set_status", { p_user: newId, p_roster: null, p_status: "keep", p_note: "Added by hand" });
        if (e3) console.error("add_member status", e3.message); else standing = true;
      }
      const { data: link, error: e4 } = await db.auth.admin.generateLink({ type: "recovery", email, options: { redirectTo: APP_URL + "?welcome=1" } });
      if (e4) console.error("add_member link", e4.message);
      const url = link?.properties?.action_link;
      const emailed = url ? await sendMail([email], { subject: "Finish setting up your " + MAIL_NAME + " account",
        lines: ["Your account is ready", `${prof?.full_name ?? "Hello"}, ${me.full_name} from the KCSO FOPLC board set up your account in the ${MAIL_NAME}, the union's app.`,
          "Tap the button to choose your password and sign in. The link works once, for 24 hours.",
          "If it expires, open the app and tap \"Forgot password?\" to get a new one."],
        button: { label: "Set my password", url }, foot: "Sent because a board member added you. If you don't know why you got this, reply to this email." }) : 0;
      return json({ id: newId, name: prof?.full_name, on_list: !!prof?.dues_employee_id, standing, seniority: prof?.seniority_check ?? null, emailed: emailed > 0 });
    }
    if (type === "change_email") {
      // An administrator changes someone's email, which is also their sign-in. The database checks who is asking
      // and the address, then records it. A short notice goes to the old and the new address.
      if (!isAdmin) return json({ error: "Only an administrator can change an email." }, 403);
      const email = String(newEmail ?? "").trim().toLowerCase().slice(0, 255);
      const { data: chk, error: e1 } = await userClient.rpc("member_email_check", { p_id: id, p_email: email });
      if (e1) return json({ error: e1.message }, 400);
      const { error: e2 } = await db.auth.admin.updateUserById(id, { email, email_confirm: true });
      if (e2) { console.error("change_email", e2.message); return json({ error: "The email couldn't be changed. Check it and try again." }, 502); }
      const { error: e3 } = await userClient.rpc("member_email_finish", { p_id: id, p_email: email });
      if (e3) { console.error("change_email finish", e3.message); return json({ error: "The sign-in changed, but their page didn't update. Save the same email again." }, 502); }
      const by = `${me.full_name} from the KCSO FOPLC board`;
      const toNew = await sendMail([email], { subject: "Your " + MAIL_NAME + " email was changed",
        lines: ["This is now your sign-in email", `${chk.name}, ${by} changed the email on your ${MAIL_NAME} account to this one.`,
          "Use this address to sign in from now on. Your password is the same."], foot: "Sent because the email on your account was changed. If you didn't expect this, reply to this email." });
      const toOld = chk.old ? await sendMail([chk.old], { subject: "Your " + MAIL_NAME + " email was changed",
        lines: ["Your sign-in email was changed", `${chk.name}, ${by} changed the email on your ${MAIL_NAME} account. This address no longer signs you in. Your password is the same.`,
          "If you didn't ask for this, reply to this email right away."], foot: "Sent to your old address so your sign-in can't change without you knowing." }) : 0;
      return json({ ok: true, told_new: toNew > 0, told_old: toOld > 0 });
    }
    if (type === "vote_receipt") {
      // A member just voted in a member vote: confirm it to the email on their account. Never says how they voted.
      const { data: v } = await db.from("poll_voters").select("receipt").eq("poll_id", id).eq("user_id", me.id).maybeSingle();
      if (!v) return json({ error: "Not allowed" }, 403);
      const { data: p } = await db.from("polls").select("title").eq("id", id).single();
      if (!p || !(await once(db, `poll_receipt:${id}:${me.id}`))) return json({ emailed: 0 });
      const n = await sendMail([user.email ?? ""], { subject: "Your ballot was recorded: " + short(p.title, 80),
        lines: ["Your ballot was recorded", `Your secret ballot in "${p.title}" was counted. Your receipt code is ${v.receipt}.`,
          `This confirmation goes to ${user.email}, the email on your Member Hub account. Each member can vote once. Ballots are secret, so this email doesn't say how you voted.`,
          "If you didn't vote, tell the board right away: someone may be using your account."],
        button: { label: "See the vote", url: APP_URL + "?vote=" + id } });
      return json({ emailed: n });
    }
    if (type === "board_vote_receipt") {
      // A board member just voted (or changed their vote): confirm it, with their choice, to the email on their account.
      const { data: b } = await db.from("board_vote_ballots").select("choice, cast_at").eq("vote_id", id).eq("user_id", me.id).maybeSingle();
      if (!b || !recent(b.cast_at)) return json({ error: "Not allowed" }, 403);
      const { data: v } = await db.from("board_votes").select("title, options, audience").eq("id", id).single();
      if (!v || !(await once(db, `bvote_receipt:${id}:${me.id}:${b.cast_at}`))) return json({ emailed: 0 });
      const ex = v.audience === "exec" ? "executive board vote" : "board vote";
      const n = await sendMail([user.email ?? ""], { subject: "Your vote was recorded: " + short(v.title, 80),
        lines: ["Your vote was recorded", `Your ${ex} on "${v.title}": ${(v.options as string[])[b.choice] ?? "?"}.`, `Recorded ${detroit(b.cast_at)}.`,
          `This confirmation goes to ${user.email}, the email on your Member Hub account. You can change your vote until it closes, and you'll get a new confirmation each time.`,
          "If you didn't vote, tell the President right away: someone may be using your account."],
        button: { label: "See the vote", url: APP_URL + "?bvote=" + id } });
      return json({ emailed: n });
    }

    let audience: "all" | "board" | "admins" | "user" | "users" | "people" = "all";
    let mail: { to: string[]; key: string; m: Mail } | null = null;

    if (type === "election_nominated" || type === "election_nominee_added") {
      // Tell a nominee they were nominated, with Accept and Decline. Once per nominee per election.
      const { data: e } = await db.from("elections").select("seat, status, poll_id, nominations_close").eq("id", id).single();
      if (!e || e.status !== "nominating" || e.poll_id) return json({ error: "Not allowed" }, 403);
      let nominee: string | null = null;
      if (type === "election_nominated") {
        const { data: n } = await db.from("election_nominations").select("nominee_id, nominee_roster_id").eq("election_id", id).eq("nominator_id", me.id).maybeSingle();
        nominee = n?.nominee_id ?? null;
        if (!nominee && n?.nominee_roster_id) {
          // Nominated someone who hasn't joined the app: email them at the contact-list address; the buttons take them to join.
          if (!(await once(db, `nominated:${id}:r${n.nominee_roster_id}`))) return json({ sent: 0 });
          const { data: rr } = await db.from("member_roster").select("email, full_name").eq("id", n.nominee_roster_id).single();
          const answerBy = new Date(e.nominations_close) > new Date() ? detroit(e.nominations_close) : "as soon as you can";
          const emailed = mailer && rr?.email ? await sendMail([rr.email], { subject: "You've been nominated for " + short(e.seat, 80),
            lines: ["You've been nominated for " + e.seat, `A member nominated you for the ${e.seat} seat on the board. Do you accept the nomination?`,
              `Answer in the KCSO FOPLC Member Hub, the union's app. If you haven't joined yet, it takes about two minutes with your County employee number (it's on your paystub). Please answer by ${answerBy}.`,
              "If you accept, your name goes on the ballot. If you decline, you won't be on it."],
            buttons: [{ label: "Accept", url: APP_URL + "?election=" + id + "&answer=accept" }, { label: "Decline", url: APP_URL + "?election=" + id + "&answer=decline", plain: true }] }) : 0;
          return json({ sent: 0, emailed });
        }
      } else {
        if (!isBoard) return json({ error: "Not allowed" }, 403);
        nominee = typeof who === "string" ? who : null;
      }
      if (!nominee || nominee === me.id) return json({ sent: 0 });
      const { data: row } = await db.from("election_nominees").select("status").eq("election_id", id).eq("user_id", nominee).maybeSingle();
      if (!row || row.status !== "pending") return json({ sent: 0 });
      if (!(await once(db, `nominated:${id}:${nominee}`))) return json({ sent: 0 });
      const { data: np } = await db.from("profiles").select("email, full_name").eq("id", nominee).single();
      const answerBy = new Date(e.nominations_close) > new Date() ? detroit(e.nominations_close) : "as soon as you can";
      let emailed = 0;
      if (mailer && np?.email) emailed = await sendMail([np.email], { subject: "You've been nominated for " + short(e.seat, 80),
        lines: ["You've been nominated for " + e.seat, `You were nominated for the ${e.seat} seat on the board. Do you accept the nomination?`,
          `If you accept, your name goes on the ballot. If you decline, you won't be on it. Please answer by ${answerBy}.`],
        buttons: [{ label: "Accept", url: APP_URL + "?election=" + id + "&answer=accept" }, { label: "Decline", url: APP_URL + "?election=" + id + "&answer=decline", plain: true }] });
      const { data: subs } = await db.from("push_subscriptions").select("id, endpoint, p256dh, auth").eq("user_id", nominee);
      let sent = 0;
      const payload = JSON.stringify({ title: "🗳️ You've been nominated: " + short(e.seat, 50), body: "Tap to accept or decline the nomination.", url: "#/elections/" + id, tag: "nominated-" + id });
      await Promise.allSettled((subs ?? []).map(async (s) => {
        try { await webpush.sendNotification({ endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } }, payload, { TTL: 60 * 60 * 24 }); sent++; }
        catch (err) { const code = (err as { statusCode?: number }).statusCode; if (code === 404 || code === 410) await db.from("push_subscriptions").delete().eq("id", s.id); }
      }));
      return json({ sent, emailed });
    }
    let target: string | null = null;
    let targets: string[] = [];
    let msg: { title: string; body: string; url: string; tag?: string };

    if (type === "new_member") {
      // Sent by the new member's own app right after they join with an invite code.
      if (Date.now() - new Date(me.created_at).getTime() > 15 * 60 * 1000) return json({ error: "Not allowed" }, 403);
      const { data: inv } = await db.from("invite_codes").select("created_by, role").eq("used_by", me.id).maybeSingle();
      let by = "";
      if (inv?.created_by) { const { data: p } = await db.from("profiles").select("full_name").eq("id", inv.created_by).maybeSingle(); by = p?.full_name ?? ""; }
      audience = "admins";
      msg = { title: "👋 New member joined", body: `${me.full_name}${me.badge_number ? " (#" + me.badge_number + ")" : ""}${inv && inv.role !== "member" ? " as " + inv.role : ""}${by ? " · invited by " + by : !inv ? " · joined with their employee number" : ""}`, url: "#/admin/members", tag: "join-" + me.id };
    } else if (type === "member_added") {
      // Sent by the board member's app right after they add someone by hand.
      if (!isBoard) return json({ error: "Not allowed" }, 403);
      const { data: inv } = await db.from("invite_codes").select("used_at").eq("used_by", id).eq("created_by", me.id).maybeSingle();
      if (!inv?.used_at || !recent(inv.used_at)) return json({ error: "Not found" }, 404);
      const { data: p } = await db.from("profiles").select("full_name").eq("id", id).single();
      audience = "admins";
      msg = { title: "👋 New member added", body: `${p?.full_name ?? "Someone"} · added by ${me.full_name}`, url: "#/admin/member/" + id };
    } else if (type === "announcement") {
      if (!isBoard) return json({ error: "Not allowed" }, 403);
      const { data: a } = await db.from("announcements").select("title, body").eq("id", id).single();
      if (!a) return json({ error: "Not found" }, 404);
      msg = { title: "📢 " + a.title, body: short(a.body), url: "#/home", tag: "ann-" + id };
    } else if (type === "poll") {
      if (!isAdmin) return json({ error: "Not allowed" }, 403);
      const { data: p } = await db.from("polls").select("title, opens_at, closes_at").eq("id", id).single();
      if (!p) return json({ error: "Not found" }, 404);
      const later = new Date(p.opens_at) > new Date();
      msg = { title: later ? "🗳️ Vote scheduled" : "🗳️ New vote is open", body: p.title, url: "#/votes/" + id, tag: "poll-" + id };
      const { data: all } = await db.from("profiles").select("email").eq("active", true).neq("id", me.id);
      mail = { to: (all ?? []).map((x: { email: string | null }) => x.email ?? ""), key: "poll_open:" + id, m: {
        subject: (later ? "Vote coming up: " : "Vote now: ") + short(p.title, 90),
        lines: [later ? "A union vote is coming up" : "A union vote is open", p.title,
          later ? `Voting opens ${detroit(p.opens_at)} and closes ${detroit(p.closes_at)}.` : `Voting closes ${detroit(p.closes_at)}.`,
          "Tap the button to open the vote in the Member Hub. Your ballot is secret, and you can vote once."],
        button: { label: "Open the vote", url: APP_URL + "?vote=" + id } } };
    } else if (type === "election_open") {
      // Nominations just opened for a board seat. Goes to every member, by app and email.
      if (!isAdmin) return json({ error: "Not allowed" }, 403);
      const { data: e } = await db.from("elections").select("seat, created_by, created_at, nominations_close").eq("id", id).single();
      if (!e || e.created_by !== me.id || !recent(e.created_at)) return json({ error: "Not allowed" }, 403);
      msg = { title: "🗳️ Nominations open: " + short(e.seat, 60), body: "Nominate a member, or yourself, by " + detroit(e.nominations_close) + ".", url: "#/elections/" + id, tag: "election-" + id };
      const { data: all } = await db.from("profiles").select("email").eq("active", true).neq("id", me.id);
      mail = { to: (all ?? []).map((x: { email: string | null }) => x.email ?? ""), key: "election_open:" + id, m: {
        subject: "Nominations open: " + short(e.seat, 80),
        lines: ["Nominations are open for " + e.seat, `The ${e.seat} seat on the board is open. Nominate a member in good standing, or yourself, by ${detroit(e.nominations_close)}. A nomination doesn't need a second.`,
          "Once nominations close, the board confirms who accepts. Then a secret-ballot vote opens for everyone."],
        button: { label: "Make a nomination", url: APP_URL + "?election=" + id } } };
    } else if (type === "survey") {
      if (!isBoard) return json({ error: "Not allowed" }, 403);
      const { data: v } = await db.from("surveys").select("title, status").eq("id", id).single();
      if (!v || v.status !== "open") return json({ error: "Not found" }, 404);
      msg = { title: "📋 New survey", body: v.title + " · anonymous, a few minutes", url: "#/surveys/" + id, tag: "survey-" + id };
    } else if (type === "bargain") {
      const { data: mine } = await db.from("bargain_suggestions").select("created_at").eq("author_id", me.id).eq("status", "pending").order("created_at", { ascending: false }).limit(1);
      if (!mine?.length || !recent(mine[0].created_at)) return json({ error: "Not allowed" }, 403);
      audience = "board";
      msg = { title: "🤝 New bargaining suggestion", body: "A member sent a 2027 bargaining suggestion. Waiting for board review.", url: "#/bargain/review", tag: "bargain" };
    } else if (type === "board_message") {
      // A member wrote to the board. Only allowed right after they actually posted in their own thread.
      const { data: t } = await db.from("threads").select("member_id, subject, to_user, to_exec").eq("id", id).single();
      const { data: last } = await db.from("thread_messages").select("sender_id, created_at").eq("thread_id", id).order("created_at", { ascending: false }).limit(1).single();
      if (!t || t.member_id !== me.id || !last || last.sender_id !== me.id || !recent(last.created_at)) return json({ error: "Not allowed" }, 403);
      // Sent to one board member: notify only them, unless they've left the board.
      let direct = false;
      if (t.to_user) {
        const { data: r } = await db.from("profiles").select("role, active").eq("id", t.to_user).maybeSingle();
        direct = !!r && r.active && (r.role === "board" || r.role === "admin");
      }
      // Sent to the executive board: only the President, Vice President, Secretary and Treasurer (whole board if none hold those titles).
      let execIds: string[] = [];
      if (!direct && t.to_exec) {
        const { data: bd } = await db.from("profiles").select("id, title").eq("active", true).in("role", ["board", "admin"]);
        const execT = (x: string | null) => ["president", "vice president", "secretary", "treasurer", "secretary treasurer"].includes((x ?? "").replace(/[^A-Za-z]+/g, " ").trim().toLowerCase());
        execIds = (bd ?? []).filter((b: { title: string | null }) => execT(b.title)).map((b: { id: string }) => b.id);
      }
      if (direct) { audience = "users"; targets = [t.to_user]; } else if (execIds.length) { audience = "users"; targets = execIds; } else audience = "board";
      msg = { title: direct ? "New message for you" : execIds.length ? "New message for the executive board" : "New message for the board", body: `${me.full_name}: ${t.subject}`, url: "#/board/" + id, tag: "thread-" + id };
    } else if (type === "board_chat") {
      // A board member posted in board chat. Notify the rest of the board, except anyone who muted the topic.
      if (!isBoard) return json({ error: "Not allowed" }, 403);
      const { data: post } = await db.from("board_posts").select("topic_id, author_id, body, created_at, poll_options").eq("id", id).single();
      if (!post || post.author_id !== me.id || !recent(post.created_at)) return json({ error: "Not allowed" }, 403);
      const { data: topic } = await db.from("board_topics").select("title, audience").eq("id", post.topic_id).single();
      const { data: muted } = await db.from("board_reads").select("user_id").eq("topic_id", post.topic_id).eq("muted", true);
      const { data: everyone } = await db.from("profiles").select("id, title").eq("active", true).in("role", ["board", "admin"]);
      // Executive board topics only go to the President, Vice President, Secretary and Treasurer.
      const execTitle = (t: string | null) => ["president", "vice president", "secretary", "treasurer", "secretary treasurer"].includes((t ?? "").trim().replace(/[^A-Za-z]+/g, " ").trim().toLowerCase());
      const isExecTopic = topic?.audience === "exec";
      if (isExecTopic && !execTitle((everyone ?? []).find((b: { id: string }) => b.id === me.id)?.title ?? null)) return json({ error: "Not allowed" }, 403);
      const board = (everyone ?? []).filter((b: { title: string | null }) => !isExecTopic || execTitle(b.title));
      const skip = new Set([me.id, ...(muted ?? []).map((m: { user_id: string }) => m.user_id)]);
      audience = "users"; targets = (board ?? []).map((b: { id: string }) => b.id).filter((x: string) => !skip.has(x));
      if (!targets.length) return json({ sent: 0 });
      msg = { title: `${isExecTopic ? "Executive board" : "Board chat"}: ${short(topic?.title ?? "", 60)}`, body: `${me.full_name}: ${post.poll_options ? "📊 Poll: " : ""}${short(post.body, 120)}`, url: "#/boardchat/" + post.topic_id, tag: "bchat-" + post.topic_id };
    } else if (type === "board_vote" || type === "board_vote_result") {
      // A board vote was started, or just closed. Goes to everyone who votes on it.
      if (!isBoard) return json({ error: "Not allowed" }, 403);
      const { data: v } = await db.from("board_votes").select("title, audience, created_by, created_at, status, closed_at, result, options").eq("id", id).single();
      if (!v) return json({ error: "Not found" }, 404);
      const { data: everyone } = await db.from("profiles").select("id, title").eq("active", true).in("role", ["board", "admin"]);
      const execTitle = (t: string | null) => ["president", "vice president", "secretary", "treasurer", "secretary treasurer"].includes((t ?? "").trim().replace(/[^A-Za-z]+/g, " ").trim().toLowerCase());
      const anyExec = (everyone ?? []).some((b: { title: string | null }) => execTitle(b.title));
      const voters = (everyone ?? []).filter((b: { title: string | null }) => v.audience !== "exec" || !anyExec || execTitle(b.title)).map((b: { id: string }) => b.id);
      if (!voters.includes(me.id)) return json({ error: "Not allowed" }, 403);
      const ex = v.audience === "exec" ? "Executive board vote" : "Board vote";
      if (type === "board_vote") {
        if (v.created_by !== me.id || !recent(v.created_at)) return json({ error: "Not allowed" }, 403);
        msg = { title: `🗳️ ${ex}: please vote`, body: `${short(v.title, 100)} · from ${me.full_name}`, url: "#/bvotes/" + id, tag: "bvote-" + id };
        mail = { to: await emailsOf(db, voters.filter((x: string) => x !== me.id)), key: "bvote_open:" + id, m: {
          subject: `${ex}: please vote`,
          lines: [`${ex}: please vote`, v.title, `Started by ${me.full_name}. It closes when one choice gets more than half of the board, or when everyone has voted.`,
            "Tap the button to open the vote in the Member Hub."],
          button: { label: "Open the vote", url: APP_URL + "?bvote=" + id } } };
      } else {
        if (v.status !== "closed" || !v.closed_at || !recent(v.closed_at)) return json({ error: "Not allowed" }, 403);
        const { data: ballots } = await db.from("board_vote_ballots").select("choice").eq("vote_id", id);
        const tally = (v.options as string[]).map((o, i) => `${(ballots ?? []).filter((b: { choice: number }) => b.choice === i).length} ${o}`).join(", ");
        msg = { title: `🗳️ ${ex} closed: ${short(v.result ?? "", 40)}`, body: `${short(v.title, 90)} · ${tally}`, url: "#/bvotes/" + id, tag: "bvote-" + id };
      }
      audience = "users"; targets = voters.filter((x: string) => x !== me.id || type === "board_vote_result");
      if (!targets.length) return json({ sent: 0 });
    } else if (type === "dm_new") {
      // A board member's new message to one or more members (id = the send's batch id).
      if (!isBoard) return json({ error: "Not allowed" }, 403);
      const { data: ts } = await db.from("dm_threads").select("id, created_at").eq("batch_id", id).eq("sender_id", me.id);
      if (!ts?.length || !recent(ts[0].created_at)) return json({ error: "Not found" }, 404);
      const { data: mem } = await db.from("dm_members").select("thread_id, user_id").in("thread_id", ts.map((t: { id: string }) => t.id));
      audience = "people"; targets = [...new Set((mem ?? []).map((m: { user_id: string }) => m.user_id).filter((u: string) => u !== me.id))];
      // The message text stays off the lock screen.
      msg = { title: "✉️ New message from the board", body: "Open the app to read it.", url: ts.length === 1 ? "#/inbox/" + ts[0].id : "#/inbox", tag: "dm-" + id };
    } else if (type === "dm_reply") {
      const { data: m } = await db.from("dm_messages").select("thread_id, author_id, created_at").eq("id", id).single();
      if (!m || m.author_id !== me.id || !recent(m.created_at)) return json({ error: "Not allowed" }, 403);
      const { data: t } = await db.from("dm_threads").select("subject").eq("id", m.thread_id).single();
      const { data: mem } = await db.from("dm_members").select("user_id").eq("thread_id", m.thread_id);
      audience = "people"; targets = (mem ?? []).map((x: { user_id: string }) => x.user_id).filter((u: string) => u !== me.id);
      msg = { title: "✉️ New reply", body: short(t?.subject ?? ""), url: "#/inbox/" + m.thread_id, tag: "dm-" + m.thread_id };
    } else if (type === "board_reply") {
      if (!isBoard) return json({ error: "Not allowed" }, 403);
      const { data: t } = await db.from("threads").select("member_id, subject").eq("id", id).single();
      if (!t) return json({ error: "Not found" }, 404);
      audience = "user"; target = t.member_id;
      msg = { title: "The board replied to you", body: t.subject, url: "#/board/" + id, tag: "thread-" + id };
    } else if (type === "event") {
      if (!isBoard) return json({ error: "Not allowed" }, 403);
      const { data: e } = await db.from("events").select("title, starts_at, all_day, location, audience").eq("id", id).single();
      if (!e) return json({ error: "Not found" }, 404);
      const when = new Date(e.starts_at).toLocaleString("en-US", { timeZone: "America/Detroit", weekday: "short", month: "short", day: "numeric", ...(e.all_day ? {} : { hour: "numeric", minute: "2-digit" }) });
      if (e.audience === "board") audience = "board";
      msg = { title: (e.audience === "board" ? "📅 Board only: " : "📅 ") + e.title, body: when + (e.location ? " · " + e.location : ""), url: "#/events", tag: "event-" + id };
    } else if (type === "ia_request" || type === "ia_covered" || type === "ia_nobody" || type === "ia_member_request" || type === "ia_member_covered") {
      // IA rep coverage. The member's name is never put in a notification.
      if (!isBoard && type !== "ia_member_request") return json({ error: "Not allowed" }, 403);
      const { data: c } = await db.from("ia_cases").select("rep_id, rep_name, nature, interview_at, coverage_requested_by, coverage_requested_at, member_id, member_requested, created_at").eq("id", id).single();
      if (!c) return json({ error: "Not found" }, 404);
      const { data: reqs } = await db.from("ia_rep_requests").select("user_id, response, asked_at, responded_at").eq("case_id", id);
      const when = c.interview_at
        ? new Date(c.interview_at).toLocaleString("en-US", { timeZone: "America/Detroit", weekday: "short", month: "numeric", day: "numeric", hour: "numeric", minute: "2-digit" })
        : "Date not set";
      const what = when + (c.nature ? " – " + short(c.nature, 80) : "");
      const mine = (reqs ?? []).find((r) => r.user_id === me.id);
      audience = "users";
      if (type === "ia_member_request") {
        // A member asked for a Union Rep: tell the officers who were asked.
        if (!c.member_requested || c.member_id !== me.id || !recent(c.created_at)) return json({ error: "Not allowed" }, 403);
        targets = (reqs ?? []).filter((r) => r.response === "pending").map((r) => r.user_id);
        msg = { title: "🛡️ A member needs a Union Rep for an IA", body: what + ". Can you cover?", url: "#/discipline/" + id, tag: "ia-" + id };
      } else if (type === "ia_member_covered") {
        // Tell the member who is coming.
        if (!c.member_requested || !c.member_id || c.rep_id !== me.id || mine?.response !== "accepted" || !recent(mine.responded_at)) return json({ error: "Not allowed" }, 403);
        audience = "user"; target = c.member_id;
        msg = { title: "✅ Your Union Rep: " + (c.rep_name || me.full_name), body: "For your IA " + when + ". Open the app for their phone number.", url: "#/", tag: "ia-rep-" + id };
      } else if (type === "ia_request") {
        if (c.coverage_requested_by !== me.id || !c.coverage_requested_at || !recent(c.coverage_requested_at)) return json({ error: "Not allowed" }, 403);
        targets = (reqs ?? []).filter((r) => r.response === "pending" && recent(r.asked_at)).map((r) => r.user_id);
        msg = { title: "🛡️ IA needs a rep. Can you cover?", body: what, url: "#/discipline/" + id, tag: "ia-" + id };
      } else if (type === "ia_covered") {
        if (c.rep_id !== me.id || mine?.response !== "accepted" || !recent(mine.responded_at)) return json({ error: "Not allowed" }, 403);
        targets = [c.coverage_requested_by, ...(reqs ?? []).map((r) => r.user_id)].filter((u): u is string => !!u && u !== me.id);
        msg = { title: "✅ IA covered by " + (c.rep_name || me.full_name), body: what, url: "#/discipline/" + id, tag: "ia-" + id };
      } else {
        const pending = (reqs ?? []).some((r) => r.response === "pending");
        if (c.rep_id || pending || mine?.response !== "declined" || !recent(mine.responded_at) || (!c.coverage_requested_by && !c.member_requested)) return json({ error: "Not allowed" }, 403);
        if (c.coverage_requested_by) targets = [c.coverage_requested_by];
        else {  // a member's request that every officer declined: tell the officers and administrators
          const { data: admins } = await db.from("profiles").select("id").eq("role", "admin").eq("active", true);
          targets = [...(reqs ?? []).map((r) => r.user_id), ...(admins ?? []).map((a) => a.id)];
        }
        msg = { title: "⚠️ No one asked can cover this IA", body: what + ". Open it to ask the whole board.", url: "#/discipline/" + id, tag: "ia-" + id };
      }
      targets = [...new Set(targets)];
      if (!targets.length) return json({ sent: 0, removed: 0 });
    } else if (type === "moderation") {
      const { data: mine } = await db.from("posts").select("created_at").eq("author_id", me.id).eq("status", "pending").order("created_at", { ascending: false }).limit(1);
      if (!mine?.length || !recent(mine[0].created_at)) return json({ error: "Not allowed" }, 403);
      audience = "admins";
      msg = { title: "Post waiting for approval", body: "A member submitted a Message Board post for review.", url: "#/admin/moderation", tag: "moderation" };
    } else {
      return json({ error: "Unknown type" }, 400);
    }

    // Who receives it?
    let q = db.from("push_subscriptions").select("id, user_id, endpoint, p256dh, auth, profiles!inner(role, active)").eq("profiles.active", true);
    if (audience === "board") q = q.in("profiles.role", ["board", "admin"]);
    if (audience === "admins") q = q.eq("profiles.role", "admin");
    if (audience === "user") q = q.eq("user_id", target!);
    if (audience === "users") q = q.in("user_id", targets).in("profiles.role", ["board", "admin"]);
    // Specific people of any role (board-to-member messages).
    if (audience === "people") { if (!targets.length) return json({ sent: 0 }); q = q.in("user_id", targets); }
    const { data: subs, error } = await q;
    if (error) throw error;

    const payload = JSON.stringify(msg);
    let sent = 0, removed = 0;
    await Promise.allSettled((subs ?? []).filter((s) => s.user_id !== me.id || audience === "user").map(async (s) => {
      try {
        await webpush.sendNotification({ endpoint: s.endpoint, keys: { p256dh: s.p256dh, auth: s.auth } }, payload, { TTL: 60 * 60 * 24 });
        sent++;
      } catch (e) {
        const code = (e as { statusCode?: number }).statusCode;
        if (code === 404 || code === 410) { await db.from("push_subscriptions").delete().eq("id", s.id); removed++; }
      }
    }));
    let emailed = 0;
    if (mail && mailer && (await once(db, mail.key))) emailed = await sendMail(mail.to, mail.m);
    return json({ sent, removed, emailed });
  } catch (e) {
    console.error(e);
    return json({ error: String((e as Error).message ?? e) }, 500);
  }
});
