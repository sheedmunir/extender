#!/bin/sh
# extender.sh - Dual-band WiFi extender with persistent credentials, reconnect,
# status, and teardown. Run with sh extender.sh -h for usage.

export PATH=$PATH:/fhrom/bin:/usr/sbin:/sbin:/bin
# AU: 2.4GHz channels 1-13 and the high-power table. US stops at 11, which made
# an uplink on channel 13 invisible to the scan (and unbroadcastable by hostapd).
CC="AU"
TAB=$(printf '\t')
umask 077
trap 'stty echo 2>/dev/null' EXIT
trap 'stty echo 2>/dev/null; exit 1' INT

# ------------------------------------------------------------------ config
TOOLS_DIR="${EXT_TOOLS_DIR:-/fhconf/mytools}"
STATE_DIR="${EXT_STATE_DIR:-/tmp}"
SETUP_MARKER="$STATE_DIR/ext_setup_mode"
SETUP_STATE="$STATE_DIR/ext_setup_state"
SETUP_LOCK="$STATE_DIR/ext_setup.lock"
WATCH_PID="$STATE_DIR/ext_watch.pid"
PASS_FILE="$TOOLS_DIR/passwords"
SSID_5G="Ext5G"
SSID_2G="Ext"

# ------------------------------------------------------------------ log
# Append-only record beside the tools: /tmp dies on a boot break, so a failure
# cannot be inspected afterwards without this. One line per event:
#   <epoch> up=<secs> <event> [k=v ...]
# up= is the only reliable time base (no RTC); epoch is there to sort.
# Logging must never change behavior: every write is best effort, the file is
# 600 via umask 077, and rotation keeps one previous generation (128 KB total).
LOG_FILE="${EXT_LOG:-$TOOLS_DIR/ext.log}"

log_event() {
  {
    _lnow=$(date +%s 2>/dev/null)
    case "$_lnow" in ''|*[!0-9]*) _lnow=0 ;; esac
    _lup=$(sed -n 's/\..*//p' /proc/uptime 2>/dev/null | head -n 1)
    case "$_lup" in ''|*[!0-9]*) _lup=0 ;; esac
    _lsz=$(wc -c < "$LOG_FILE" 2>/dev/null)
    case "$_lsz" in ''|*[!0-9]*) _lsz=0 ;; esac
    if [ "$_lsz" -gt 65536 ]; then
      mv "$LOG_FILE" "$LOG_FILE.1" 2>/dev/null
    fi
    printf '%s up=%s %s\n' "$_lnow" "$_lup" "$*" >> "$LOG_FILE"
  } 2>/dev/null
  return 0
}

# Sourced by the web CGIs for log_event only: stop before the config block so a
# page request never creates files or installs traps.
[ "${EXT_LOG_ONLY:-0}" = 1 ] && return 0 2>/dev/null || true

# Load saved SSIDs from persistence file (overrides defaults; corrupted -> defaults)
SSID_CONF="$TOOLS_DIR/ssid.conf"
if [ -f "$SSID_CONF" ]; then
  while IFS='=' read -r _key _val; do
    case "$_key" in
      wl0.1) SSID_2G="$_val" ;;
      wl1)   SSID_5G="$_val" ;;
    esac
  done < "$SSID_CONF" 2>/dev/null || true
fi

# Load saved MACs from persistence file (wl0/wl0.1/wl1)
MAC_CONF="$TOOLS_DIR/mac.conf"
MAC_0G=""
MAC_2G=""
MAC_5G=""
if [ -f "$MAC_CONF" ]; then
  while IFS='=' read -r _key _val; do
    case "$_key" in
      wl0)   MAC_0G="$_val" ;;
      wl0.1) MAC_2G="$_val" ;;
      wl1)   MAC_5G="$_val" ;;
    esac
  done < "$MAC_CONF" 2>/dev/null || true
fi

# Load saved WPA2 password for the 2.4GHz AP (wl0.1)
WPA_CONF="$TOOLS_DIR/wpa.conf"
WPA_2G=""
if [ -f "$WPA_CONF" ]; then
  while IFS='=' read -r _key _val; do
    case "$_key" in
      wl0.1) WPA_2G="$_val" ;;
    esac
  done < "$WPA_CONF" 2>/dev/null || true
fi

# Runtime AP on/off state (no persistence; lost on reboot)
AP_STATE="/tmp/ext_ap_state"
AP_2G_ON=1
AP_5G_ON=0   # wl1 off by default
if [ -f "$AP_STATE" ]; then
  while IFS='=' read -r _key _val; do
    case "$_key" in
      wl0.1) case "$_val" in 0|off|OFF) AP_2G_ON=0 ;; 1|on|ON) AP_2G_ON=1 ;; esac ;;
      wl1)   case "$_val" in 0|off|OFF) AP_5G_ON=0 ;; 1|on|ON) AP_5G_ON=1 ;; esac ;;
    esac
  done < "$AP_STATE" 2>/dev/null || true
fi
# Write current state to file so status.cgi can read it
: > "$AP_STATE"
if [ "$AP_2G_ON" = "1" ]; then
  _2g_state=on
else
  _2g_state=off
fi
if [ "$AP_5G_ON" = "1" ]; then
  _5g_state=on
else
  _5g_state=off
fi
printf 'wl0.1=%s\n' "$_2g_state" >> "$AP_STATE"
printf 'wl1=%s\n' "$_5g_state" >> "$AP_STATE"
chmod 600 "$AP_STATE"

mkdir -p "$TOOLS_DIR"
[ -f "$PASS_FILE" ] || : > "$PASS_FILE"

# ------------------------------------------------------------------ argument parsing (before anything touches the radios)
MODE=scan
RNUM=""
WN=""

case "$1" in
  "")
    MODE=scan
    ;;
  -h|--help)
    cat <<USAGE
Usage:
  sh $0               Scan for WiFi and connect
  sh $0 -r            List saved networks and choose one
  sh $0 -r <N>        Reconnect directly to saved network N
  sh $0 -r -d <N>     Delete saved network N
  sh $0 -s            Show current status (uplink, both APs, clients)
  sh $0 -k            Stop the extender and clean up
  sh $0 -u            Setup mode: APs + page, no uplink (pick one in the browser)
  sh $0 -w <SSID>     Watch the uplink; rebuild if it drops and comes back
  sh $0 -h            Show this help
