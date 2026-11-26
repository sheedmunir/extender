#!/bin/sh
# setup_handoff.test.sh - connect.cgi hands setup mode to extender.sh --finish
set -u
D="$(cd "$(dirname "$0")/../.." && pwd)"
CGI="$D/web/www/cgi-bin/connect.cgi"
T=$(mktemp -d); pass=0; fail=0
ok(){ pass=$((pass+1)); }
no(){ fail=$((fail+1)); echo "FAIL: $1"; }
printf 'admin:0d0433498f1f1f09ab21f8a4b6383b55\n' > "$T/passwd"

printf 'ssid=TestNet&sec=PSK&pass=12345678\n' > "$T/post"
cat > "$T/stub.sh" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$T/stub.log"
EOF
chmod +x "$T/stub.sh"

TOK=$(printf 'username=admin&password=extender' | EXT_STATE_DIR="$T" PASSWD_FILE="$T/passwd" sh "$D/web/www/cgi-bin/login.cgi" 2>/dev/null | sed -n 's/.*session=\([^; ]*\).*/\1/p' | head -n1)

wait_stub() {
  i=0
  while [ "$i" -lt 50 ] && [ ! -s "$T/stub.log" ]; do sleep 0.1; i=$((i+1)); done
}

# setup mode: marker present -> --finish, never -r
printf '1' > "$T/ext_setup_mode"
: > "$T/stub.log"
EXT_STATE_DIR="$T" SAVED_FILE="$T/saved" RECONNECT_EXTENDER="$T/stub.sh" \
  HTTP_COOKIE="session=$TOK" sh "$CGI" < "$T/post" > "$T/out" 2>/dev/null
wait_stub
grep -q -e '--finish 1' "$T/stub.log" && ok || no "marker present: stub did not receive --finish 1"
grep -q 'Finishing setup' "$T/out" && ok || no "marker present: no 'Finishing setup' message"
grep -q -e '-r 1' "$T/stub.log" && no "marker present: stub received -r" || ok

# normal mode: no marker -> today's -r path, unchanged
rm -f "$T/ext_setup_mode"
: > "$T/stub.log"
EXT_STATE_DIR="$T" SAVED_FILE="$T/saved" RECONNECT_EXTENDER="$T/stub.sh" \
  HTTP_COOKIE="session=$TOK" sh "$CGI" < "$T/post" > "$T/out" 2>/dev/null
wait_stub
grep -q -x -e '-r 1' "$T/stub.log" && ok || no "no marker: stub did not receive -r 1"
grep -q 'Extending started' "$T/out" && ok || no "no marker: no 'Extending started' message"

echo "setup_handoff: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
