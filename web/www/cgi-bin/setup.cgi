#!/bin/sh
# setup.cgi - setup-mode state for the Extender page (protected by 5-min cookie).
# Plain key=value lines, no HTML: mode, result, lan, reason.
export PATH=$PATH:/fhrom/bin:/usr/sbin:/sbin:/bin
umask 077
SESS_DIR="${EXT_STATE_DIR:-/tmp}"

# Session check (5-min sliding idle, browser-close cookie)
COOK=$(printf '%s' "$HTTP_COOKIE" | tr ';' '\n' | sed 's/^ *//' | grep '^session=' | cut -d= -f2 | tr -d ' \r')
SF="$SESS_DIR/ext_sess_$COOK"
NOW=$(date +%s)
SEEN=$(cat "$SF" 2>/dev/null)
case "$SEEN" in ''|*[!0-9]*) AUTH=0;; *) AGE=$((NOW-SEEN)); if [ "$AGE" -le 300 ]; then AUTH=1; else AUTH=0; rm -f "$SF"; fi;; esac
# Test override: TEST_FORCE_AUTH=1 bypasses locally (no session file) - never set on router
if [ "$TEST_FORCE_AUTH" = "1" ] && [ -z "$COOK" ]; then AUTH=1; fi
if [ "$AUTH" != "1" ]; then
  echo "Content-Type: text/plain"
  echo "Status: 401 Unauthorized"
  echo ""
  echo "Login required."
  exit 0
fi

STATE_DIR="${EXT_STATE_DIR:-/tmp}"

RESULT=waiting
LAN=
REASON=
if [ -f "$STATE_DIR/ext_setup_state" ]; then
  RESULT=$(sed -n 's/^result=//p' "$STATE_DIR/ext_setup_state" | head -n1)
  LAN=$(sed -n 's/^lan=//p' "$STATE_DIR/ext_setup_state" | head -n1)
  REASON=$(sed -n 's/^reason=//p' "$STATE_DIR/ext_setup_state" | head -n1)
fi

MODE=normal
if [ -e "$STATE_DIR/ext_setup_mode" ]; then MODE=setup; fi

echo "Content-Type: text/plain"
echo "Cache-Control: no-store"
echo ""
printf 'mode=%s\n' "$MODE"
printf 'result=%s\n' "$RESULT"
printf 'lan=%s\n' "$LAN"
printf 'reason=%s\n' "$REASON"
exit 0
