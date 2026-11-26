#!/bin/sh
# finish.test.sh - --finish joins with 2 attempts, rolls back and records the result
set -u
D="$(cd "$(dirname "$0")/../.." && pwd)"
EXT="$D/extender.sh"
T=$(mktemp -d)
pass=0; fail=0
ok(){ pass=$((pass+1)); }
no(){ fail=$((fail+1)); echo "FAIL: $1"; }

# One sandbox per scenario: saved network 1, setup marker present, stubbed radios.
sandbox() {
  R=$1
  mkdir -p "$R/bin" "$R/tools/web" "$R/state"
  printf 'TestNet|PSK|12345678\n' > "$R/tools/passwords"
  printf '1' > "$R/state/ext_setup_mode"
  for c in wpa_supplicant brctl ifconfig udhcpd insmod iptables killall ping route; do
    printf '#!/bin/sh\necho "$0 $*" >> "'"$R"'/calls.log"\nexit 0\n' > "$R/bin/$c"
    chmod +x "$R/bin/$c"
  done
  cat > "$R/bin/wl" <<EOF
#!/bin/sh
echo "\$0 \$*" >> "$R/calls.log"
case "\$*" in "-i wl0.1 ssid") echo 'Current SSID: "Ext"' ;; "-i wl0.1 status") echo 'SSID: "Ext"' ;; esac
exit 0
EOF
  chmod +x "$R/bin/wl"
  printf '#!/bin/sh\nexit 0\n' > "$R/bin/sleep"
  chmod +x "$R/bin/sleep"
  printf '#!/bin/sh\necho " 1234 udhcpd /tmp/udhcpd.conf"\n' > "$R/bin/ps"
  chmod +x "$R/bin/ps"
  printf '#!/bin/sh\necho "start.sh $*" >> "'"$R"'/calls.log"\n' > "$R/tools/web/start.sh"
  chmod +x "$R/tools/web/start.sh"
  cat > "$R/bin/ip" <<EOF
#!/bin/sh
echo "ip \$*" >> "$R/calls.log"
case "\$1" in
  -4) [ -f "$R/uplink_addr" ] && printf '    inet %s brd 192.168.1.255 scope global wl0\n' "\$(cat "$R/uplink_addr")" ;;
  route) echo "default via 192.168.1.1 dev wl0" ;;
esac
exit 0
EOF
  chmod +x "$R/bin/ip"
}

# wrong: ASSOCIATED then DISCONNECTED (twice => rc 2, wrong password).
# ok: COMPLETED on the first status call.
wpa_status() {
  R=$1; KIND=$2
  cat > "$R/bin/wpa_cli" <<EOF
#!/bin/sh
echo "wpa_cli \$*" >> "$R/calls.log"
[ "\$3" = status ] || exit 0
n=0
[ -f "$R/status_count" ] && n=\$(cat "$R/status_count")
n=\$((n + 1))
printf '%s' "\$n" > "$R/status_count"
case "$KIND" in
  wrong)
    if [ "\$n" -eq 1 ] || [ "\$n" -eq 3 ]; then
      echo "wpa_state=ASSOCIATED"
    else
      echo "wpa_state=DISCONNECTED"
    fi ;;
  *) echo "wpa_state=COMPLETED" ;;
esac
EOF
  chmod +x "$R/bin/wpa_cli"
}

# yes: hand the uplink an address; no: leave the uplink addressless.
udhcp_stub() {
  R=$1; WITH_ADDR=$2; ADDR=${3:-192.168.1.7/24}
  cat > "$R/bin/udhcpc" <<EOF
#!/bin/sh
echo "udhcpc \$*" >> "$R/calls.log"
if [ "$WITH_ADDR" = yes ]; then
  printf '%s\n' "$ADDR" > "$R/uplink_addr"
fi
exit 0
EOF
  chmod +x "$R/bin/udhcpc"
}

# The first udhcpd start must not show up in ps; the rollback's start does.
ps_first_fail() {
  R=$1
  cat > "$R/bin/udhcpd" <<EOF
#!/bin/sh
echo "udhcpd \$*" >> "$R/calls.log"
n=0
[ -f "$R/udhcpd_starts" ] && n=\$(cat "$R/udhcpd_starts")
n=\$((n + 1))
printf '%s' "\$n" > "$R/udhcpd_starts"
exit 0
EOF
  chmod +x "$R/bin/udhcpd"
  cat > "$R/bin/ps" <<EOF
#!/bin/sh
n=0
[ -f "$R/udhcpd_starts" ] && n=\$(cat "$R/udhcpd_starts")
[ "\$n" -eq 1 ] && exit 0
echo " 1234 udhcpd /tmp/udhcpd.conf"
EOF
  chmod +x "$R/bin/ps"
}

# Step 1's firewall probe fails; the rest of iptables still works.
iptables_fail_probe() {
  R=$1
  cat > "$R/bin/iptables" <<EOF
#!/bin/sh
echo "iptables \$*" >> "$R/calls.log"
if [ "\$1" = -t ] && [ "\$2" = nat ] && [ "\$3" = -L ]; then exit 1; fi
exit 0
EOF
  chmod +x "$R/bin/iptables"
}

