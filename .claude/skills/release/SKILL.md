---
name: release
description: Release a finished member-hub feature to the live site. Use when Chris says "release", "ship", "publish", "go live", "push it live" or "deploy" for a member-hub branch. Covers the Supabase token, safety checks, applying schema.sql to the live database, deploying the notify and event-reminders edge functions, fast-forwarding main (GitHub Pages) and confirming the new version is live.
---

# Release a member-hub feature

Chris is not a coder. Talk to him in plain language: say what members and officers will see, not table or function names.

Live site: https://kentcountylea.github.io/member-hub/ (GitHub Pages builds from `main`).
Supabase project ref: `dzhhcdspjefxkfnipgrl`. Management API: `https://api.supabase.com/v1/projects/dzhhcdspjefxkfnipgrl`.

Input: the branch to release (default: the branch currently checked out; if that is `main`, ask which branch).

## Hard rules

- The repo is public. Never commit member data, rosters, discipline data, `security-update.sql`, `TODO.md`, zips or any secret.
- Never send emails or notifications to members. Never call the `notify` or `event-reminders` functions yourself.
- No pull request: `main` is pushed directly.
- Never ask for the token in chat. It goes only through the secure credential form.
- Change nothing beyond the release. Never deploy from or push a branch whose checks failed.
- Commit messages end with the session's attribution lines. No model IDs in repo files.

## 1. Token (only if `supabase/` changed)

First check what changed: `git fetch origin main <branch> && git diff --name-only origin/main..origin/<branch> -- supabase/`.
If that prints nothing, it is a website-only release: skip this step and steps 4 and 5, and do not mention a token or the reminder to delete it.

1. Tell Chris, in one short message: open supabase.com/dashboard/account/tokens, **Generate new token**, name it `Claude`, limit it to the member-hub project if offered, and set it to expire in 1 day. Then click Save in the form you are about to open.
2. Call `request_credential` with `host: api.supabase.com`, `prefix: Bearer`, `suggested_type: bearer`, `display_name: Supabase access token`.
3. Check: `curl -s -o /dev/null -w "%{http_code}" https://api.supabase.com/v1/projects/dzhhcdspjefxkfnipgrl` must be `200`.
   - On 401, wait a minute and try once more. If it is still 401, the saved value is not the new token. If the dashboard shows the token as "Never used", that confirms it. Open the form again once. If it fails again, stop and say so plainly.

## 2. Safety checks

```bash
git fetch origin main <branch>
git checkout -B <branch> origin/<branch>
bash .claude/skills/release/check.sh <branch>
```

- `STOP` lines: do not release. Explain the problem to Chris in plain words. Fix it on the branch only if it is mechanical and clearly what he wants, for example raising the version in `sw.js` by one. Otherwise ask him.
- `ASK` line (schema removes tables or data): explain what would be lost and get an explicit yes in step 3.
- Also read `git diff origin/main..<branch> -- supabase/` yourself. Look for anything that deletes data, widens who can read discipline or IA data, or sends notifications on its own.

## 3. One approval

Use AskUserQuestion once (skip it if Chris already said to publish this exact change in this conversation). It gives a plain-language summary of what goes live: what members see, what officers see, and whether the database, the notification service or the website changes. Use the options "Release it" / "Not yet". Nothing live changes before he says yes.

## 4. Database (only if `supabase/schema.sql` changed)

`schema.sql` is idempotent: apply the whole file.

```bash
S=<scratchpad>
python3 -I -c "import json,sys;print(json.dumps({'query':open(sys.argv[1]).read()}))" supabase/schema.sql > $S/q.json
curl -s -w "\nHTTP %{http_code}\n" -X POST https://api.supabase.com/v1/projects/dzhhcdspjefxkfnipgrl/database/query \
  -H "Content-Type: application/json" --data @$S/q.json
```

Expect HTTP 201. The body is usually `[]`, or the admin-invite-code row on a brand-new database. On an error, stop before step 5. The website still matches the old database, so nothing is broken. Report the error plainly.

Verify that each new function or table from the diff exists. For example:
`select proname from pg_proc where proname in ('fn_a','fn_b')`, sent the same way.

## 5. Edge functions (only those whose folder changed)

| Function | verify_jwt |
|---|---|
| `notify` | `true` |
| `event-reminders` | `false` (called by the scheduler with `x-cron-secret`) |

```bash
curl -s -w "\nHTTP %{http_code}\n" -X POST "https://api.supabase.com/v1/projects/dzhhcdspjefxkfnipgrl/functions/deploy?slug=<slug>" \
  -F 'metadata={"entrypoint_path":"index.ts","name":"<slug>","verify_jwt":<true|false>};type=application/json' \
  -F "file=@supabase/functions/<slug>/index.ts;filename=index.ts"
```

Expect HTTP 201 with `"status":"ACTIVE"` and a version one higher than before. If a function folder ever has more than one file, add another `-F "file=@...;filename=<name>"` for each file.

## 6. Website

```bash
git checkout main && git pull --ff-only origin main
git merge --ff-only <branch>
git push -u origin main     # retry up to 4 times with backoff on network errors
```

If the fast-forward fails, stop and ask. Do not create a merge commit without telling Chris.

## 7. Confirm live

Wait 45 seconds between checks, for up to about 5 minutes:
`curl -s "https://kentcountylea.github.io/member-hub/sw.js?x=$RANDOM" | grep -o 'union-app-v[0-9]*'` must show the new version.
If it is still old after 5 minutes, check `gh api repos/kentcountylea/member-hub/pages/builds/latest` and report.

## 8. Report to Chris

Plain language, short:
- What is now live and who sees what. Members get it the next time they open the app.
- What was updated: the database, the notification service and/or the website.
- That no messages were sent to anyone.
- If a token was used: **Reminder:** delete the `Claude` token at supabase.com/dashboard/account/tokens using the ⋮ button on its row.

If this session was created by another session, also send it a one-line result with `send_message` to `@parent`.