USAGE
    exit 0
    ;;
  -s)
    MODE=status
    ;;
  -k)
    MODE=kill
    ;;
  -u)
    MODE=setup
    ;;
  -w)
    MODE=watch
    WN="$2"
    ;;
  -r)
    if [ "$2" = "-d" ]; then
      MODE=delete
      RNUM="$3"
    elif [ -n "$2" ]; then
      MODE=reconnect_num
      RNUM="$2"
    else
      MODE=reconnect_list
    fi
    ;;
  --finish)
    MODE=finish
    RNUM="$2"
    ;;
  *)
    echo "Unknown option: $1"
    echo "Use 'sh $0 -h' for help."
    exit 1
    ;;
esac

# ------------------------------------------------------------------ helpers used by -s / -k / -r -d (read-only or standalone)

show_clients() {
  iface=$1
  label=$2
  echo "  $label clients:"
  raw=$(wl -i "$iface" assoclist 2>/dev/null | sed -n 's/^assoclist //p')
  if [ -z "$raw" ]; then
    echo "    (none)"
    return
  fi
  printf '%s\n' "$raw" | tr ' ' '\n' | while read -r m; do
    [ -n "$m" ] || continue
    mlow=$(echo "$m" | tr 'A-Z' 'a-z')
    ip=$(dumpleases -f /tmp/udhcpd.leases 2>/dev/null | awk -v mac="$mlow" 'tolower($1)==mac{print $2}')
    echo "    $m  ${ip:-no lease yet}"
  done
}

status_report() {
  echo "== Extender status =="
  up_state=$(wpa_cli -i wl0 status 2>/dev/null | sed -n 's/^wpa_state=//p')
  up_ssid=$(wpa_cli -i wl0 status 2>/dev/null | sed -n 's/^ssid=//p')
  if [ "$up_state" = "COMPLETED" ] && [ -n "$up_ssid" ]; then
    up_rssi=$(wl -i wl0 status 2>/dev/null | sed -n 's/.*RSSI: *\(-*[0-9]*\) dBm.*/\1/p' | head -n1)
    up_ch=$(wl -i wl0 status 2>/dev/null | sed -n 's/.*Primary channel: *\([0-9]*\).*/\1/p')
    util_pct=$(wl -i wl0 status 2>/dev/null | sed -n 's/.*QBSS Channel Utilization:.*(\([0-9]*\) %).*/\1/p')
    echo "  Uplink    : $up_ssid  (channel ${up_ch:-?}, ${up_rssi:-?} dBm)"
    if ping -c 1 -W 2 8.8.8.8 >/dev/null 2>&1; then
      echo "  Internet  : yes"
    else
      echo "  Internet  : no"
    fi
    if [ -n "$util_pct" ] && [ "$util_pct" -ge 50 ] 2>/dev/null; then
      echo "  NOTE      : the uplink's 2.4GHz channel is busy (${util_pct}% utilization)."
      echo "              This also affects the 2.4GHz AP, since it shares that channel."
    fi
  else
    echo "  Uplink    : not connected"
    echo "  Internet  : no"
  fi

  echo
  ap5_ssid=$(wl -i wl1 ssid 2>/dev/null | sed -n 's/^Current SSID: *"\(.*\)"/\1/p')
  ap5_ch=$(wl -i wl1 status 2>/dev/null | sed -n 's/.*Primary channel: *\([0-9]*\).*/\1/p')
  echo "  5GHz AP   : ${ap5_ssid:-(off)}  (channel ${ap5_ch:-?})"
  show_clients wl1 "5GHz"

  echo
  ap2_ssid=$(wl -i wl0.1 ssid 2>/dev/null | sed -n 's/^Current SSID: *"\(.*\)"/\1/p')
  echo "  2.4GHz AP : ${ap2_ssid:-(off)}  (shares the uplink's channel)"
  show_clients wl0.1 "2.4GHz"
}

teardown() {
  echo "Stopping the extender..."
  killall tcpsvd udhcpd udhcpc wpa_supplicant hostapd dnsmasq 2>/dev/null
  rm -rf /var/run/wpa_supplicant /var/wpa.conf
  ifconfig br0 down 2>/dev/null
  brctl delbr br0 2>/dev/null
  route del default 2>/dev/null
  ip addr flush dev wl0 2>/dev/null
  wl -i wl1 radio off 2>/dev/null
  wl -i wl0.1 bss down 2>/dev/null
  iptables -F 2>/dev/null
  iptables -t nat -F 2>/dev/null
  echo 0 > /proc/sys/net/ipv4/ip_forward 2>/dev/null
  rm -f "$SETUP_MARKER"
  watch_stop kill
  echo "Stopped."
}

delete_saved() {
  num=$1
  if [ ! -s "$PASS_FILE" ]; then
    echo "No saved networks to delete."
    return 1
  fi
  case "$num" in
    ''|*[!0-9]*)
      echo "Please give a number. Use 'sh $0 -h' for help."
      return 1
      ;;
  esac
  total=$(wc -l < "$PASS_FILE")
  if [ "$num" -lt 1 ] || [ "$num" -gt "$total" ]; then
    echo "No saved network number $num."
    return 1
  fi
  del_ssid=$(awk -F'|' -v n="$num" 'NR==n{print $1}' "$PASS_FILE")
  awk -v n="$num" 'NR!=n' "$PASS_FILE" > "${PASS_FILE}.tmp"
  mv "${PASS_FILE}.tmp" "$PASS_FILE"
  echo "Deleted \"$del_ssid\" from saved networks."
  return 0
}

# Reports whether a candidate LAN overlaps the uplink address $UP_IP/$UP_PFX.
subnet_busy() {
  if [ "$UP_PFX" -ge 24 ]; then
    case "$UP_IP." in "$1".*) return 0 ;; esac
  elif [ "$UP_PFX" -ge 16 ]; then
    pre=${1%.*}
    case "$UP_IP." in "$pre".*) return 0 ;; esac
  elif [ "$UP_PFX" -ge 8 ]; then
    pre=${1%%.*}
    case "$UP_IP." in "$pre".*) return 0 ;; esac
  else
    return 0
  fi
  return 1
}

# Echoes the first candidate subnet that does not overlap the uplink,
# walking 192.168.50 192.168.1 192.168.77 172.16.50 10.77.77.
# Echoes nothing and returns 1 when all five are busy.
pick_lan() {
  for cand in 192.168.50 192.168.1 192.168.77 172.16.50 10.77.77; do
    subnet_busy "$cand" || { printf '%s\n' "$cand"; return 0; }
  done
  return 1
}

