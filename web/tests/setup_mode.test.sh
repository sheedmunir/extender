#!/bin/sh
set -u
D="$(cd "$(dirname "$0")/../.." && pwd)"
EXT="$D/extender.sh"
T=$(mktemp -d)
pass=0; fail=0
ok(){ pass=$((pass+1)); }
no(){ fail=$((fail+1)); echo "FAIL: $1"; }
mkdir -p "$T/bin"
for c in wpa_supplicant wpa_cli brctl ifconfig udhcpd ip insmod iptables; do
  printf '#!/bin/sh\necho "$0 $*" >> "'"$T"'/calls.log"\n' > "$T/bin/$c"
  chmod +x "$T/bin/$c"
done
cat > "$T/bin/wl" <<EOF
#!/bin/sh
echo "\$0 \$*" >> "$T/calls.log"
case "\$*" in "-i wl0.1 ssid") echo 'Current SSID: "Ext"' ;; "-i wl0.1 status") echo 'SSID: "Ext"' ;; esac
exit 0
EOF
chmod +x "$T/bin/wl"
printf '#!/bin/sh\necho "$0 $*" >> "'"$T"'/calls.log"\nsleep 5\n' > "$T/bin/udhcpd"
chmod +x "$T/bin/udhcpd"
mkdir -p "$T/tools/web" "$T/state"
printf '#!/bin/sh\necho "start.sh $*" >> "'"$T"'/calls.log"\n' > "$T/tools/web/start.sh"
chmod +x "$T/tools/web/start.sh"

EXT_TOOLS_DIR="$T/tools" EXT_STATE_DIR="$T/state" PATH="$T/bin:$PATH" sh "$EXT" -h | grep -q '\-u ' && ok || no "usage has no -u line"

EXT_TOOLS_DIR="$T/tools" EXT_STATE_DIR="$T/state" PATH="$T/bin:$PATH" sh "$EXT" -u > "$T/out" 2>&1
[ "$?" -eq 0 ] && ok || no "-u exited non-zero"
[ -f "$T/state/ext_setup_mode" ] && ok || no "no setup marker"
grep -q '^result=waiting$' "$T/state/ext_setup_state" && ok || no "state is not waiting"
grep -q '^lan=192.168.50.1$' "$T/state/ext_setup_state" && ok || no "lan is not 192.168.50.1"
grep -q 'wl -i wl0 apsta 1' "$T/calls.log" && ok || no "wl0 not put in apsta mode"
grep -q 'wl -i wl0.1 ap 1' "$T/calls.log" && ok || no "wl0.1 not set to AP"
grep -q 'wl -i wl0 chanspec' "$T/calls.log" && ok || no "wl0 channel not pinned before the AP starts"
grep -q 'wl -i wl1 radio off' "$T/calls.log" && ok || no "wl1 not left off"
grep -q 'brctl addbr br0' "$T/calls.log" && ok || no "br0 not created"
grep -q 'brctl addif br0 wl0.1' "$T/calls.log" && ok || no "wl0.1 not bridged"
grep -q 'ifconfig br0 192.168.50.1 netmask 255.255.255.0 up' "$T/calls.log" && ok || no "br0 not addressed"
grep -q 'udhcpd' "$T/calls.log" && ok || no "udhcpd not started"
grep -q 'wpa_supplicant .* -i wl0' "$T/calls.log" && ok || no "no scanner on wl0"
grep -q 'start.sh' "$T/calls.log" && ok || no "page not started"
[ -s "$T/state/ext_setup.lock" ] && ok || no "no lock file"

# A second -u must kill a live holder before rebuilding.
sleep 30 & SPID=$!
printf '%s' "$SPID" > "$T/state/ext_setup.lock"
EXT_TOOLS_DIR="$T/tools" EXT_STATE_DIR="$T/state" PATH="$T/bin:$PATH" sh "$EXT" -u >/dev/null 2>&1
kill -0 "$SPID" 2>/dev/null && no "live lock holder was not killed" || ok
kill "$SPID" 2>/dev/null
grep -c 'brctl addbr br0' "$T/calls.log" | grep -q '^2$' && ok || no "stack not rebuilt exactly once after the second -u"
awk '
  /brctl addbr br0/ { a++; if (a == 2) second_add = NR }
  /brctl delbr br0/ { if (a == 1) delbr = NR }
  END { if (second_add && delbr && delbr < second_add) exit 0; exit 1 }
' "$T/calls.log" && ok || no "second -u did not delete the old bridge before adding br0"