run_finish() {
  R=$1; N=$2
  EXT_NO_WATCH=1 EXT_TOOLS_DIR="$R/tools" EXT_STATE_DIR="$R/state" PATH="$R/bin:$PATH" \
    sh "$EXT" --finish "$N" > "$R/out" 2>&1
  printf '%s' "$?" > "$R/rc"
}

count() { n=$(grep -c "$1" "$2" 2>/dev/null); printf '%s' "${n:-0}"; }

# 1. Wrong password: exactly 2 attempts, failure reason recorded, marker rebuilt.
R="$T/wrong"; sandbox "$R"; wpa_status "$R" wrong; udhcp_stub "$R" no
run_finish "$R" 1
[ "$(cat "$R/rc")" -eq 1 ] && ok || no "wrong password: exit was not 1"
grep -q '^result=failed$' "$R/state/ext_setup_state" && ok || no "wrong password: result not failed"
grep -q '^reason=wrong password$' "$R/state/ext_setup_state" && ok || no "wrong password: reason not 'wrong password'"
[ -f "$R/state/ext_setup_mode" ] && ok || no "wrong password: marker gone"
[ "$(count 'Connecting to' "$R/out")" -eq 2 ] && ok || no "wrong password: not exactly 2 attempts"
[ "$(count 'wpa_cli -i wl0 status' "$R/calls.log")" -le 4 ] && ok || no "wrong password: more than 2 status calls per attempt"

# 2. Success: result ok, marker removed, LAN recorded, normal flow completes.
R="$T/success"; sandbox "$R"; wpa_status "$R" ok; udhcp_stub "$R" yes
run_finish "$R" 1
[ "$(cat "$R/rc")" -eq 0 ] && ok || no "success: exit was not 0"
grep -q '^result=ok$' "$R/state/ext_setup_state" && ok || no "success: result not ok"
[ ! -e "$R/state/ext_setup_mode" ] && ok || no "success: marker still present"
[ -n "$(sed -n 's/^lan=//p' "$R/state/ext_setup_state")" ] && ok || no "success: empty lan"
grep -q 'READY' "$R/out" && ok || no "success: no READY banner"
[ "$(count 'Connecting to' "$R/out")" -eq 1 ] && ok || no "success: more than one attempt"

# 3. DHCP failure: join worked but no address => rollback with a DHCP reason.
R="$T/dhcp"; sandbox "$R"; wpa_status "$R" ok; udhcp_stub "$R" no
run_finish "$R" 1
[ "$(cat "$R/rc")" -eq 1 ] && ok || no "dhcp: exit was not 1"
grep -q '^result=failed$' "$R/state/ext_setup_state" && ok || no "dhcp: result not failed"
grep -q '^reason=no dhcp address$' "$R/state/ext_setup_state" && ok || no "dhcp: reason not 'no dhcp address'"
[ -f "$R/state/ext_setup_mode" ] && ok || no "dhcp: marker gone"

# 4. Bad N: no join at all, failure reason recorded, wpa_cli never called.
R="$T/bad"; sandbox "$R"; wpa_status "$R" ok; udhcp_stub "$R" yes
run_finish "$R" 9
[ "$(cat "$R/rc")" -eq 1 ] && ok || no "bad N: exit was not 1"
grep -q '^result=failed$' "$R/state/ext_setup_state" && ok || no "bad N: result not failed"
grep -q '^reason=no saved network 9$' "$R/state/ext_setup_state" && ok || no "bad N: reason not 'no saved network 9'"
[ "$(count 'wpa_cli' "$R/calls.log")" -eq 0 ] && ok || no "bad N: wpa_cli was called"

# 5. -r retries the join three times before giving up (--finish gets two).
R="$T/one_attempt"; sandbox "$R"; wpa_status "$R" wrong; udhcp_stub "$R" no
EXT_NO_WATCH=1 EXT_TOOLS_DIR="$R/tools" EXT_STATE_DIR="$R/state" PATH="$R/bin:$PATH" \
  sh "$EXT" -r 1 > "$R/out" 2>&1
printf '%s' "$?" > "$R/rc"
[ "$(cat "$R/rc")" -ne 0 ] && ok || no "-r: exit was not non-zero"
[ "$(count 'Connecting to' "$R/out")" -eq 3 ] && ok || no "-r: expected 3 join attempts"

# 6. No free subnet: rollback rebuilds setup mode with a failed result.
R="$T/subnet"; sandbox "$R"; wpa_status "$R" ok; udhcp_stub "$R" yes 192.168.1.7/0
run_finish "$R" 1
[ "$(cat "$R/rc")" -ne 0 ] && ok || no "subnet: exit was not non-zero"
grep -q '^result=failed$' "$R/state/ext_setup_state" && ok || no "subnet: result not failed"
[ -n "$(sed -n 's/^reason=//p' "$R/state/ext_setup_state")" ] && ok || no "subnet: empty reason"
[ -f "$R/state/ext_setup_mode" ] && ok || no "subnet: marker gone"
grep -q 'Setup mode: join' "$R/out" && ok || no "subnet: setup mode not restored"
grep -q 'ERROR: could not find a free subnet for the extender.' "$R/out" && ok || no "subnet: message changed"

