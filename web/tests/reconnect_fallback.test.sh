#!/bin/sh
# reconnect_fallback.test.sh - -r has no rollback of its own: every failure must
# leave a setup AP + page instead of stranding the node, and a success must rebind
# the page to the new br0 address.
set -u
D="$(cd "$(dirname "$0")/../.." && pwd)"
EXT="$D/extender.sh"
T=$(mktemp -d)
pass=0; fail=0
ok(){ pass=$((pass+1)); }
no(){ fail=$((fail+1)); echo "FAIL: $1"; }

# No setup marker is pre-created: a fallback must be the thing that writes it.
sandbox() {
  R=$1
  mkdir -p "$R/bin" "$R/tools/web" "$R/state"
  printf 'TestNet|PSK|12345678\n' > "$R/tools/passwords"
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

# wrong: ASSOCIATED then DISCONNECTED => wrong password. ok: COMPLETED first.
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
    if [ "\$((n % 2))" -eq 1 ]; then
      echo "wpa_state=ASSOCIATED"
    else
      echo "wpa_state=DISCONNECTED"
    fi ;;
  *) echo "wpa_state=COMPLETED" ;;
esac
EOF
  chmod +x "$R/bin/wpa_cli"
}

# yes: hand the uplink an address; no: leave it addressless.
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

run_r() {
  R=$1; N=$2
  EXT_NO_WATCH=1 EXT_TOOLS_DIR="$R/tools" EXT_STATE_DIR="$R/state" PATH="$R/bin:$PATH" \
    sh "$EXT" -r "$N" > "$R/out" 2>&1
  printf '%s' "$?" > "$R/rc"
}

count() { n=$(grep -c "$1" "$2" 2>/dev/null); printf '%s' "${n:-0}"; }

# 1. Join failure: fall back to setup mode, record the prefixed reason.
R="$T/joinfail"; sandbox "$R"; wpa_status "$R" wrong; udhcp_stub "$R" no
run_r "$R" 1
[ "$(cat "$R/rc")" -eq 1 ] && ok || no "-r join failure: exit was not 1"
[ -f "$R/state/ext_setup_mode" ] && ok || no "-r join failure: no setup marker"
grep -q '^result=failed$' "$R/state/ext_setup_state" && ok || no "-r join failure: result not failed"
grep -q '^reason=Reconnect failed: wrong password$' "$R/state/ext_setup_state" && ok || no "-r join failure: reason not prefixed"
grep -q 'brctl addbr br0' "$R/calls.log" && ok || no "-r join failure: setup AP not rebuilt"
grep -q 'Setup mode: join' "$R/out" && ok || no "-r join failure: no setup recovery message"

# 2. No saved networks: fall back instead of stranding, and never touch the radio.
R="$T/empty"; sandbox "$R"; : > "$R/tools/passwords"; wpa_status "$R" ok; udhcp_stub "$R" yes
run_r "$R" 1
[ "$(cat "$R/rc")" -eq 1 ] && ok || no "-r empty list: exit was not 1"
[ -f "$R/state/ext_setup_mode" ] && ok || no "-r empty list: no setup marker"
grep -q '^reason=Reconnect failed: no saved networks$' "$R/state/ext_setup_state" && ok || no "-r empty list: wrong reason"
[ "$(count 'wpa_cli' "$R/calls.log")" -eq 0 ] && ok || no "-r empty list: radio was touched"

# 3. Bad argument: fall back instead of exiting with nothing up.
R="$T/badarg"; sandbox "$R"; wpa_status "$R" ok; udhcp_stub "$R" yes
run_r "$R" abc
[ "$(cat "$R/rc")" -eq 1 ] && ok || no "-r bad arg: exit was not 1"
[ -f "$R/state/ext_setup_mode" ] && ok || no "-r bad arg: no setup marker"
grep -q '^reason=Reconnect failed: bad network number$' "$R/state/ext_setup_state" && ok || no "-r bad arg: wrong reason"
[ "$(count 'wpa_cli' "$R/calls.log")" -eq 0 ] && ok || no "-r bad arg: radio was touched"

# 4. Joined but no DHCP address: fall back, don't continue half-configured.
R="$T/nodhcp"; sandbox "$R"; wpa_status "$R" ok; udhcp_stub "$R" no
run_r "$R" 1
[ "$(cat "$R/rc")" -eq 1 ] && ok || no "-r no dhcp: exit was not 1"
[ -f "$R/state/ext_setup_mode" ] && ok || no "-r no dhcp: no setup marker"
grep -q '^reason=Reconnect failed: no DHCP address$' "$R/state/ext_setup_state" && ok || no "-r no dhcp: wrong reason"

# 5. No free subnet: fall back instead of exiting with nothing up.
R="$T/nosubnet"; sandbox "$R"; wpa_status "$R" ok; udhcp_stub "$R" yes 192.168.1.7/0
run_r "$R" 1
[ "$(cat "$R/rc")" -eq 1 ] && ok || no "-r no subnet: exit was not 1"
[ -f "$R/state/ext_setup_mode" ] && ok || no "-r no subnet: no setup marker"
grep -q '^reason=Reconnect failed: no free subnet$' "$R/state/ext_setup_state" && ok || no "-r no subnet: wrong reason"
grep -q 'ERROR: could not find a free subnet for the extender.' "$R/out" && ok || no "-r no subnet: message changed"

