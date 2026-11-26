#!/bin/sh
set -u
D="$(cd "$(dirname "$0")/../.." && pwd)"
CGI="$D/web/www/cgi-bin/setup.cgi"
T=$(mktemp -d); pass=0; fail=0
ok(){ pass=$((pass+1)); }
no(){ fail=$((fail+1)); echo "FAIL: $1"; }
printf 'admin:0d0433498f1f1f09ab21f8a4b6383b55\n' > "$T/passwd"

OUT=$(HTTP_COOKIE='' PASSWD_FILE="$T/passwd" sh "$CGI" 2>/dev/null)
printf '%s' "$OUT" | grep -qi 'Status: 401' && ok || no "no 401 without cookie"

TOK=$(printf 'username=admin&password=extender' | EXT_STATE_DIR="$T" PASSWD_FILE="$T/passwd" sh "$D/web/www/cgi-bin/login.cgi" 2>/dev/null | sed -n 's/.*session=\([^; ]*\).*/\1/p' | head -n1)

# normal mode: no marker
OUT=$(HTTP_COOKIE="session=$TOK" PASSWD_FILE="$T/passwd" EXT_STATE_DIR="$T" sh "$CGI" 2>/dev/null)
printf '%s' "$OUT" | grep -q '^mode=normal$' && ok || no "no mode=normal without marker"
printf '%s' "$OUT" | grep -q '^result=' && ok || no "result key missing"

# setup mode
printf '1' > "$T/ext_setup_mode"
printf 'result=failed\nlan=192.168.77.1\nreason=wrong password\n' > "$T/ext_setup_state"
OUT=$(HTTP_COOKIE="session=$TOK" PASSWD_FILE="$T/passwd" EXT_STATE_DIR="$T" sh "$CGI" 2>/dev/null)
printf '%s' "$OUT" | grep -q '^mode=setup$' && ok || no "marker did not set mode=setup"
printf '%s' "$OUT" | grep -q '^result=failed$' && ok || no "result not passed through"
printf '%s' "$OUT" | grep -q '^lan=192.168.77.1$' && ok || no "lan not passed through"
printf '%s' "$OUT" | grep -q '^reason=wrong password$' && ok || no "reason not passed through"

# A leftover ok result must not fake setup mode: the marker alone decides.
rm -f "$T/ext_setup_mode"
printf 'result=ok\nlan=192.168.1.1\nreason=\n' > "$T/ext_setup_state"
OUT=$(HTTP_COOKIE="session=$TOK" PASSWD_FILE="$T/passwd" EXT_STATE_DIR="$T" sh "$CGI" 2>/dev/null)
printf '%s' "$OUT" | grep -q '^mode=normal$' && ok || no "ok without a marker is not normal mode"
printf '%s' "$OUT" | grep -q '^result=ok$' && ok || no "ok: result not passed through"
printf '%s' "$OUT" | grep -q '^lan=192.168.1.1$' && ok || no "ok: lan not passed through"
[ ! -e "$T/ext_setup_mode" ] && ok || no "ok without a marker invented one"

# setup.cgi only reports: it must not rewrite the state or consume the marker.
printf '1' > "$T/ext_setup_mode"
printf 'result=ok\nlan=192.168.1.1\nreason=\n' > "$T/ext_setup_state"
BEFORE=$(cat "$T/ext_setup_state")
HTTP_COOKIE="session=$TOK" PASSWD_FILE="$T/passwd" EXT_STATE_DIR="$T" sh "$CGI" >/dev/null 2>&1
[ "$BEFORE" = "$(cat "$T/ext_setup_state")" ] && ok || no "setup.cgi rewrote the state file"
[ -f "$T/ext_setup_mode" ] && ok || no "setup.cgi consumed the marker"
echo "setup.cgi: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