# The uplink's channel; wl0.1 rides the same radio, so hostapd must use it,
# and 6 is only a last resort (no channel means hostapd cannot start).
uplink_channel() {
  _ch=$(wl -i wl0 status 2>/dev/null | sed -n 's/.*Primary channel: *\([0-9]*\).*/\1/p')
  printf '%s\n' "${_ch:-6}"
}

lock_acquire() {
  if [ -f "$SETUP_LOCK" ]; then
    oldpid=$(cat "$SETUP_LOCK" 2>/dev/null)
    case "$oldpid" in
      ''|*[!0-9]*) ;;
      $$) ;; # a finish rollback re-enters lock_acquire; never kill ourselves
      *)
        if kill -0 "$oldpid" 2>/dev/null; then
          kill "$oldpid" 2>/dev/null
          wait_n=0
          while [ "$wait_n" -lt 2 ] && kill -0 "$oldpid" 2>/dev/null; do
            sleep 1
            wait_n=$((wait_n + 1))
          done
        fi
        ;;
    esac
  fi
  printf '%s' "$$" > "$SETUP_LOCK"
  chmod 600 "$SETUP_LOCK"
}

write_setup_state() {
  _result=$1
  _lan=$2
  _reason=${3:-}
  printf 'result=%s\nlan=%s\nreason=%s\n' "$_result" "$_lan" "$_reason" > "$SETUP_STATE"
  chmod 600 "$SETUP_STATE"
}

setup_fail() {
  echo "ERROR: setup failed ($1)"
  write_setup_state failed "" "setup failed ($1)"
  return 1
}

setup_mode() {
  lock_acquire
  watch_stop setup

  killall tcpsvd udhcpd udhcpc wpa_supplicant hostapd dnsmasq 2>/dev/null
  rm -rf /var/run/wpa_supplicant

  wl -i wl0 down
  sleep 1
  wl radio on
  wl -i wl0 radio on
  wl -i wl0 country "$CC"
  wl -i wl0 apsta 1
  # No uplink means no channel to follow: pin one, or the virtual BSS cannot
  # beacon and hostapd dies with "Could not set channel for kernel driver".
  wl -i wl0 down
  wl -i wl0 chanspec 2g6/20 2>/dev/null || wl -i wl0 chanspec 6
  wl -i wl0 up
  sleep 1
  wl -i wl0 bss -C 1 up

  wl -i wl0.1 down
  wl -i wl0.1 ap 1
  if [ -n "$WPA_2G" ]; then
    # A saved WPA2 password means hostapd owns wl0.1: leave the interface down
    # and let hostapd set SSID, channel and security. Pre-configuring it here
    # makes hostapd die at COUNTRY_UPDATE ("Interface initialization failed").
    wl -i wl0.1 sgi 1 2>/dev/null
  else
    wl -i wl0.1 ssid "$SSID_2G"
    wl -i wl0.1 auth 0
    wl -i wl0.1 wpa_auth 0
    wl -i wl0.1 wsec 0
    wl -i wl0.1 closed 0
    wl -i wl0.1 up
    ifconfig wl0.1 up
    wl -i wl0.1 bss up 2>/dev/null
  fi


  wl -i wl1 radio off

  mkdir -p /var/run/wpa_supplicant
  printf '%s\n' 'ctrl_interface=/var/run/wpa_supplicant' > /var/wpa.conf
  wpa_supplicant -B -i wl0 -D nl80211 -c /var/wpa.conf >/dev/null 2>&1

  ifconfig br0 down 2>/dev/null
  brctl delbr br0 2>/dev/null

  brctl addbr br0 || { setup_fail "brctl addbr br0"; return 1; }
  brctl addif br0 wl0.1 || { setup_fail "brctl addif br0 wl0.1"; return 1; }
  ifconfig lan0 up 2>/dev/null
  ifconfig lan1 up 2>/dev/null
  ifconfig lan2 up 2>/dev/null
  ifconfig lan3 up 2>/dev/null
  brctl addif br0 lan0 2>/dev/null
  brctl addif br0 lan1 2>/dev/null
  brctl addif br0 lan2 2>/dev/null
  brctl addif br0 lan3 2>/dev/null
  ifconfig br0 192.168.50.1 netmask 255.255.255.0 up || { setup_fail "ifconfig br0 192.168.50.1 netmask 255.255.255.0 up"; return 1; }
  if [ -n "$WPA_2G" ]; then
    cat > /var/hostapd-wl0.1.conf <<HOSTAPD_EOF
interface=wl0.1
driver=nl80211
hw_mode=g
channel=6
ssid=$SSID_2G
wpa=2
wpa_pairwise=CCMP
rsn_pairwise=CCMP
wpa_passphrase=$WPA_2G
auth_algs=1
country_code=$CC
ctrl_interface=/var/run/hostapd
HOSTAPD_EOF
    setsid hostapd /var/hostapd-wl0.1.conf > /tmp/hostapd-wl0.1.log 2>&1 &
    sleep 2
  fi

  ap_status=$(wl -i wl0.1 status 2>/dev/null)
  case "$ap_status" in *'Not associated'*|'') setup_ok=0 ;; *) setup_ok=1 ;; esac
  [ "$setup_ok" = 1 ] || { setup_fail "wl0.1 not beaconing"; return 1; }

  printf 'start 192.168.50.100\nend 192.168.50.200\ninterface br0\nlease_file /tmp/udhcpd.leases\noption subnet 255.255.255.0\noption router 192.168.50.1\noption dns 1.1.1.1 8.8.8.8\n' > /tmp/udhcpd.conf
  touch /tmp/udhcpd.leases
  udhcpd /tmp/udhcpd.conf &
  sleep 1
  ps | grep -q '[u]dhcpd' || { setup_fail "udhcpd"; return 1; }

  printf 'wl0.1=on\nwl1=off\n' > "$AP_STATE"
  chmod 600 "$AP_STATE"

  sh "$TOOLS_DIR/web/start.sh" || { setup_fail "web/start.sh"; return 1; }

  printf '1' > "$SETUP_MARKER"
  write_setup_state waiting 192.168.50.1

  echo "Setup mode: join \"$SSID_2G\", open http://192.168.50.1/"
}

# ------------------------------------------------------------------ uplink watchdog (-w)

# Stops the watcher. Any run that owns the radios must not leave one behind.
watch_stop() {
  [ -f "$WATCH_PID" ] || return 0
  _wp=$(cat "$WATCH_PID" 2>/dev/null)
  case "$_wp" in ''|*[!0-9]*) ;; *) kill "$_wp" 2>/dev/null ;; esac
  rm -f "$WATCH_PID"
  log_event "watch stop reason=${1:-run}"
}

