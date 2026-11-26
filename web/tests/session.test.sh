#!/bin/sh
# session.test.sh - a session lives 300s from login, not from the last request.
set -u
D="$(cd "$(dirname "$0")/../.." && pwd)"
CGI="$D/web/www/cgi-bin/setup.cgi"
T=$(mktemp -d); pass=0; fail=0
ok(){ pass=$((pass+1)); }
no(){ fail=$((fail+1)); echo "FAIL: $1"; }
printf 'admin:0d0433498f1f1f09ab21f8a4b6383b55\n' > "$T/passwd"

TOK=$(printf 'username=admin&password=extender' | EXT_STATE_DIR="$T" PASSWD_FILE="$T/passwd" sh "$D/web/www/cgi-bin/login.cgi" 2>/dev/null | sed -n 's/.*session=\([^; ]*\).*/\1/p' | head -n1)
SF="$T/ext_sess_$TOK"
[ -n "$TOK" ] && [ -f "$SF" ] && ok || no "login did not create a session file"

age() { printf '%s\n' "$(($(date +%s) - $1))" > "$SF"; }
call() { HTTP_COOKIE="session=$TOK" PASSWD_FILE="$T/passwd" EXT_STATE_DIR="$T" sh "$CGI" 2>/dev/null; }

# Inside the window: accepted, and the stamp is left alone (no sliding refresh).
age 200
BEFORE=$(cat "$SF")
OUT=$(call)
printf '%s' "$OUT" | grep -qi 'Status: 401' && no "200s old session was rejected" || ok
[ "$(cat "$SF")" = "$BEFORE" ] && ok || no "a request refreshed the login stamp (still sliding)"

# 299s: still alive. 301s: dead, and the file is cleaned up.
age 299
OUT=$(call)
printf '%s' "$OUT" | grep -qi 'Status: 401' && no "299s old session was rejected" || ok
age 301
OUT=$(call)
printf '%s' "$OUT" | grep -qi 'Status: 401' && ok || no "301s old session was accepted"
[ ! -e "$SF" ] && ok || no "expired session file was not removed"

rm -f "$SF"
echo "session: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
