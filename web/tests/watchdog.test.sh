#!/bin/sh
# watchdog.test.sh - -w repairs one thing only: the uplink stays COMPLETED but
# the default gateway does not answer. A link that leaves COMPLETED is left to
# wpa_supplicant; a live gateway means hands off.
set -u
D="$(cd "$(dirname "$0")/../.." && pwd)"
EXT="$D/extender.sh"
T=$(mktemp -d)
pass=0; fail=0
ok(){ pass=$((pass+1)); }
no(){ fail=$((fail+1)); echo "FAIL: $1"; }

sandbox() {
  R=$1
  mkdir -p "$R/bin" "$R/tools/web" "$R/state"
  printf 'TestNet|PSK|12345678\n' > "$R/tools/passwords"
  for c in killall ifconfig brctl route iptables insmod udhcpd wl wpa_supplicant; do
    printf '#!/bin/sh\nexit 0\n' > "$R/bin/$c"
    chmod +x "$R/bin/$c"
  done
  printf '#!/bin/sh\necho " 1234 udhcpd /tmp/udhcpd.conf"\n' > "$R/bin/ps"
  chmod +x "$R/bin/ps"
  printf '#!/bin/sh\necho "192.168.1.7/24" > "$WATCH_T/uplink_addr"\n' > "$R/bin/udhcpc"
  chmod +x "$R/bin/udhcpc"
  cat > "$R/bin/ip" <<'EOF'
#!/bin/sh
case "$1" in
  -4) [ -f "$WATCH_T/uplink_addr" ] && printf '    inet %s brd 192.168.1.255 scope global wl0\n' "$(cat "$WATCH_T/uplink_addr")" ;;
  route) [ -f "$WATCH_T/noroute" ] || echo "default via 192.168.1.1 dev wl0" ;;
esac
exit 0
EOF
  chmod +x "$R/bin/ip"
  # ping answers from $WATCH_T/pingseq, one OK/FAIL per call.
  cat > "$R/bin/ping" <<'EOF'
#!/bin/sh
n=0
[ -f "$WATCH_T/pcount" ] && n=$(cat "$WATCH_T/pcount")
n=$((n + 1))
printf '%s' "$n" > "$WATCH_T/pcount"
line=$(sed -n "${n}p" "$WATCH_T/pingseq" 2>/dev/null)
[ "$line" = OK ]
EOF
  chmod +x "$R/bin/ping"
  printf '#!/bin/sh\necho "start.sh $*" >> "$WATCH_T/calls.log"\n' > "$R/tools/web/start.sh"
  chmod +x "$R/tools/web/start.sh"
  # wpa_cli answers from $R/seq, one UP/DOWN per call.
  cat > "$R/bin/wpa_cli" <<'EOF'
#!/bin/sh
n=0
[ -f "$WATCH_T/count" ] && n=$(cat "$WATCH_T/count")
n=$((n + 1))
printf '%s' "$n" > "$WATCH_T/count"
line=$(sed -n "${n}p" "$WATCH_T/seq")
if [ "$line" = UP ]; then echo "wpa_state=COMPLETED"; else echo "wpa_state=DISCONNECTED"; fi
EOF
  chmod +x "$R/bin/wpa_cli"
  printf '#!/bin/sh\necho "repair $*" >> "$WATCH_T/repair.log"\n' > "$R/bin/repair"
  chmod +x "$R/bin/repair"
}

# Run N ticks without sleeping; the repair itself is stubbed.
run_watch() {
  R=$1
  EXT_NO_WATCH=1 EXT_WATCH_ITER="$2" EXT_WATCH_INTERVAL=0 EXT_WATCH_TICK=0 \
  EXT_WATCH_REPAIR="$R/bin/repair" \
  WATCH_T="$R" EXT_TOOLS_DIR="$R/tools" EXT_STATE_DIR="$R/state" PATH="$R/bin:$PATH" \
    sh "$EXT" -w TestNet > "$R/out" 2>&1
  printf '%s' "$?" > "$R/rc"
}

wait_repair() {
  i=0
  while [ "$i" -lt 20 ] && [ ! -f "$1/repair.log" ]; do
    sleep 0.1
    i=$((i + 1))
  done
}

# 1. Joined and the gateway answers: nothing to do.
R="$T/steady"; sandbox "$R"; printf 'UP\nUP\nUP\nUP\nUP\n' > "$R/seq"
printf 'OK\nOK\nOK\nOK\nOK\n' > "$R/pingseq"
run_watch "$R" 5
[ "$(cat "$R/rc")" -eq 0 ] && ok || no "steady: exit was not 0"
[ ! -e "$R/repair.log" ] && ok || no "steady: rebuilt a healthy uplink"
[ -s "$R/state/ext_watch.pid" ] && ok || no "steady: no pid file"

# 2. COMPLETED but the gateway never answers: five misses, one rebuild.
R="$T/dead"; sandbox "$R"; printf 'UP\nUP\nUP\nUP\nUP\nUP\n' > "$R/seq"
printf 'FAIL\nFAIL\nFAIL\nFAIL\nFAIL\n' > "$R/pingseq"
run_watch "$R" 6
wait_repair "$R"
[ "$(grep -c '^repair' "$R/repair.log" 2>/dev/null || echo 0)" -eq 1 ] && ok || no "dead path: expected exactly one rebuild"
grep -q 'repair -r 1' "$R/repair.log" && ok || no "dead path: rebuilt the wrong network"

