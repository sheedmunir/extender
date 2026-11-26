#!/bin/sh
# setup_subnet.test.sh - pick_lan walks 192.168.50 192.168.1 192.168.77 172.16.50 10.77.77
# and echoes the first candidate the uplink does not overlap.
set -u
D="$(cd "$(dirname "$0")/../.." && pwd)"
EXT="$D/extender.sh"
T=$(mktemp -d)
pass=0; fail=0
ok(){ pass=$((pass+1)); }
no(){ fail=$((fail+1)); echo "FAIL: $1"; }
mkdir -p "$T/tools" "$T/state"

# Source only the helpers: empty first arg keeps arg parsing on the scan path,
# and the seam returns before any side effects past the helper definitions.
set -- ''
EXT_TOOLS_DIR="$T/tools"
EXT_STATE_DIR="$T/state"
EXT_FUNCS_ONLY=1
. "$EXT"

command -v pick_lan >/dev/null 2>&1 && ok || no "pick_lan is not defined after sourcing with EXT_FUNCS_ONLY=1"

check(){ # name up_ip up_pfx want_lan
  UP_IP=$2
  UP_PFX=$3
  out=$(pick_lan)
  rc=$?
  [ "$rc" -eq 0 ] && [ "$out" = "$4" ] && ok || no "$1: got '$out' (rc=$rc), want '$4'"
}

check "192.168.50.7/24 moves to 192.168.1" 192.168.50.7 24 192.168.1
check "192.168.1.7/24 keeps 192.168.50" 192.168.1.7 24 192.168.50
check "10.77.77.9/24 keeps 192.168.50" 10.77.77.9 24 192.168.50
check "172.16.9.4/16 keeps 192.168.50" 172.16.9.4 16 192.168.50

# All five busy: subnet_busy reporting busy for every candidate must make
# pick_lan echo nothing and return 1.
subnet_busy(){ return 0; }
out=$(pick_lan)
rc=$?
[ "$rc" -eq 1 ] && [ -z "$out" ] && ok || no "all busy: got '$out' (rc=$rc), want empty and rc=1"

echo "setup subnet: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
