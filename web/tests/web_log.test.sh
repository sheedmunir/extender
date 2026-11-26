#!/bin/sh
# web_log.test.sh - the page writes to the same log as the engine: logins,
# refusals, lockouts, logout, and config changes. Never a password or a token.
set -u
D="$(cd "$(dirname "$0")/../.." && pwd)"
EXT="$D/extender.sh"
CGI="$D/web/www/cgi-bin"
T=$(mktemp -d)
pass=0; fail=0
ok(){ pass=$((pass+1)); }
no(){ fail=$((fail+1)); echo "FAIL: $1"; }
FAIL_FILE=/tmp/ext_login_failures

sandbox() {
  R=$1
  mkdir -p "$R/bin" "$R/tools" "$R/state"
  # wl answers "Current SSID" for reads and succeeds for writes.
  cat > "$R/bin/wl" <<'EOF'
#!/bin/sh
case "$*" in
  *ssid*) echo 'Current SSID: "Old"' ;;
esac
exit 0
EOF
  chmod +x "$R/bin/wl"
  printf '%s|%s|%s\n' A PSK 1 > "$R/saved"
  printf '%s|%s|%s\n' B PSK 2 >> "$R/saved"
  HASH=$(printf '%s' "admin:Extender:testpass" | md5sum | awk '{print $1}')
  printf 'admin:%s\n' "$HASH" > "$R/passwd"
  rm -f "$FAIL_FILE"
}

# Run a CGI: $1 = script name, $2 = POST body, $3 = extra env ("k=v k=v").
run_cgi() {
  R=$1; NAME=$2; BODY=${3:-}; EXTRA=${4:-}
  printf '%s' "$BODY" | env $EXTRA \
    EXT_LOG="$R/ext.log" EXTENDER_SH="$EXT" EXT_STATE_DIR="$R/state" \
    EXT_TOOLS_DIR="$R/tools" PATH="$R/bin:$PATH" \
    sh "$CGI/$NAME" > "$R/out" 2>&1
  printf '%s' "$?" > "$R/rc"
}

# 1. A successful login is logged.
R="$T/ok"; sandbox "$R"
run_cgi "$R" login.cgi 'username=admin&password=testpass' "PASSWD_FILE=$R/passwd"
grep -q '^OK$' "$R/out" && ok || no "login ok: not accepted"
grep -q ' login ok$' "$R/ext.log" && ok || no "login ok: no log line"

# 2. A wrong login is logged, and the submitted password never is.
R="$T/wrong"; sandbox "$R"
run_cgi "$R" login.cgi 'username=admin&password=hunter2' "PASSWD_FILE=$R/passwd"
grep -q 'Wrong username or password' "$R/out" && ok || no "login wrong: not refused"
grep -q ' login wrong$' "$R/ext.log" && ok || no "login wrong: no log line"
[ -z "$(grep -F 'hunter2' "$R/ext.log")" ] && ok || no "login wrong: the password was logged"

# 3. A second device is refused and logged.
R="$T/busy"; sandbox "$R"
printf '%s\n' "$(date +%s)" > "$R/state/ext_sess_other"
run_cgi "$R" login.cgi 'username=admin&password=testpass' "PASSWD_FILE=$R/passwd"
grep -q '409 Conflict' "$R/out" && ok || no "refused: not a 409"
grep -q ' login refused$' "$R/ext.log" && ok || no "refused: no log line"

# 4. A lockout is logged.
R="$T/locked"; sandbox "$R"
printf '3|%s\n' "$(( $(date +%s) + 60 ))" > "$FAIL_FILE"
run_cgi "$R" login.cgi 'username=admin&password=testpass' "PASSWD_FILE=$R/passwd"
grep -q '429 Too Many Requests' "$R/out" && ok || no "lockout: not a 429"
grep -q ' login lockout$' "$R/ext.log" && ok || no "lockout: no log line"
rm -f "$FAIL_FILE"

# 5. Logout is logged, and the session token never reaches the file.
R="$T/logout"; sandbox "$R"
printf '%s\n' "$(date +%s)" > "$R/state/ext_sess_TOK9"
run_cgi "$R" logout.cgi '' 'HTTP_COOKIE=session=TOK9'
grep -q ' logout$' "$R/ext.log" && ok || no "logout: no log line"
[ -z "$(grep -F 'TOK9' "$R/ext.log")" ] && ok || no "logout: the session token was logged"

# 6. Deleting a saved network records what went.
R="$T/delete"; sandbox "$R"
printf '%s\n' "$(date +%s)" > "$R/state/ext_sess_TOK9"
run_cgi "$R" delete.cgi 'action=delete&n=1' "SAVED_FILE=$R/saved HTTP_COOKIE=session=TOK9"
grep -q 'Deleted A' "$R/out" && ok || no "delete: not applied"
grep -q ' change delete-saved ok ssid="A"$' "$R/ext.log" && ok || no "delete: no log line"

# 7. Renaming an AP records old and new.
R="$T/rename"; sandbox "$R"
run_cgi "$R" rename.cgi 'iface=wl0.1&ssid=NewName' 'TEST_FORCE_AUTH=1'
grep -q 'Renamed wl0.1' "$R/out" && ok || no "rename: not applied"
grep -q ' change ssid ok iface=wl0.1 old="Old" new="NewName"$' "$R/ext.log" && ok || no "rename: no log line"

# 8. A CGI that cannot find the engine still answers normally.
R="$T/noext"; sandbox "$R"
printf '%s\n' "$(date +%s)" > "$R/state/ext_sess_TOK9"
printf '%s' 'action=delete&n=1' | env EXTENDER_SH="$R/missing.sh" EXT_LOG="$R/ext.log" \
  EXT_STATE_DIR="$R/state" EXT_TOOLS_DIR="$R/tools" SAVED_FILE="$R/saved" \
  HTTP_COOKIE=session=TOK9 PATH="$R/bin:$PATH" sh "$CGI/delete.cgi" > "$R/out" 2>&1
grep -q 'Deleted A' "$R/out" && ok || no "no engine: the request broke"
[ ! -e "$R/ext.log" ] && ok || no "no engine: something logged anyway"

# 9. No line anywhere carries the admin password.
[ -z "$(grep -F 'testpass' "$T"/*/ext.log 2>/dev/null)" ] && ok || no "secret: the admin password was logged"

echo "web log: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
