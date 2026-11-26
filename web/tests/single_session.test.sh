#!/bin/sh
# single_session.test.sh - one live session at a time; a second device is refused
# until the first logs out or its 300s cap expires.
set -u
D="$(cd "$(dirname "$0")/../.." && pwd)"
LOGIN="$D/web/www/cgi-bin/login.cgi"
LOGOUT="$D/web/www/cgi-bin/logout.cgi"
T=$(mktemp -d); pass=0; fail=0
ok(){ pass=$((pass+1)); }
no(){ fail=$((fail+1)); echo "FAIL: $1"; }
printf 'admin:0d0433498f1f1f09ab21f8a4b6383b55\n' > "$T/passwd"
mkdir -p "$T/sess"

login() { printf 'username=admin&password=extender' | EXT_STATE_DIR="$T/sess" PASSWD_FILE="$T/passwd" sh "$LOGIN" 2>/dev/null; }
sessions() { n=$(ls "$T/sess/ext_sess_"* 2>/dev/null | wc -l); printf '%s' "${n:-0}"; }

# 1. First device: allowed, one session file.
OUT=$(login)
printf '%s' "$OUT" | grep -q '^OK$' && ok || no "first login was refused"
[ "$(sessions)" -eq 1 ] && ok || no "first login did not create exactly one session"
TOK=$(printf '%s' "$OUT" | sed -n 's/.*session=\([^; ]*\).*/\1/p' | head -n1)

# 2. Second device: refused while the first is live, no extra file.
OUT=$(login)
printf '%s' "$OUT" | grep -qi 'Status: 409' && ok || no "second login was not refused"
printf '%s' "$OUT" | grep -q 'Another device is signed in.' && ok || no "second login gave the wrong message"
[ "$(sessions)" -eq 1 ] && ok || no "refused login still created a session file"

# 3. Logout frees the slot for the next device.
HTTP_COOKIE="session=$TOK" EXT_STATE_DIR="$T/sess" sh "$LOGOUT" >/dev/null 2>&1
[ "$(sessions)" -eq 0 ] && ok || no "logout did not remove the session"
OUT=$(login)
printf '%s' "$OUT" | grep -q '^OK$' && ok || no "login after logout was refused"

# 4. An expired session does not block a new device.
rm -f "$T/sess/ext_sess_"*
printf '%s\n' "$(($(date +%s) - 301))" > "$T/sess/ext_sess_stale"
OUT=$(login)
printf '%s' "$OUT" | grep -q '^OK$' && ok || no "expired session blocked a new login"
[ ! -e "$T/sess/ext_sess_stale" ] && ok || no "expired session file was not cleaned up"

# 5. A wrong password is still 401, not 409, even while a session is live.
OUT=$(printf 'username=admin&password=nope' | EXT_STATE_DIR="$T/sess" PASSWD_FILE="$T/passwd" sh "$LOGIN" 2>/dev/null)
printf '%s' "$OUT" | grep -qi 'Status: 401' && ok || no "wrong password was not 401"

rm -rf "$T"
echo "single session: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