watch_start() {
  [ -z "${EXT_NO_WATCH:-}" ] || return 0
  WATCH_N=$(awk -F'|' -v s="$SSID" '$1 == s {print NR; exit}' "$PASS_FILE" 2>/dev/null)
  case "$WATCH_N" in ''|*[!0-9]*) return 0 ;; esac
  # Hold the SSID, not the line number: deleting another entry must not
  # silently point the watcher at a different network.
  nohup sh "$0" -w "$SSID" >/dev/null 2>&1 &
}

# The watchdog repairs exactly one failure: the uplink still reports COMPLETED
# but nothing gets through (dead path, stale lease, AP blackholing the client).
# A link that leaves COMPLETED is wpa_supplicant's job - it re-joins in seconds.
# A dead upstream behind a live gateway is not ours to fix.
# 0 = gateway answers, 1 = silent, 2 = no default route (the lease is gone).
watch_gateway() {
  _gw=$(ip route 2>/dev/null | sed -n 's/^default via \([0-9.]*\).*/\1/p' | head -n 1)
  [ -n "$_gw" ] || return 2
  ping -c 1 -W 2 "$_gw" >/dev/null 2>&1 && return 0
  return 1
}

# A healthy link is pinged once a minute. The first silence switches to a fast
# cadence, so a dead path is confirmed in seconds instead of minutes.
# The same loop is the sampler: every change of wpa_state is recorded, which is
# the only way a 2-10s drop becomes visible at all.
watch_mode() {
  case "$1" in
    '') echo "usage: sh $0 -w <ssid>"; return 1 ;;
  esac
  printf '%s' "$$" > "$WATCH_PID"
  chmod 600 "$WATCH_PID"
  _miss=0; _i=0
  _need=${EXT_WATCH_MISSES:-5}
  _tick=${EXT_WATCH_TICK:-5}
  _gw_every=${EXT_WATCH_INTERVAL:-60}
  _beacon_every=${EXT_WATCH_BEACON:-1800}
  _gw_acc=$_gw_every
  _beacon_acc=0
  _state=""; _min=""; _lines=0
  while :; do
    _i=$((_i + 1))
    _st=$(wpa_cli -i wl0 status 2>/dev/null | sed -n 's/^wpa_state=//p')
    _st=${_st:-none}
    if [ "$_st" != "$_state" ]; then
      _state=$_st
      # Rate limit: an out-of-range AP cycles SCANNING/ASSOCIATING for hours and
      # would eat the whole file. Past 20 state lines a minute, keep the up/down
      # transitions only; one line per tick at most either way.
      _mnow=$(date +%s 2>/dev/null)
      case "$_mnow" in ''|*[!0-9]*) _mnow=0 ;; esac
      _mnow=$((_mnow / 60))
      [ "$_mnow" = "$_min" ] || { _min=$_mnow; _lines=0; }
      _lines=$((_lines + 1))
      if [ "$_lines" -le 20 ]; then
        log_event "link state=$_st"
      else
        case "$_st" in
          COMPLETED) log_event "link up" ;;
          *) log_event "link down state=$_st" ;;
        esac
      fi
    fi
    _beacon_acc=$((_beacon_acc + _tick))
    if [ "$_beacon_acc" -ge "$_beacon_every" ]; then
      _beacon_acc=0
      log_event "alive state=$_st"
    fi
    _gw_acc=$((_gw_acc + _tick))
    if [ "$_st" = COMPLETED ]; then
      if [ "$_gw_acc" -ge "$_gw_every" ] || [ "$_miss" -gt 0 ]; then
        _gw_acc=0
        watch_gateway
        case $? in
          0) _miss=0 ;;
          2) _miss=$_need ;;
          *) _miss=$((_miss + 1)) ;;
        esac
        if [ "$_miss" -ge "$_need" ]; then
          _n=$(awk -F'|' -v s="$1" '$1 == s {print NR; exit}' "$PASS_FILE" 2>/dev/null)
          case "$_n" in ''|*[!0-9]*) return 0 ;; esac
          log_event "watch rebuild ssid=$1"
          nohup sh "${EXT_WATCH_REPAIR:-$0}" -r "$_n" >/dev/null 2>&1 &
          return 0
        fi
      fi
    else
      _miss=0
      _gw_acc=$_gw_every
    fi
    [ -n "${EXT_WATCH_ITER:-}" ] && [ "$_i" -ge "$EXT_WATCH_ITER" ] && return 0
    sleep "$_tick"
  done
}

# Test seam: source this file with EXT_FUNCS_ONLY=1 to load only the helpers.
[ "${EXT_FUNCS_ONLY:-0}" = 1 ] && return 0 2>/dev/null || true

# ------------------------------------------------------------------ early exits: these never touch cleanup/radios

if [ "$MODE" = status ]; then
  status_report
  exit 0
fi

if [ "$MODE" = kill ]; then
  teardown
  exit 0
fi

if [ "$MODE" = delete ]; then
  delete_saved "$RNUM"
  exit $?
fi

if [ "$MODE" = setup ]; then
  setup_mode || exit 1
  exit 0
fi

if [ "$MODE" = watch ]; then
  watch_mode "$WN"
  exit $?
fi

# ------------------------------------------------------------------ everything below is the scan / reconnect / connect flow

# Any run other than -u or --finish leaves setup mode: the dashboard keys its
# banner off the marker, and --finish owns it until it succeeds or rolls back.
# A manual run also takes over from the watcher, so it can never race it.
watch_stop run
[ "$MODE" = finish ] || rm -f "$SETUP_MARKER"

case "$MODE" in
  reconnect_num) _run_mode=num ;;
  finish)        _run_mode=finish ;;
  *)             _run_mode=flow ;;
esac
log_event "run mode=$_run_mode"

dmesg -n 1

# Stop the running station and wait for it to release the radio. A fixed 1s
# sleep is not enough when the old process is slow to die, and the start that
# loses that race fails silently, costing the whole join timeout.
wpa_stop() {
  killall wpa_supplicant 2>/dev/null
  _t=0
  while [ "$_t" -lt 5 ]; do
    ps 2>/dev/null | grep -q '[w]pa_supplicant' || break
    sleep 1
    _t=$((_t + 1))
  done
  rm -rf /var/run/wpa_supplicant
  mkdir -p /var/run/wpa_supplicant
}

# Start it once; if it fails to come up (stale control socket), clear and retry.
wpa_start() {
  wpa_supplicant -B -i wl0 -D nl80211 -c "$1" >/dev/null 2>&1 && return 0
  sleep 1
  rm -rf /var/run/wpa_supplicant
  mkdir -p /var/run/wpa_supplicant
  wpa_supplicant -B -i wl0 -D nl80211 -c "$1" >/dev/null 2>&1
}

