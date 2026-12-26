# FOPLC Member Hub: notes for Claude

## Who you're working with
Chris is the KCSO FOPLC Vice President and a super admin. He isn't a coder, so use plain language and short steps. Before bigger work, ask him 3–4 clarifying questions with the question tool.

## The project
- A phone web app (PWA) for the union, live at https://kentcountylea.github.io/member-hub/ (GitHub Pages, built from `main`).
- The backend is Supabase project `dzhhcdspjefxkfnipgrl`.
  - The whole database lives in `supabase/schema.sql`. It's idempotent and applied whole through the Management API.
  - The edge functions are `notify` and `event-reminders`.
- The union Gmail, kcsofoplc@gmail.com, sends all the app's email.
- To release, use the `release` skill (`.claude/skills/release`). Bump `union-app-vNNN` in `sw.js` for every website change.

## Hard rules
- **The app is in demo/setup mode.** Never send emails or notifications to members. Test emails go to Chris only.
- **The repo is public.** Never commit:
  - member data (rosters, dues CSVs, contact lists, discipline data),
  - `security-update.sql`, `TODO.md` or zip files,
  - any secret.
  Keep member data in the session scratchpad only.
- Always ask Chris before changing the live database or the website. Change only what he asks for.
- A Supabase token is needed only for database or function changes.
  - Ask for it with `request_credential` (host `api.supabase.com`, Bearer). Never ask for it in chat.
  - Remind Chris to delete it at supabase.com/dashboard/account/tokens afterwards.
- **Testing:**
  - Test database changes inside a transaction that's rolled back: `begin; … raise exception 'TEST RESULT: …'`.
  - Test the website in the demo build. Blank the Supabase URL and key in a copy of `js/config.js`, then check it with Playwright.
- No pull requests. Push to `main` only after Chris approves a release.
- Never put model names in commits or files.

## Keeping chats small
Start a new chat for each separate project. At the end of a chat, offer Chris the `handoff` skill (`.claude/skills/handoff`): it writes the handoff note, starts the new chat with it and archives the old one. Don't keep long histories in this file: the current state lives in the code and git log.