# 7. udhcpd did not start: same rollback, message unchanged.
R="$T/udhcpd"; sandbox "$R"; wpa_status "$R" ok; udhcp_stub "$R" yes; ps_first_fail "$R"
run_finish "$R" 1
[ "$(cat "$R/rc")" -ne 0 ] && ok || no "udhcpd: exit was not non-zero"
grep -q '^result=failed$' "$R/state/ext_setup_state" && ok || no "udhcpd: result not failed"
[ -n "$(sed -n 's/^reason=//p' "$R/state/ext_setup_state")" ] && ok || no "udhcpd: empty reason"
[ -f "$R/state/ext_setup_mode" ] && ok || no "udhcpd: marker gone"
grep -q 'Setup mode: join' "$R/out" && ok || no "udhcpd: setup mode not restored"
grep -q 'ERROR: the address server (udhcpd) did not start. Devices cannot join.' "$R/out" && ok || no "udhcpd: message changed"

# 8. Firewall probe fails before the join: rollback with a failed result.
R="$T/firewall"; sandbox "$R"; wpa_status "$R" ok; udhcp_stub "$R" yes; iptables_fail_probe "$R"
run_finish "$R" 1
[ "$(cat "$R/rc")" -ne 0 ] && ok || no "firewall: exit was not non-zero"
grep -q '^result=failed$' "$R/state/ext_setup_state" && ok || no "firewall: result not failed"
[ -n "$(sed -n 's/^reason=//p' "$R/state/ext_setup_state")" ] && ok || no "firewall: empty reason"
[ -f "$R/state/ext_setup_mode" ] && ok || no "firewall: marker gone"
grep -q 'Setup mode: join' "$R/out" && ok || no "firewall: setup mode not restored"

# 9. LAN move: an uplink on 192.168.50.x forces br0 onto 192.168.1, so the
# page must be rebound before the result claims success.
R="$T/lanmove"; sandbox "$R"; wpa_status "$R" ok; udhcp_stub "$R" yes 192.168.50.7/24
run_finish "$R" 1
[ "$(cat "$R/rc")" -eq 0 ] && ok || no "lan move: exit was not 0"
grep -q 'start.sh' "$R/calls.log" && ok || no "lan move: start.sh not called"
grep -q '^result=ok$' "$R/state/ext_setup_state" && ok || no "lan move: result not ok"
grep -q '^lan=192.168.1.1$' "$R/state/ext_setup_state" && ok || no "lan move: lan is not 192.168.1.1"

# 10. A failed brctl addbr in step 5 must roll back, not print READY.
R="$T/brfail"; sandbox "$R"; wpa_status "$R" ok; udhcp_stub "$R" yes
cat > "$R/bin/brctl" <<EOF
#!/bin/sh
echo "brctl \$*" >> "$R/calls.log"
[ "\$1" = addbr ] || exit 0
n=0
[ -f "$R/addbr_count" ] && n=\$(cat "$R/addbr_count")
n=\$((n+1))
printf '%s' "\$n" > "$R/addbr_count"
[ "\$n" -eq 1 ] && exit 1
exit 0
EOF
chmod +x "$R/bin/brctl"
run_finish "$R" 1
[ "$(cat "$R/rc")" -ne 0 ] && ok || no "brfail: exit was not non-zero"
grep -q '^result=failed$' "$R/state/ext_setup_state" && ok || no "brfail: result not failed"
grep -q '^reason=brctl addbr br0$' "$R/state/ext_setup_state" && ok || no "brfail: reason not the bridge failure"
[ -f "$R/state/ext_setup_mode" ] && ok || no "brfail: marker gone"
! grep -q 'READY' "$R/out" && ok || no "brfail: READY printed after a bridge failure"

# 11. A finish run takes the lock before step 1 and replaces a live holder.
R="$T/lock"; sandbox "$R"; wpa_status "$R" ok; udhcp_stub "$R" yes
sleep 30 & HOLDER=$!
printf '%s' "$HOLDER" > "$R/state/ext_setup.lock"
run_finish "$R" 1
kill -0 "$HOLDER" 2>/dev/null && no "finish: live lock holder was not killed" || ok
kill "$HOLDER" 2>/dev/null
LOCKPID=$(cat "$R/state/ext_setup.lock")
case "$LOCKPID" in
  ''|*[!0-9]*) no "finish: lock does not hold a numeric pid" ;;
  *) [ "$LOCKPID" != "$HOLDER" ] && ok || no "finish: lock still holds the old pid" ;;
esac

# 12. lock_acquire must never kill its own process on a finish rollback.
L="$T/lockself"; mkdir -p "$L/tools" "$L/state"
printf '%s' "$$" > "$L/state/ext_setup.lock"
set -- ''
EXT_TOOLS_DIR="$L/tools" EXT_STATE_DIR="$L/state" EXT_FUNCS_ONLY=1 . "$EXT"
lock_acquire
[ "$(cat "$L/state/ext_setup.lock")" = "$$" ] && ok || no "lock_acquire killed or replaced its own pid"

echo "finish: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