start_scanner() {
  wpa_stop
  echo 'ctrl_interface=/var/run/wpa_supplicant' > /var/wpa.conf
  wpa_start /var/wpa.conf
  sleep 2
}

scan_networks() {
  echo "Scanning airwaves..."
  wpa_cli -i wl0 scan >/dev/null 2>&1
  old=-1
  t=0
  while [ $t -lt 12 ]; do
    sleep 2
    t=$((t + 2))
    n=$(wpa_cli -i wl0 scan_results 2>/dev/null | wc -l)
    [ "$n" -eq "$old" ] && break
    old=$n
  done
  wpa_cli -i wl0 scan_results 2>/dev/null | awk -F"$TAB" '
    NR > 1 && $5 != "" {
      f = $4
      if (f ~ /EAP|WEP/ || $5 ~ /\\/) c = "NO"
      else if (f ~ /PSK/) c = "PSK"
      else if (f ~ /SAE|WPA|RSN/) c = "NO"
      else c = "OPEN"
      if (!($5 in best) || $3 + 0 > best[$5] + 0) {
        best[$5] = $3; fr[$5] = $2; cl[$5] = c
      }
    }
    END { for (s in best) printf "%d\t%d\t%s\t%s\n", best[s], fr[s], cl[s], s }
  ' > /tmp/n0
  sort -t "$TAB" -k1,1nr /tmp/n0 > /tmp/n1
  { awk -F"$TAB" '$3 != "NO"' /tmp/n1; awk -F"$TAB" '$3 == "NO"' /tmp/n1; } > /tmp/nets
}

pick_network() {
  scan_networks
  echo
  if [ -s /tmp/nets ]; then
    echo "WiFi networks found, strongest first:"
    awk -F"$TAB" '{
      sec = ($3 == "NO") ? "unsupported" : ($3 == "OPEN") ? "open" : "password"
      printf "%3d)  %-30s  %4d dBm   %s\n", NR, $4, $1, sec
    }' /tmp/nets
  else
    echo "No WiFi networks found. Check that the network is on and in range."
  fi
  echo
  echo "Type a number to choose, r = scan again, m = type a name, q = quit"
  printf "Choice: "
  read -r ans
  case "$ans" in
    q|Q) echo "Bye."; exit 0 ;;
    m|M)
      printf "Network name: "
      read -r SSID
      [ -n "$SSID" ] || return 1
      SEC=PSK
      printf "Is it an open network, with no password? (y/N): "
      read -r o
      case "$o" in y|Y) SEC=OPEN ;; esac
      return 0 ;;
    ''|*[!0-9]*) return 1 ;;
  esac
  line=$(sed -n "${ans}p" /tmp/nets)
  if [ -z "$line" ]; then
    echo "There is no number $ans in the list."
    return 1
  fi
  SEC=$(printf '%s\n' "$line" | cut -f3)
  SSID=$(printf '%s\n' "$line" | cut -f4-)
  if [ "$SEC" = NO ]; then
    echo "\"$SSID\" cannot be used (WPA3-only, WEP, or enterprise)."
    return 1
  fi
  return 0
}

find_saved() {
  awk -F'|' -v s="$SSID" '$1 == s { print; exit }' "$PASS_FILE" 2>/dev/null
}

check_saved_pass() {
  USE_SAVED=0
  saved_line=$(find_saved)
  [ -n "$saved_line" ] || return
  saved_sec=$(printf '%s\n' "$saved_line" | cut -d'|' -f2)
  saved_pass=$(printf '%s\n' "$saved_line" | cut -d'|' -f3)
  [ "$saved_sec" = "PSK" ] || return
  printf 'A saved password for "%s" was found. Use it? (Y/n): ' "$SSID"
  read -r ans
  case "$ans" in
    n|N) USE_SAVED=0 ;;
    *) PASS="$saved_pass"; USE_SAVED=1 ;;
  esac
}

save_credential() {
  [ -n "$SSID" ] || return
  awk -F'|' -v s="$SSID" '$1 != s' "$PASS_FILE" > "${PASS_FILE}.tmp" 2>/dev/null
  mv "${PASS_FILE}.tmp" "$PASS_FILE" 2>/dev/null
  printf '%s|%s|%s\n' "$SSID" "$SEC" "$PASS" >> "$PASS_FILE"
}

ask_password() {
  while true; do
    printf 'Password for "%s" (typing is hidden): ' "$SSID"
    stty -echo
    IFS= read -r PASS
    stty echo
    echo
    [ ${#PASS} -ge 8 ] && [ ${#PASS} -le 63 ] && return 0
    echo "  A WiFi password has 8 to 63 characters."
  done
}

connect_wifi() {
  wpa_stop
  # Convert SSID to hex for wpa_supplicant (xxd may not exist on all routers)
  if command -v xxd >/dev/null 2>&1; then
    HEX=$(printf '%s' "$SSID" | xxd -p | tr -d '\n')
  elif command -v od >/dev/null 2>&1; then
    HEX=$(printf '%s' "$SSID" | od -An -tx1 | tr -d ' \n')
  else
    HEX=""
  fi
  {
    echo 'ctrl_interface=/var/run/wpa_supplicant'
    echo 'network={'
    if [ -n "$HEX" ]; then
      echo "  ssid=$HEX"
    else
      echo "  ssid=\"$SSID\""
    fi
    echo '  scan_ssid=1'
    echo '  proto=RSN'
    echo '  pairwise=CCMP TKIP'
    echo '  group=CCMP TKIP'
    if [ "$SEC" = OPEN ]; then
      echo '  key_mgmt=NONE'
    else
      echo '  key_mgmt=WPA-PSK'
      printf '  psk="%s"\n' "$PASS"
    fi
    echo '}'
  } > /var/wpa.conf
  # Apply saved MAC to wl0 before connecting
  if [ -n "$MAC_0G" ]; then
    wl -i wl0 down 2>/dev/null
    sleep 1
    wl -i wl0 cur_etheraddr "$MAC_0G" >/dev/null 2>&1
    wl -i wl0 up 2>/dev/null
    sleep 1
  fi
  wpa_start /var/wpa.conf
  saw=0
  t=0
  while [ $t -lt 25 ]; do
    sleep 1
    t=$((t + 1))
    st=$(wpa_cli -i wl0 status 2>/dev/null | sed -n 's/^wpa_state=//p')
    case "$st" in
      COMPLETED) rm -f /var/wpa.conf; log_event "joined ssid=$SSID sec=$SEC"; return 0 ;;
      ASSOCIATED|4WAY_HANDSHAKE|GROUP_HANDSHAKE) saw=1 ;;
      DISCONNECTED|INACTIVE) [ $saw = 1 ] && { rm -f /var/wpa.conf; return 2; } ;;
    esac
  done
  rm -f /var/wpa.conf
  [ $saw = 1 ] && return 2
  return 1
}

