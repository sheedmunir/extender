#!/bin/sh
# setup_ui.test.sh - the dashboard surfaces setup mode and locks the 5GHz AP
set -u
D="$(cd "$(dirname "$0")/../.." && pwd)"
INDEX="$D/web/www/index.html"
pass=0; fail=0
ok(){ pass=$((pass+1)); }
no(){ fail=$((fail+1)); echo "FAIL: $1"; }

# The page fetches setup.cgi and renders its state into a banner.
grep -q 'cgi-bin/setup.cgi' "$INDEX" && ok || no "no setup.cgi fetch in the page"
grep -q 'function setup()' "$INDEX" && ok || no "no setup() loader"
grep -q 'id="setupBanner"' "$INDEX" && ok || no "no banner element"
grep -q '\.setup-banner{' "$INDEX" && ok || no "no banner style rule"

# Banner style uses tokens only - never a raw hex colour.
BLOCK=$(sed -n '/\.setup-banner/,/}/p' "$INDEX")
printf '%s' "$BLOCK" | grep -Eq '#[0-9a-fA-F]{3,6}' && no "raw hex in the banner style" || ok

# Setup-mode text and failure reason; the banner is gated on the marker alone.
grep -q "var isSetup=state.mode==='setup';" "$INDEX" && ok || no "banner not gated on the marker alone"
grep -q 'Setup mode — pick an uplink below.' "$INDEX" && ok || no "no setup-mode banner text"
grep -q "result==='failed'" "$INDEX" && ok || no "no failed-result branch"
grep -q 'state.reason' "$INDEX" && ok || no "failure reason not shown"
grep -q "result==='ok'" "$INDEX" && no "normal-mode fetch still shows setup wording on an ok result" || ok

# 5GHz AP is disabled and visually muted, and restored in normal mode.
grep -q 'swAp5g.disabled' "$INDEX" && ok || no "5GHz switch not locked in setup mode"
grep -q "toggle('muted'" "$INDEX" && ok || no "5GHz card not muted in setup mode"

# Loader runs on load and after every successful status refresh.
[ "$(grep -c 'setup();' "$INDEX")" -ge 2 ] && ok || no "setup() is not called on load and after loadStatus"

echo "setup UI: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
