#!/bin/sh
# login.cgi - verify admin + password, set session cookie (5-min sliding, browser-close)
export PATH=$PATH:/fhrom/bin:/usr/sbin:/sbin:/bin
umask 077
SESS_DIR="${EXT_STATE_DIR:-/tmp}"

# Log through the engine so the page and the engine share one file and format.
# The no-op is defined first: if the tool is missing, the request still answers.
log_event() { :; }
EXTENDER_SH="${EXTENDER_SH:-/fhconf/mytools/extender.sh}"
[ -r "$EXTENDER_SH" ] && EXT_LOG_ONLY=1 . "$EXTENDER_SH" 2>/dev/null

# find passwd file (web root parent) or test override
if [ -n "$PASSWD_FILE" ]; then
  PASSWD="$PASSWD_FILE"
else
  DIR=$(cd "$(dirname "$0")/../.." && pwd)
  PASSWD="$DIR/passwd"
fi

# Login failure lockout: 3 failed attempts -> 1-minute lockout
FAIL_FILE="/tmp/ext_login_failures"
NOW=$(date +%s)
FAILURES=0
LOCKOUT_UNTIL=0
if [ -f "$FAIL_FILE" ]; then
  FAILURES=$(cut -d'|' -f1 "$FAIL_FILE" 2>/dev/null | tr -d ' ')
  LOCKOUT_UNTIL=$(cut -d'|' -f2 "$FAIL_FILE" 2>/dev/null | tr -d ' ')
  case "$FAILURES" in ''|*[!0-9]*) FAILURES=0;; esac
  case "$LOCKOUT_UNTIL" in ''|*[!0-9]*) LOCKOUT_UNTIL=0;; esac
fi
# Reset counter once lockout has expired
if [ "$LOCKOUT_UNTIL" -gt 0 ] && [ "$LOCKOUT_UNTIL" -le "$NOW" ] 2>/dev/null; then
  FAILURES=0
  LOCKOUT_UNTIL=0
fi
# Enforce lockout
if [ "$LOCKOUT_UNTIL" -gt "$NOW" ] 2>/dev/null; then
  REMAINING=$((LOCKOUT_UNTIL - NOW))
  log_event "login lockout"
  echo "Content-Type: text/plain"
  echo "Status: 429 Too Many Requests"
  echo ""
  echo "Too many failed attempts. Try again in ${REMAINING}s."
  exit 0
fi

# Simple decode: python3 locally for tests, httpd -d on router (for %XX / + in passwords)
dec() {
  if command -v python3 >/dev/null 2>&1; then
    printf '%s' "$1" | python3 -c 'import sys,urllib.parse; sys.stdout.write(urllib.parse.unquote_plus(sys.stdin.read()))'
  elif command -v httpd >/dev/null 2>&1; then
    httpd -d "$1" 2>/dev/null || printf '%s' "$1"
  else
    printf '%s' "$1"
  fi
}

# Read POST body (Content-Length honored by httpd; test uses pipe)
BODY=$(cat)
U=$(printf '%s' "$BODY" | tr '&' '\n' | grep '^username=' | head -n1 | cut -d= -f2-)
P=$(printf '%s' "$BODY" | tr '&' '\n' | grep '^password=' | head -n1 | cut -d= -f2-)
U=$(dec "$U")
P=$(dec "$P")

OK=0
if [ "$U" = "admin" ] && [ -f "$PASSWD" ]; then
  STORED=$(cut -d: -f2 "$PASSWD" | tr -d '\r\n')
  CALC=$(printf '%s' "admin:Extender:$P" | md5sum | awk '{print $1}')
  [ "$CALC" = "$STORED" ] && OK=1
fi

echo "Content-Type: text/plain"
if [ "$OK" = "1" ]; then
  # One device at a time: drop expired sessions, then refuse if a live one exists.
  for f in "$SESS_DIR"/ext_sess_*; do
    [ -e "$f" ] || continue
    s=$(cat "$f" 2>/dev/null)
    case "$s" in
      ''|*[!0-9]*) rm -f "$f" ;;
      *) [ $((NOW - s)) -le 300 ] || rm -f "$f" ;;
    esac
  done
  for f in "$SESS_DIR"/ext_sess_*; do
    [ -e "$f" ] || continue
    log_event "login refused"
    echo "Status: 409 Conflict"
    echo ""
    echo "Another device is signed in."
    exit 0
  done
  TOK=$(head -c 32 /dev/urandom 2>/dev/null | md5sum | awk '{print $1}')
  [ -n "$TOK" ] || TOK=$(date +%s | md5sum | awk '{print $1}')
  NOW=$(date +%s)
  printf '%s\n' "$NOW" > "$SESS_DIR/ext_sess_$TOK"
  chmod 600 "$SESS_DIR/ext_sess_$TOK" 2>/dev/null
  echo "Set-Cookie: session=$TOK; Path=/; HttpOnly; SameSite=Strict"
  echo ""
  echo "OK"
  log_event "login ok"
  # Reset failure counter on successful login
  printf '0|0\n' > "$FAIL_FILE"
  chmod 600 "$FAIL_FILE" 2>/dev/null
else
  FAILURES=$((FAILURES + 1))
  if [ "$FAILURES" -ge 3 ]; then
    LOCKOUT_UNTIL=$((NOW + 60))
  fi
  printf '%s|%s\n' "$FAILURES" "$LOCKOUT_UNTIL" > "$FAIL_FILE"
  chmod 600 "$FAIL_FILE" 2>/dev/null
  # Never the submitted username or password: people type one into the other.
  log_event "login wrong"
  echo "Status: 401 Unauthorized"
  echo ""
  echo "Wrong username or password."
fi