# 6. Success: the page must be rebound to the new br0 address, and setup mode
# must stay off.
R="$T/success"; sandbox "$R"; wpa_status "$R" ok; udhcp_stub "$R" yes
run_r "$R" 1
[ "$(cat "$R/rc")" -eq 0 ] && ok || no "-r success: exit was not 0"
grep -q 'READY' "$R/out" && ok || no "-r success: no READY banner"
[ ! -e "$R/state/ext_setup_mode" ] && ok || no "-r success: setup marker left behind"
grep -q 'start.sh' "$R/calls.log" && ok || no "-r success: page not rebound to the new br0 address"

# 7. hostapd must follow the uplink's channel; 6 is only the last resort.
C="$T/chan"; mkdir -p "$C/bin"
printf '#!/bin/sh\n[ "$*" = "-i wl0 status" ] && echo "Primary channel: 11"\nexit 0\n' > "$C/bin/wl"
chmod +x "$C/bin/wl"
got=$(set -- ""; EXT_FUNCS_ONLY=1 EXT_TOOLS_DIR="$C" EXT_STATE_DIR="$C" PATH="$C/bin:$PATH" . "$EXT" >/dev/null 2>&1; uplink_channel)
[ "$got" = 11 ] && ok || no "uplink_channel did not read the uplink channel"
printf '#!/bin/sh\nexit 0\n' > "$C/bin/wl"
got=$(set -- ""; EXT_FUNCS_ONLY=1 EXT_TOOLS_DIR="$C" EXT_STATE_DIR="$C" PATH="$C/bin:$PATH" . "$EXT" >/dev/null 2>&1; uplink_channel)
[ "$got" = 6 ] && ok || no "uplink_channel did not fall back to 6"

# 8. A failed first join must not end the run: -r gets a second chance, and a
# later attempt that completes must succeed.
R="$T/retryjoin"; sandbox "$R"; udhcp_stub "$R" yes
cat > "$R/bin/wpa_supplicant" <<EOF
#!/bin/sh
echo "wpa_supplicant \$*" >> "$R/calls.log"
n=0; [ -f "$R/starts" ] && n=\$(cat "$R/starts"); n=\$((n + 1))
printf '%s' "\$n" > "$R/starts"
exit 0
EOF
chmod +x "$R/bin/wpa_supplicant"
cat > "$R/bin/wpa_cli" <<EOF
#!/bin/sh
echo "wpa_cli \$*" >> "$R/calls.log"
[ "\$3" = status ] || exit 0
n=0; [ -f "$R/starts" ] && n=\$(cat "$R/starts")
if [ "\$n" -ge 2 ]; then echo "wpa_state=COMPLETED"; exit 0; fi
c=0; [ -f "$R/st" ] && c=\$(cat "$R/st"); c=\$((c + 1)); printf '%s' "\$c" > "$R/st"
[ "\$c" -eq 1 ] && echo "wpa_state=ASSOCIATED" || echo "wpa_state=DISCONNECTED"
EOF
chmod +x "$R/bin/wpa_cli"
run_r "$R" 1
[ "$(cat "$R/rc")" -eq 0 ] && ok || no "-r retry: gave up after one failed join"
grep -q 'READY' "$R/out" && ok || no "-r retry: no READY banner"
[ ! -e "$R/state/ext_setup_mode" ] && ok || no "-r retry: fell back to setup mode on a retryable failure"
[ "$(cat "$R/starts")" -ge 2 ] && ok || no "-r retry: wpa_supplicant was not restarted"

# 9. A lost DHCP reply must be asked for again before giving up.
R="$T/retrydhcp"; sandbox "$R"; wpa_status "$R" ok
cat > "$R/bin/udhcpc" <<EOF
#!/bin/sh
echo "udhcpc \$*" >> "$R/calls.log"
n=0; [ -f "$R/dhcpn" ] && n=\$(cat "$R/dhcpn"); n=\$((n + 1))
printf '%s' "\$n" > "$R/dhcpn"
[ "\$n" -ge 2 ] && printf '192.168.1.7/24\n' > "$R/uplink_addr"
exit 0
EOF
chmod +x "$R/bin/udhcpc"
run_r "$R" 1
[ "$(cat "$R/rc")" -eq 0 ] && ok || no "-r dhcp retry: gave up after one silent DHCP"
[ "$(cat "$R/dhcpn")" -eq 2 ] && ok || no "-r dhcp retry: DHCP was not asked twice"
[ ! -e "$R/state/ext_setup_mode" ] && ok || no "-r dhcp retry: fell back to setup mode"

# 10. A slow old station is waited for, not raced: the run still succeeds while
# ps briefly still lists the instance we just asked to stop.
R="$T/slowold"; sandbox "$R"; wpa_status "$R" ok; udhcp_stub "$R" yes
cat > "$R/bin/ps" <<EOF
#!/bin/sh
n=0; [ -f "$R/psn" ] && n=\$(cat "$R/psn"); n=\$((n + 1))
printf '%s' "\$n" > "$R/psn"
[ "\$n" -eq 1 ] && echo " 4321 wpa_supplicant -B -i wl0" || echo " 1234 udhcpd /tmp/udhcpd.conf"
EOF
chmod +x "$R/bin/ps"
run_r "$R" 1
[ "$(cat "$R/rc")" -eq 0 ] && ok || no "slow old station: run failed"
grep -q 'READY' "$R/out" && ok || no "slow old station: no READY banner"

echo "reconnect fallback: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