join_network() {
  n=0
  USE_SAVED=0
  [ "$SEC" = PSK ] && check_saved_pass
  while [ $n -lt 3 ]; do
    n=$((n + 1))
    if [ "$SEC" = PSK ]; then
      if [ "$USE_SAVED" = 1 ] && [ $n -eq 1 ]; then
        :
      else
        ask_password
      fi
    fi
    echo "Connecting to \"$SSID\"..."
    connect_wifi
    r=$?
    if [ $r = 0 ]; then
      save_credential
      PASS=""
      return 0
    fi
    PASS=""
    if [ $r = 2 ]; then
      echo "  Wrong password for \"$SSID\"."
      USE_SAVED=0
      [ "$SEC" = PSK ] && [ $n -lt 3 ] && { echo "  Try again ($n of 3)."; continue; }
    fi
    echo "  No answer from \"$SSID\". It may be too far away, too weak,"
    echo "  or it blocks new devices (for example a MAC filter)."
    return 1
  done
  echo "  Three wrong passwords. Going back to the list."
  return 1
}

# Resolve saved network index and join it, at most <attempts> times total.
join_saved() {
  _choice=$1
  _attempts=$2
  _n=1
  SSID=""
  SEC=""
  PASS=""
  while IFS='|' read -r s_ssid s_sec s_pass; do
    [ -n "$s_ssid" ] || continue
    if [ "$_n" -eq "$_choice" ]; then
      SSID="$s_ssid"
      SEC="$s_sec"
      PASS="$s_pass"
      break
    fi
    _n=$((_n + 1))
  done < "$PASS_FILE"
  if [ -z "$SSID" ]; then
    JOIN_REASON="no saved network $_choice"
    return 1
  fi
  _n=1
  while [ "$_n" -le "$_attempts" ]; do
    echo "Connecting to \"$SSID\"..."
    connect_wifi
    _rc=$?
    PASS=""
    if [ "$_rc" -eq 0 ]; then
      JOIN_REASON=""
      return 0
    fi
    if [ "$_rc" -eq 2 ]; then
      JOIN_REASON="wrong password"
    else
      JOIN_REASON="no answer"
    fi
    _n=$((_n + 1))
  done
  return 1
}

# A finish run failed: rebuild setup mode and publish the reason before exiting.
# $1 = reason for the state file; $2 = message to print (defaults to the reason).
finish_fail() {
  FF_REASON=$1
  FF_MESSAGE=${2:-$1}
  log_event "fallback reason=$FF_REASON"
  setup_mode || printf '1' > "$SETUP_MARKER"
  write_setup_state failed "" "$FF_REASON"
  printf '%s\n' "$FF_MESSAGE"
  exit 1
}

get_address() {
  cat > /var/dhcp.script <<'DHCP_EOF'
#!/bin/sh
case "$1" in
bound|renew)
  ifconfig $interface $ip netmask $subnet
  route del default 2>/dev/null
  route add default gw ${router%% *} dev $interface
  : > /var/resolv.conf
  for d in $dns; do echo "nameserver $d" >> /var/resolv.conf; done ;;
esac
DHCP_EOF
  chmod +x /var/dhcp.script
  udhcpc -i wl0 -s /var/dhcp.script -t 5 -T 3 -n >/dev/null 2>&1
}

if [ "$MODE" = finish ]; then
  lock_acquire
fi

echo "== 1/6  Cleaning up"
killall tcpsvd udhcpd udhcpc wpa_supplicant hostapd dnsmasq 2>/dev/null
rm -rf /var/run/wpa_supplicant /var/wpa.conf
ifconfig br0 down 2>/dev/null
brctl delbr br0 2>/dev/null
route del default 2>/dev/null
ip addr flush dev wl0 2>/dev/null

K=/lib/modules/4.1.52/kernel/net
for m in netfilter/nf_conntrack ipv4/netfilter/nf_defrag_ipv4 \
  ipv4/netfilter/nf_conntrack_ipv4 netfilter/nf_nat ipv4/netfilter/nf_nat_ipv4 \
  ipv4/netfilter/nf_nat_masquerade_ipv4 ipv4/netfilter/ip_tables \
  ipv4/netfilter/iptable_filter ipv4/netfilter/iptable_nat \
  ipv4/netfilter/ipt_MASQUERADE netfilter/xt_state netfilter/xt_conntrack; do
  insmod $K/$m.ko 2>/dev/null
done
iptables -F
iptables -t nat -F
if ! iptables -t nat -L >/dev/null 2>&1; then
  if [ "$MODE" = finish ]; then
    finish_fail "firewall tables unavailable"
  fi
  echo "ERROR: the firewall tables are not available, so sharing cannot work."
  echo "       Run: lsmod | grep -E 'nat|ip_tables'   and check dmesg."
  exit 1
fi
wl -i wl0 country $CC 2>/dev/null

echo

