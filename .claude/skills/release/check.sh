#!/usr/bin/env bash
# Pre-release safety checks for the member hub.
# Usage: bash .claude/skills/release/check.sh <branch>
# Compares <branch> with origin/main. Prints what changed and exits non-zero on a blocker.
set -u
BR="${1:?usage: check.sh <branch>}"
BASE=${BASE:-origin/main}
fail=0
say() { printf '%s\n' "$*"; }

git merge-base --is-ancestor "$BASE" "$BR" && say "OK   fast-forward possible" \
  || { say "WARN $BR is behind main: it needs a rebase or merge before release"; fail=1; }

files=$(git diff --name-only "$BASE".."$BR")
[ -z "$files" ] && { say "STOP nothing to release: $BR matches main"; exit 1; }
say "---- changed files"; printf '%s\n' "$files"; say "----"

# Files that must never be in this public repo.
bad=$(printf '%s\n' "$files" | grep -iE 'security-update\.sql|(^|/)TODO\.md$|\.zip$|\.env|roster|discipline.*\.(csv|xlsx?|json|pdf)|member.*\.(csv|xlsx?)|\.(csv|xlsx?)$|credentials|secret' || true)
[ -n "$bad" ] && { say "STOP files that must not be published:"; printf '  %s\n' $bad; fail=1; } || say "OK   no forbidden files"

# Secrets in added lines.
added=$(git diff "$BASE".."$BR" | grep -E '^\+[^+]' || true)
sec=$(printf '%s\n' "$added" | grep -nE 'sbp_[A-Za-z0-9]{10,}|service_role"?\s*[:=]\s*"ey|eyJhbGciOi[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]{10,}|-----BEGIN [A-Z ]*PRIVATE KEY|VAPID_PRIVATE_KEY\s*=|CRON_SECRET\s*=\s*["'"'"'][^"'"'"']' || true)
[ -n "$sec" ] && { say "STOP possible secret in the changes:"; printf '%s\n' "$sec" | cut -c1-120; fail=1; } || say "OK   no secrets spotted"

# Destructive database statements added to schema.sql.
if printf '%s\n' "$files" | grep -qx supabase/schema.sql; then
  d=$(git diff "$BASE".."$BR" -- supabase/schema.sql | grep -iE '^\+.*\b(drop\s+table|drop\s+column|truncate|drop\s+schema|delete\s+from\s+public\.[a-z_]+\s*;)' || true)
  [ -n "$d" ] && { say "ASK  schema.sql removes data or tables. Explain to the user and get a yes:"; printf '%s\n' "$d"; } || say "OK   schema.sql only adds or rebuilds"
fi

# The app's version number must go up when the website changed.
if printf '%s\n' "$files" | grep -qvE '^(supabase/|\.claude/|\.github/|README|SETUP-GUIDE)'; then
  old=$(git show "$BASE":sw.js | grep -o 'union-app-v[0-9]*' | head -1)
  new=$(git show "$BR":sw.js | grep -o 'union-app-v[0-9]*' | head -1)
  if [ "${new#union-app-v}" -gt "${old#union-app-v}" ] 2>/dev/null; then say "OK   version $old -> $new"
  else say "STOP website changed but sw.js version not raised ($old -> $new)"; fail=1; fi
else say "OK   website unchanged (no version bump needed)"; fi

# Model IDs must not appear in repo files.
m=$(printf '%s\n' "$added" | grep -nE 'claude-(opus|sonnet|haiku|fable)-[0-9]' || true)
[ -n "$m" ] && { say "STOP model ID in repo files:"; printf '%s\n' "$m" | cut -c1-120; fail=1; } || say "OK   no model IDs"

exit $fail