# 3. Four misses is not enough.
R="$T/four"; sandbox "$R"; printf 'UP\nUP\nUP\nUP\n' > "$R/seq"
printf 'FAIL\nFAIL\nFAIL\nFAIL\n' > "$R/pingseq"
run_watch "$R" 4
wait_repair "$R"
[ ! -e "$R/repair.log" ] && ok || no "four misses: rebuilt too early"

# 4. An answer resets the count: no rebuild.
R="$T/reset"; sandbox "$R"; printf 'UP\nUP\nUP\nUP\nUP\nUP\n' > "$R/seq"
printf 'FAIL\nFAIL\nFAIL\nOK\nFAIL\nFAIL\n' > "$R/pingseq"
run_watch "$R" 6
wait_repair "$R"
[ ! -e "$R/repair.log" ] && ok || no "reset: rebuilt after the gateway answered"

# 5. The uplink left COMPLETED: wpa_supplicant's job, and no ping is wasted.
R="$T/down"; sandbox "$R"; printf 'DOWN\nDOWN\nDOWN\n' > "$R/seq"
printf 'FAIL\nFAIL\nFAIL\n' > "$R/pingseq"
run_watch "$R" 3
wait_repair "$R"
[ ! -e "$R/repair.log" ] && ok || no "down: rebuilt a link the radio is already retrying"
[ ! -e "$R/pcount" ] && ok || no "down: pinged while the radio had no link"

# 6. Joined with no default route: the lease is gone, rebuild at once.
R="$T/noroute"; sandbox "$R"; printf 'UP\nUP\n' > "$R/seq"
printf 'OK\nOK\n' > "$R/pingseq"
: > "$R/noroute"
run_watch "$R" 2
wait_repair "$R"
[ "$(grep -c '^repair' "$R/repair.log" 2>/dev/null || echo 0)" -eq 1 ] && ok || no "no route: did not rebuild a link with no gateway"

# 7. Bad argument: refused, and no pid file is left behind.
R="$T/bad"; sandbox "$R"
EXT_TOOLS_DIR="$R/tools" EXT_STATE_DIR="$R/state" PATH="$R/bin:$PATH" sh "$EXT" -w "" > "$R/out" 2>&1
[ "$?" -ne 0 ] && ok || no "bad arg: exit was zero"
[ ! -e "$R/state/ext_watch.pid" ] && ok || no "bad arg: left a pid file"

# 8. -k takes the watcher down with everything else.
R="$T/kill"; sandbox "$R"; printf 'shell 1234\n' > "$R/ps_dummy"
sleep 30 & HOLDER=$!
printf '%s' "$HOLDER" > "$R/state/ext_watch.pid"
EXT_TOOLS_DIR="$R/tools" EXT_STATE_DIR="$R/state" PATH="$R/bin:$PATH" sh "$EXT" -k >/dev/null 2>&1
kill -0 "$HOLDER" 2>/dev/null && no "-k left the watcher alive" || ok
kill "$HOLDER" 2>/dev/null
[ ! -e "$R/state/ext_watch.pid" ] && ok || no "-k left the pid file"

# 9. A successful run starts the watcher, and it holds the pid file.
R="$T/autostart"; sandbox "$R"; printf 'UP\nUP\nUP\n' > "$R/seq"
printf 'OK\nOK\nOK\nOK\n' > "$R/pingseq"
EXT_WATCH_ITER=60 EXT_WATCH_INTERVAL=0 EXT_WATCH_TICK=0 EXT_WATCH_REPAIR="$R/bin/repair" \
WATCH_T="$R" EXT_TOOLS_DIR="$R/tools" EXT_STATE_DIR="$R/state" PATH="$R/bin:$PATH" \
  sh "$EXT" -r 1 > "$R/out" 2>&1
i=0
while [ "$i" -lt 20 ] && [ ! -s "$R/state/ext_watch.pid" ]; do sleep 0.1; i=$((i + 1)); done
WP=$(cat "$R/state/ext_watch.pid" 2>/dev/null)
case "$WP" in
  ''|*[!0-9]*) no "autostart: no watcher pid after a successful run" ;;
  *) kill -0 "$WP" 2>/dev/null && ok || no "autostart: watcher is not running"
     kill "$WP" 2>/dev/null ;;
esac

# 10. The watcher holds the SSID: a decoy entry shifting the line number must not
# send the rebuild to the wrong network.
R="$T/decoy"; sandbox "$R"; printf 'Other|PSK|12345678\nTestNet|PSK|12345678\n' > "$R/tools/passwords"
printf 'UP\nUP\nUP\nUP\nUP\nUP\n' > "$R/seq"
printf 'FAIL\nFAIL\nFAIL\nFAIL\nFAIL\n' > "$R/pingseq"
run_watch "$R" 6
wait_repair "$R"
grep -q 'repair -r 2' "$R/repair.log" && ok || no "decoy: rebuilt by line number instead of SSID"

# 11. The uplink vanished from the saved list: no rebuild, no wrong network.
R="$T/gone"; sandbox "$R"; printf 'Other|PSK|12345678\n' > "$R/tools/passwords"
printf 'UP\nUP\nUP\nUP\nUP\nUP\n' > "$R/seq"
printf 'FAIL\nFAIL\nFAIL\nFAIL\nFAIL\n' > "$R/pingseq"
run_watch "$R" 6
wait_repair "$R"
[ ! -e "$R/repair.log" ] && ok || no "gone: rebuilt a network that is no longer saved"

echo "watchdog: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