if [ "$MODE" = reconnect_list ] || [ "$MODE" = reconnect_num ] || [ "$MODE" = finish ]; then
    echo "== 2/6  Loading saved networks..."
    if [ ! -s "$PASS_FILE" ]; then
        if [ "$MODE" = finish ]; then
          finish_fail "no saved network $RNUM"
        fi
        if [ "$MODE" = reconnect_num ]; then
          finish_fail "Reconnect failed: no saved networks"
        fi
        echo "Error: no saved networks yet in $PASS_FILE."
        echo "Run 'sh $0' (no -r) to scan and connect, which saves it for next time."
        exit 1
    fi

    echo
    echo "Saved WiFi networks:"
    i=1
    while IFS='|' read -r s_ssid s_sec s_pass; do
        [ -n "$s_ssid" ] || continue
        if [ "$s_sec" = "OPEN" ]; then
            printf "  %2d) %-30s (open network)\n" "$i" "$s_ssid"
        else
            printf "  %2d) %-30s password: %s\n" "$i" "$s_ssid" "$s_pass"
        fi
        i=$((i + 1))
    done < "$PASS_FILE"
    echo

    if [ "$MODE" = reconnect_num ] || [ "$MODE" = finish ]; then
        case "$RNUM" in
          ''|*[!0-9]*)
            if [ "$MODE" = finish ]; then
              finish_fail "no saved network $RNUM"
            fi
            if [ "$MODE" = reconnect_num ]; then
              finish_fail "Reconnect failed: bad network number"
            fi
            echo "Please give a number after -r, for example: sh $0 -r 2"
            exit 1
            ;;
        esac
        choice="$RNUM"
        if [ "$MODE" = finish ]; then
          echo "Finishing setup with saved network $choice..."
        else
          echo "Reconnecting directly to saved network $choice..."
        fi
    else
        printf "Choose a number to reconnect: "
        read -r choice
    fi

    start_scanner
    if [ "$MODE" = finish ]; then
        join_saved "$choice" 2
        rc=$?
        if [ "$rc" -ne 0 ]; then
            finish_fail "$JOIN_REASON"
        fi
    else
        # Three joins, not one: a far uplink routinely misses the first.
        join_saved "$choice" 3
        rc=$?
        if [ "$rc" -ne 0 ]; then
            if [ "$JOIN_REASON" = "no saved network $choice" ]; then
                echo "No saved network number $choice."
            else
                echo "ERROR: failed to connect to saved network \"$SSID\"."
                echo
                echo "Next steps:"
                echo "  Run 'sh $0' to scan and pick a network (new or saved)."
                echo "  If the password changed, pick \"$SSID\" from that list and"
                echo "  choose to enter a new password when asked."
            fi
            # -r has no rollback of its own: leave a setup AP instead of nothing.
            if [ "$MODE" = reconnect_num ]; then
              finish_fail "Reconnect failed: $JOIN_REASON"
            fi
            exit 1
        fi
    fi
    echo "  Connected successfully. Asking for an address..."
    get_address
    # A lost DHCP reply is common on a weak link; one more round beats
    # dropping the whole node back to setup mode.
    if [ -z "$(ip -4 addr show wl0 2>/dev/null | awk '/inet /{print $2}')" ]; then
      echo "  No address yet, asking again..."
      sleep 2
      get_address
    fi

else
    echo "== 2/6  Choose the WiFi to extend"
    while true; do
      start_scanner
      pick_network || continue
      join_network || continue
      echo "  Connected to \"$SSID\". Asking for an address..."
      get_address && break
      echo "  ERROR: connected, but the network gave no address (DHCP)."
    done
fi

A=$(ip -4 addr show wl0 | awk '/inet /{print $2}')
UP_IP=${A%/*}
UP_PFX=${A#*/}
echo "  Address on the uplink: $UP_IP/$UP_PFX"

if [ "$MODE" = finish ] && [ -z "$A" ]; then
  finish_fail "no dhcp address"
fi
if [ "$MODE" = reconnect_num ] && [ -z "$A" ]; then
  finish_fail "Reconnect failed: no DHCP address"
fi

echo
echo "== 3/6  Checking the connection"
INTERNET=yes
GW=$(ip route | sed -n 's/^default via \([0-9.]*\).*/\1/p' | head -n 1)
if [ -z "$GW" ]; then
  echo "  WARNING: no gateway was given."
  INTERNET=no
elif ! ping -c 2 "$GW" >/dev/null 2>&1; then
  echo "  WARNING: gateway $GW does not answer."
  INTERNET=no
elif ! ping -c 2 8.8.8.8 >/dev/null 2>&1; then
  echo "  WARNING: no reply from the internet."
  INTERNET=no
else
  echo "  OK: gateway and internet work."
fi

LAN=$(pick_lan)
if [ -z "$LAN" ]; then
  if [ "$MODE" = finish ]; then
    finish_fail "no free subnet" "ERROR: could not find a free subnet for the extender."
  fi
  if [ "$MODE" = reconnect_num ]; then
    finish_fail "Reconnect failed: no free subnet" "ERROR: could not find a free subnet for the extender."
  fi
  echo "ERROR: could not find a free subnet for the extender."
  exit 1
fi
echo "  The extender will use $LAN.0/24."
log_event "lan=$LAN.0/24"

echo
echo "== 4/6  WiFi names and channel selection"
echo "  5 GHz WiFi name   : $SSID_5G"
echo "  2.4 GHz WiFi name : $SSID_2G"

util_pct=$(wl -i wl0 status 2>/dev/null | sed -n 's/.*QBSS Channel Utilization:.*(\([0-9]*\) %).*/\1/p')
if [ -n "$util_pct" ] && [ "$util_pct" -ge 50 ] 2>/dev/null; then
  echo "  NOTE: the uplink's 2.4GHz channel is busy (${util_pct}% utilization)."
  echo "        The 2.4GHz AP shares that channel and can't pick a quieter one"
  echo "        on its own, since it's locked to whatever channel the uplink uses."
fi

