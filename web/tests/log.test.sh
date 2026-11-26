#!/bin/sh
# log.test.sh - the persistent log: one line per event, never a secret, rotates
# at 64 KB, rate-limits state churn, and can never change behavior.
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
  printf 'TestNet|PSK|SECRET_PSK_9\n' > "$R/tools/passwords"
  for c in wpa_supplicant brctl ifconfig udhcpd insmod iptables killall route sleep; do
    printf '#!/bin/sh\nexit 0\n' > "$R/bin/$c"
    chmod +x "$R/bin/$c"
  done
  printf '#!/bin/sh\n[ "$*" = "-i wl0.1 ssid" ] && echo "Current SSID: \\"Ext\\""\nexit 0\n' > "$R/bin/wl"
  chmod +x "$R/bin/wl"
  printf '#!/bin/sh\necho " 1234 udhcpd /tmp/udhcpd.conf"\n' > "$R/bin/ps"
  chmod +x "$R/bin/ps"
  cat > "$R/bin/ip" <<EOF
#!/bin/sh
case "\$1" in
  -4) [ -f "$R/uplink_addr" ] && printf '    inet %s brd 192.168.1.255 scope global wl0\n' "\$(cat "$R/uplink_addr")" ;;
  route) echo "default via 192.168.1.1 dev wl0" ;;
esac
exit 0
EOF
  chmod +x "$R/bin/ip"
  cat > "$R/bin/udhcpc" <<EOF
#!/bin/sh
echo "192.168.1.7/24" > "$R/uplink_addr"
exit 0
EOF
  chmod +x "$R/bin/udhcpc"
  printf '#!/bin/sh\nexit 0\n' > "$R/bin/ping"
  chmod +x "$R/bin/ping"
  cat > "$R/bin/wpa_cli" <<EOF
#!/bin/sh
[ "\$3" = status ] || exit 0
if [ -f "$R/seq" ]; then
  n=0; [ -f "$R/count" ] && n=\$(cat "$R/count"); n=\$((n + 1)); printf '%s' "\$n" > "$R/count"
  line=\$(sed -n "\${n}p" "$R/seq")
  echo "wpa_state=\${line:-COMPLETED}"
else
  echo "wpa_state=COMPLETED"
fi
EOF
  chmod +x "$R/bin/wpa_cli"
  printf '#!/bin/sh\necho "start.sh $*" >> "$R/calls.log"\n' > "$R/tools/web/start.sh"
  chmod +x "$R/tools/web/start.sh"
  printf '#!/bin/sh\necho "repair $*" >> "$R/repair.log"\n' > "$R/bin/repair"
  chmod +x "$R/bin/repair"
}

run_r() {
  R=$1
  EXT_NO_WATCH=1 EXT_TOOLS_DIR="$R/tools" EXT_STATE_DIR="$R/state" EXT_LOG="$R/ext.log" \
    PATH="$R/bin:$PATH" sh "$EXT" -r 1 > "$R/out" 2>&1
  printf '%s' "$?" > "$R/rc"
}

run_watch() {
  R=$1; N=$2
  EXT_WATCH_ITER="$N" EXT_WATCH_TICK=0 EXT_WATCH_INTERVAL=0 EXT_WATCH_MISSES=5 \
  EXT_WATCH_BEACON="${3:-1800}" EXT_WATCH_REPAIR="$R/bin/repair" \
  EXT_TOOLS_DIR="$R/tools" EXT_STATE_DIR="$R/state" EXT_LOG="$R/ext.log" \
    PATH="$R/bin:$PATH" sh "$EXT" -w TestNet > "$R/out" 2>&1
}

# 1. Every line is "<epoch> up=<secs> <event>" and a run leaves a trail.
R="$T/format"; sandbox "$R"; run_r "$R"
[ -s "$R/ext.log" ] && ok || no "format: no log written"
bad=$(grep -vc '^[0-9][0-9]* up=[0-9][0-9]* ' "$R/ext.log")
[ "$bad" -eq 0 ] && ok || no "format: $bad lines without the prefix"
grep -q ' run mode=num$' "$R/ext.log" && ok || no "format: no run event"
grep -q ' joined ssid=TestNet sec=PSK$' "$R/ext.log" && ok || no "format: no joined event"
grep -q ' lan=[0-9.]*\.0/24$' "$R/ext.log" && ok || no "format: no lan event"
grep -q ' ready ip=192.168.1.7 ' "$R/ext.log" && ok || no "format: no ready event"