# Only -u may leave the marker set: a normal run and -k both end setup mode.
EXT_TOOLS_DIR="$T/tools" EXT_STATE_DIR="$T/state" PATH="$T/bin:$PATH" sh "$EXT" -r >/dev/null 2>&1 < /dev/null
[ ! -e "$T/state/ext_setup_mode" ] && ok || no "a normal run left the setup marker behind"
printf '1' > "$T/state/ext_setup_mode"
EXT_TOOLS_DIR="$T/tools" EXT_STATE_DIR="$T/state" PATH="$T/bin:$PATH" sh "$EXT" -k >/dev/null 2>&1
[ ! -e "$T/state/ext_setup_mode" ] && ok || no "-k left the setup marker behind"

# Failure path: a failed bridge step must abort before marker/state are written.
F=$(mktemp -d)
cp -R "$T/bin" "$T/tools" "$F/"
mkdir -p "$F/state"
printf '#!/bin/sh\necho "$0 $*" >> "'"$F"'/calls.log"\n[ "$1" = addif ] && [ "$2" = br0 ] && [ "$3" = wl0.1 ] && exit 1\nexit 0\n' > "$F/bin/brctl"
chmod +x "$F/bin/brctl"
EXT_TOOLS_DIR="$F/tools" EXT_STATE_DIR="$F/state" PATH="$F/bin:$PATH" sh "$EXT" -u > "$F/out" 2>&1
[ "$?" -ne 0 ] && ok || no "failure path exited zero"
grep -q '^result=failed$' "$F/state/ext_setup_state" && ok || no "failure state is not failed"
[ ! -e "$F/state/ext_setup_mode" ] && ok || no "marker written on failure"

# WPA2: with a wl0.1 password saved, hostapd owns the AP; wl must stay out of open mode.
W=$(mktemp -d)
cp -R "$T/bin" "$T/tools" "$W/"
sed -i "s#$T#$W#g" "$W"/bin/* "$W"/tools/web/start.sh
mkdir -p "$W/state" "$W/tools"
printf 'wl0.1=secret123\n' > "$W/tools/wpa.conf"
printf '#!/bin/sh\necho "hostapd $*" >> "'"$W"'/calls.log"\nsleep 5\n' > "$W/bin/hostapd"
chmod +x "$W/bin/hostapd"
EXT_TOOLS_DIR="$W/tools" EXT_STATE_DIR="$W/state" PATH="$W/bin:$PATH" sh "$EXT" -u > "$W/out" 2>&1
grep -q 'hostapd' "$W/calls.log" && ok || no "hostapd not started with a saved WPA2 password"
grep -q 'wl -i wl0.1 auth 0' "$W/calls.log" && no "wl0.1 forced open despite a saved WPA2 password" || ok
grep -q 'wl -i wl0.1 ssid' "$W/calls.log" && no "wl0.1 pre-configured before hostapd owns it" || ok
awk '/brctl addif br0 wl0.1/ { b=NR } /hostapd .*hostapd-wl0.1.conf/ { h=NR } END { exit (b && h && b < h) ? 0 : 1 }' "$W/calls.log" && ok || no "hostapd started before wl0.1 was bridged"

# A wl0.1 that never beacons must fail setup mode instead of reporting READY.
N=$(mktemp -d)
cp -R "$T/bin" "$T/tools" "$N/"
sed -i "s#$T#$N#g" "$N"/bin/* "$N"/tools/web/start.sh
mkdir -p "$N/state"
printf '#!/bin/sh\necho "$0 $*" >> "'"$N"'/calls.log"\ncase "$*" in "-i wl0.1 ssid"|"-i wl0.1 status") echo "Not associated. Last associated with SSID: \"\"" ;; esac\nexit 0\n' > "$N/bin/wl"
chmod +x "$N/bin/wl"
EXT_TOOLS_DIR="$N/tools" EXT_STATE_DIR="$N/state" PATH="$N/bin:$PATH" sh "$EXT" -u > "$N/out" 2>&1
[ "$?" -ne 0 ] && ok || no "unassociated AP did not fail setup"
grep -q '^result=failed$' "$N/state/ext_setup_state" && ok || no "unassociated AP did not record failure"
grep -q '^reason=setup failed (wl0.1 not beaconing)$' "$N/state/ext_setup_state" && ok || no "unassociated AP reason missing"
[ ! -e "$N/state/ext_setup_mode" ] && ok || no "marker written with an unassociated AP"

echo "setup mode: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