echo "  Scanning 5 GHz neighbours for a quiet channel..."
wl -i wl1 down
wl -i wl1 ap 0
wl -i wl1 up
wl -i wl1 scan
sleep 8
CH=$(wl -i wl1 scanresults | awk '
  /RSSI:/ && /Channel:/ {
    for (i = 1; i <= NF; i++) {
      if ($i == "RSSI:") r = $(i + 1)
      if ($i == "Channel:") c = $(i + 1)
    }
    sub(/[^0-9].*/, "", c); c += 0
    p = exp(r / 10 * log(10))
    if (c >= 36 && c <= 48) a += p
    else if (c >= 149 && c <= 161) b += p
  }
  END { if (b < a) print 149; else print 36 }')
[ -n "$CH" ] || CH=36
echo "  Chosen 5G channel: $CH (80 MHz)"

echo
echo "== 5/6  Starting the wireless APs"
if [ "$AP_5G_ON" = "1" ]; then
  wl -i wl1 down
  # Apply saved MAC to wl1 before bringing up
  if [ -n "$MAC_5G" ]; then
    wl -i wl1 cur_etheraddr "$MAC_5G" >/dev/null 2>&1
  fi
  wl -i wl1 country $CC
  wl -i wl1 mpc 0
  wl -i wl1 apsta 0
  wl -i wl1 ap 1
  wl -i wl1 bss 1
  wl -i wl1 auth 0
  wl -i wl1 wsec 0
  wl -i wl1 chanspec 5g$CH/80 || wl -i wl1 chanspec 5g36/80
  wl -i wl1 sgi 1 2>/dev/null
  wl -i wl1 closed 0
  wl -i wl1 up
  wl -i wl1 ssid "$SSID_5G"
  wl -i wl1 radio on
else
  echo "  5 GHz AP (wl1): off by default. Turn on in Internet tab."
  wl -i wl1 radio off 2>/dev/null
fi

wl -i wl0 bss -C 1 up
ifconfig wl0.1 up
if [ "$AP_2G_ON" = "1" ]; then
  wl -i wl0.1 down 2>/dev/null
  # Apply saved MAC to wl0.1 before bringing up
  if [ -n "$MAC_2G" ]; then
    wl -i wl0.1 cur_etheraddr "$MAC_2G" >/dev/null 2>&1
  fi
  wl -i wl0.1 ap 1
  wl -i wl0.1 ssid "$SSID_2G"
  if [ -n "$WPA_2G" ]; then
    # WPA2-PSK (AES/CCMP) handled by hostapd; skip wl open-mode config
    wl -i wl0.1 sgi 1 2>/dev/null
    wl -i wl0.1 up
  else
    wl -i wl0.1 auth 0
    wl -i wl0.1 wpa_auth 0
    wl -i wl0.1 wsec 0
    wl -i wl0.1 sgi 1 2>/dev/null
    wl -i wl0.1 up
  fi
else
  wl -i wl0.1 down 2>/dev/null
  echo "  2.4GHz AP (wl0.1): off."
fi

brctl addbr br0 || {
  if [ "$MODE" = finish ]; then finish_fail "brctl addbr br0"; fi
  echo "ERROR: brctl addbr br0 failed."
  exit 1
}
ifconfig wl1 up
brctl addif br0 wl1 || {
  if [ "$MODE" = finish ]; then finish_fail "brctl addif br0 wl1"; fi
  echo "ERROR: brctl addif br0 wl1 failed."
  exit 1
}
ifconfig wl0.1 up
brctl addif br0 wl0.1 || {
  if [ "$MODE" = finish ]; then finish_fail "brctl addif br0 wl0.1"; fi
  echo "ERROR: brctl addif br0 wl0.1 failed."
  exit 1
}
ifconfig lan0 up 2>/dev/null
ifconfig lan1 up 2>/dev/null
ifconfig lan2 up 2>/dev/null
ifconfig lan3 up 2>/dev/null
brctl addif br0 lan0 2>/dev/null
brctl addif br0 lan1 2>/dev/null
brctl addif br0 lan2 2>/dev/null
brctl addif br0 lan3 2>/dev/null
ifconfig br0 $LAN.1 netmask 255.255.255.0 up || {
  if [ "$MODE" = finish ]; then finish_fail "ifconfig br0 $LAN.1 netmask 255.255.255.0 up"; fi
  echo "ERROR: could not address br0 at $LAN.1."
  exit 1
}
printf 'start %s.100\nend %s.200\ninterface br0\nlease_file /tmp/udhcpd.leases\noption subnet 255.255.255.0\noption router %s.1\noption dns 1.1.1.1 8.8.8.8\n' "$LAN" "$LAN" "$LAN" > /tmp/udhcpd.conf
touch /tmp/udhcpd.leases
udhcpd /tmp/udhcpd.conf
if ! ps | grep -q '[u]dhcpd'; then
  if [ "$MODE" = finish ]; then
    finish_fail "udhcpd did not start" "ERROR: the address server (udhcpd) did not start. Devices cannot join."
  fi
  echo "ERROR: the address server (udhcpd) did not start. Devices cannot join."
  exit 1
fi

# Start hostapd with WPA2 on wl0.1 if a password is configured
if [ -n "$WPA_2G" ]; then
  cat > /var/hostapd-wl0.1.conf <<HOSTAPD_EOF
interface=wl0.1
driver=nl80211
hw_mode=g
channel=$(uplink_channel)
ssid=$SSID_2G
wpa=2
wpa_pairwise=CCMP
rsn_pairwise=CCMP
wpa_passphrase=$WPA_2G
auth_algs=1
country_code=$CC
ctrl_interface=/var/run/hostapd
HOSTAPD_EOF
  setsid hostapd /var/hostapd-wl0.1.conf > /tmp/hostapd-wl0.1.log 2>&1 &
  sleep 1
  if ! ps | grep -q '[h]ostapd'; then
    echo "WARNING: hostapd failed to start on wl0.1; 2.4GHz AP may be open. Check /tmp/hostapd-wl0.1.log"
  fi
fi

echo
echo "== 6/6  Sharing the internet"
iptables -F
iptables -t nat -F
echo 1 > /proc/sys/net/ipv4/ip_forward
iptables -t nat -A POSTROUTING -o wl0 -j MASQUERADE
iptables -A FORWARD -i br0 -o wl0 -j ACCEPT
iptables -A FORWARD -i wl0 -o br0 -m state --state RELATED,ESTABLISHED -j ACCEPT

SHOWCH=$(wl -i wl1 status | sed -n 's/.*Primary channel: *\([0-9]*\).*/\1/p')

if [ "$MODE" = finish ]; then
  # httpd is bound to the old br0 address; rebind it after a LAN move.
  sh "$TOOLS_DIR/web/start.sh" || finish_fail "web/start.sh" "ERROR: could not restart the page on $LAN.1."
  write_setup_state ok "$LAN.1" "$JOIN_REASON"
  rm -f "$SETUP_MARKER"
elif [ "$MODE" = reconnect_num ]; then
  # Same rebind: a -r onto a different subnet moves br0 out from under httpd.
  sh "$TOOLS_DIR/web/start.sh" || echo "WARNING: could not restart the page on $LAN.1."
fi

# Watch the uplink from here on; it rebuilds once if the connection returns.
watch_start

log_event "ready ip=$UP_IP gw=${GW:-none} lan=$LAN.0/24 inet=$INTERNET"

echo
echo "================================================"
echo " READY"
echo "  Extending : $SSID  (uplink address $UP_IP)"
echo "  5 GHz WiFi: $SSID_5G  (channel ${SHOWCH:-$CH}, SGI enabled)"
echo "  2.4G WiFi : $SSID_2G  (virtual wl0.1, SGI enabled)"
echo "  Addresses : $LAN.100 to $LAN.200, router $LAN.1"
echo "  Internet  : $INTERNET"
if [ -n "$WPA_2G" ]; then
  wpa2g_status="secured (WPA2)"
else
  wpa2g_status="open"
fi
if [ "$AP_5G_ON" = "1" ]; then
  wpa5g_status="open"
else
  wpa5g_status="off"
fi
echo "  WARNING: 2.4GHz AP ($SSID_2G) is $wpa2g_status. 5GHz AP ($SSID_5G) is $wpa5g_status."
echo "================================================"