# 2. The saved password must never reach the file.
[ -z "$(grep -F 'SECRET_PSK_9' "$R/ext.log")" ] && ok || no "secret: the password was logged"

# 3. Rotation at 64 KB keeps one generation.
R="$T/rotate"; sandbox "$R"
i=0
while [ "$i" -lt 1400 ]; do
  printf '0 up=0 filler event padding padding padding padding\n'
  i=$((i + 1))
done > "$R/ext.log"
run_r "$R"
[ -f "$R/ext.log.1" ] && ok || no "rotate: no .1 generation"
grep -q ' run mode=num$' "$R/ext.log" && ok || no "rotate: the new event was lost"
[ "$(wc -c < "$R/ext.log")" -lt 65536 ] && ok || no "rotate: the live file was not reset"

# 4. Rate limit: past 20 state lines in a minute, only up/down transitions.
R="$T/rate"; sandbox "$R"
i=0
while [ "$i" -lt 40 ]; do
  if [ $((i % 2)) -eq 0 ]; then echo COMPLETED; else echo DISCONNECTED; fi
  i=$((i + 1))
done > "$R/seq"
run_watch "$R" 40
[ "$(grep -c ' link state=' "$R/ext.log")" -eq 20 ] && ok || no "rate: state lines were not capped at 20"
grep -q ' link up$' "$R/ext.log" && ok || no "rate: no plain up transition after the cap"
grep -q ' link down state=' "$R/ext.log" && ok || no "rate: no plain down transition after the cap"

# 5. A steady state is written once, not once per sample.
R="$T/steady"; sandbox "$R"
printf 'COMPLETED\nCOMPLETED\nCOMPLETED\n' > "$R/seq"
run_watch "$R" 3
[ "$(grep -c ' link state=COMPLETED' "$R/ext.log")" -eq 1 ] && ok || no "steady: logged the same state more than once"

# 6. Heartbeat: with a short beacon, an alive line is written.
R="$T/beacon"; sandbox "$R"
printf 'COMPLETED\nCOMPLETED\nCOMPLETED\n' > "$R/seq"
run_watch "$R" 3 0
[ "$(grep -c ' alive state=COMPLETED' "$R/ext.log")" -eq 3 ] && ok || no "beacon: no heartbeat line"

# 7. A dead path logs the rebuild before it fires.
R="$T/rebuild"; sandbox "$R"
i=0
while [ "$i" -lt 6 ]; do echo COMPLETED; i=$((i + 1)); done > "$R/seq"
printf '#!/bin/sh\nexit 1\n' > "$R/bin/ping"
chmod +x "$R/bin/ping"
run_watch "$R" 6
sleep 0.2
grep -q ' watch rebuild ssid=TestNet$' "$R/ext.log" && ok || no "rebuild: no watch rebuild event"

# 8. A watcher stopped by -k leaves a reason.
R="$T/stoplog"; sandbox "$R"
sleep 20 & HOLDER=$!
printf '%s' "$HOLDER" > "$R/state/ext_watch.pid"
EXT_TOOLS_DIR="$R/tools" EXT_STATE_DIR="$R/state" EXT_LOG="$R/ext.log" PATH="$R/bin:$PATH" \
  sh "$EXT" -k >/dev/null 2>&1
kill "$HOLDER" 2>/dev/null
grep -q ' watch stop reason=kill$' "$R/ext.log" && ok || no "stop log: no watch stop reason"

# 9. An unwritable log must not change the run.
R="$T/unwritable"; sandbox "$R"
EXT_NO_WATCH=1 EXT_TOOLS_DIR="$R/tools" EXT_STATE_DIR="$R/state" \
  EXT_LOG="/nonexistent/dir/ext.log" PATH="$R/bin:$PATH" sh "$EXT" -r 1 > "$R/out" 2>&1
[ "$?" -eq 0 ] && ok || no "unwritable: the run failed because logging did"
grep -q 'READY' "$R/out" && ok || no "unwritable: no READY banner"

# 10. Tests never write into the repo.
[ ! -e "$D/ext.log" ] && ok || no "repo: a test wrote ext.log next to the tools"

echo "log: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
