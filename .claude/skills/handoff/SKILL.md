---
name: handoff
description: End this member-hub chat and carry on in a new one. Writes a handoff note, starts a new chat with the note already in it, then archives the old chat. Use when Chris says "hand off", "handoff", "wrap up", "start a new chat", "new chat", "end this chat" or "archive this chat", and offer it when a project is finished.
---

# Hand off to a new chat

Chris asking for this is his go-ahead for all of it: the note, the new chat and archiving this one. If you are the one suggesting it, ask once first. Do the steps in order. Archiving is always last, because it ends this chat.

## 1. Make sure nothing is lost

The files in this chat's machine disappear once it is archived.

- `git status -sb` and `git branch -vv`: commit finished or half-finished work to its own branch (never `main`) and push it with `git push -u origin <branch>`. Follow the hard rules in `CLAUDE.md`: no member data, secrets or zips.
- If work is still running, or a release is half done, stop. Tell Chris what it is and ask whether to finish it first.
- If Chris still needs a file that can't go in the repo (it has member data), send it to him with `SendUserFile` before going on.
- `list_triggers`: if a scheduled task reports to this chat, tell Chris and ask what to do with it.

## 2. Write the note

Take the facts from the code and git log, not from memory: `git fetch origin main`, `git log --oneline -10 origin/main`, the version in `sw.js`, and the unreleased branches.

Plain text, under about 600 words:

```
Chris asked for a new chat that picks up from the last one (<date>). This is the handoff note. Check the code and git log if a detail matters.

FIRST: read CLAUDE.md. Then tell Chris in a few plain sentences that you're caught up, list the open items briefly, and ask what he'd like to do. Don't build, change or release anything until he answers.

WHERE THINGS STAND
- Live version, main's commit, demo mode on or off.
WHAT THIS CHAT DID
- What went live. What was decided, and why if it isn't obvious.
OPEN ITEMS
- Unreleased branches: name, commit, what it does, what is left, what it waits for.
- Things only Chris can do. Questions he hasn't answered. Ideas he hasn't approved, marked as not approved.
PRACTICAL NOTES
- Whether a Supabase token may still be active, and that Chris should delete it.
- Anything that would trip up the next chat.
```

Keep earlier open items that are still open. Leave out member names and data, phone numbers, discipline details, passwords and tokens. Say "ask Chris" instead.

## 3. Start the new chat

1. `get_session` with no arguments. Note this chat's session ID and the repository it uses.
2. `create_session` with:
   - `prompt`: the note
   - `title`: `Member Hub: <next topic, or the date>`
   - `source_url`: the repository URL from step 1, so the new chat has the code
   - leave out the model, environment and permission mode, so they carry over
3. `get_session` with the new session's ID. If it wasn't created or it failed, do not archive this chat. Give Chris the note in the chat so he can paste it himself, and say what went wrong.

Chats started from chats can only go so many levels deep (`lineage` in `get_session` shows `depth` and `limit`). At the limit, give Chris the note to paste into a chat he starts himself; that resets the count.

## 4. Say goodbye, then archive

1. Tell Chris in two or three sentences: the new chat's name and link (`https://claude.ai/code/<new session ID>`), that it already has the note, and that this chat is being archived. He can still read it under archived chats.
2. `archive_session` with this chat's own session ID. Make this the very last call.

If archiving is refused, tell Chris the new chat is ready and that he can archive this one from its menu.
