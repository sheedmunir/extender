#!/bin/sh
# logout.cgi - clear session file and cookie
export PATH=$PATH:/fhrom/bin:/usr/sbin:/sbin:/bin
umask 077
SESS_DIR="${EXT_STATE_DIR:-/tmp}"

# Log through the engine so the page and the engine share one file and format.
log_event() { :; }
EXTENDER_SH="${EXTENDER_SH:-/fhconf/mytools/extender.sh}"
[ -r "$EXTENDER_SH" ] && EXT_LOG_ONLY=1 . "$EXTENDER_SH" 2>/dev/null

COOK=$(printf '%s' "$HTTP_COOKIE" | tr ';' '\n' | sed 's/^ *//' | grep '^session=' | cut -d= -f2 | tr -d ' \r')
if [ -n "$COOK" ]; then
  rm -f "$SESS_DIR/ext_sess_$COOK"
  log_event "logout"
fi
echo "Content-Type: text/plain"
echo "Set-Cookie: session=; Path=/; Max-Age=0; HttpOnly; SameSite=Strict"
echo ""
echo "Logged out."
