# Extender for FiberHome HG6145D2

Turn a locked-down FiberHome ONT into a dual-band Wi-Fi extender, plus an ESP32
UART bridge that breaks the router's boot and serves a terminal on a phone.

Everything runs on what the firmware already ships: BusyBox `sh`, `wl`,
`wpa_supplicant`, `udhcpc`, `udhcpd`, `brctl`, `iptables`. No packages, no build
step, no external assets.

| Dashboard (desktop) | Dashboard (phone) | ESP32 console (phone) |
|---|---|---|
| ![Dashboard on desktop](screenshots/dashboard-desktop.png) | ![Dashboard on a phone](screenshots/dashboard-phone.png) | ![ESP32 console on a phone](screenshots/console-phone.png) |

## Why this exists

The HG6145D2 boots straight into the ISP firmware and does not hand out a shell.
An ESP32 sitting on the UART holds the boot loader for 60 seconds, collects a
prompt, and asks the router-side script for setup mode. From then on the router
is a normal extender: it joins an upstream Wi-Fi and rebroadcasts it on 2.4 GHz
and 5 GHz with its own NAT and DHCP.

```
        Uplink Wi-Fi
             |
       wl0 (client) | udhcpc
             |
     FiberHome HG6145D2
   iptables NAT + br0 + udhcpd
       /                   \
 wl0.1 "Ext"          wl1 "Ext5G"
 2.4 GHz, uplink ch    5 GHz
             ^
             | UART 115200 8N1
       ESP32 bridge
       (breaks boot, web terminal)
```

## Router side

`extender.sh` is one BusyBox-`sh` file. It sets up the radios, the bridge, DHCP
and NAT, and keeps them correct afterwards.

- **Uplink management** — scan, connect, save credentials, list/delete saved
  networks, retry with a bounded number of joins and DHCP rounds.
- **Dual-band APs** — `wl0.1` on the uplink channel, `wl1` independently tuned by
  `acs`. Country code is `AU`: channels 1–13 and the high-power table. (`US` hid
  a channel-13 uplink completely.)
- **Setup mode** (`-u`) — APs and page up with no uplink, so an uplink can be
  chosen from a phone. The page hands control back once one is picked.
- **Uplink watchdog** (`-w <ssid>`) — repairs exactly one failure: the link still
  says `wpa_state=COMPLETED` but the default gateway stops answering. Healthy →
  check every 60 s; one miss → recheck in 5 s; five misses → one rebuild.
  A link that leaves `COMPLETED` is left to `wpa_supplicant`.
- **Persistent log** — `/fhconf/mytools/ext.log`, append-only, rotated at 64 KB.
  `up=` comes from `/proc/uptime` because the router has no RTC.
- **Web page** — status, clients, uplink scan/connect, SSID/password/hostname/MAC,
  AP on/off, reachable only on the LAN bridge.

The web UI is plain HTML and BusyBox CGIs: no framework, no build. Sessions are a
300-second hard cap from login, one live session at a time; a second device is
refused.

## ESP32 bridge

`esp32/main.cpp` is an ESP32 firmware with an embedded phone-sized page.

- **Boot break** — on power-on it makes one precheck (three newlines, one Ctrl+C).
  A shell that answers is left alone. Otherwise it sends Ctrl+C for the full 60 s,
  probes for a prompt, silences kernel messages with `dmesg -n 1`, and runs
  `extender.sh -u`.
- **Prompt detection** — any short line (≤ 48 chars) ending in `#`, after ANSI
  escapes are stripped. That covers `#`, `~ #`, `/#`, `root@host:/#` without
  matching boot comments like `# starting httpd`.
- **Terminal page** — WebSocket console, command presets generated from one
  firmware table, a 500-line scrollback, and a font size that follows the screen.

Wiring: router UART TX → GPIO 26, router UART RX → GPIO 25, common ground,
115200 8N1. The ESP32 raises `ESP32_Router_Bridge` and serves the console at
`http://router-bridge.local`. The AP password is set by `AP_PASS` in
`esp32/main.cpp` — change it before flashing for real use.

## Layout

| Path | What it is |
|---|---|
| `extender.sh` | Router engine: radios, bridge, DHCP/NAT, watchdog, log |
| `web/start.sh` | Starts BusyBox `httpd` and stores the page login hash |
| `web/www/` | Page and CGIs |
| `web/tests/` | Host tests, 12 suites, PC only |
| `esp32/main.cpp` | Firmware, boot-break state machine, embedded page |
| `esp32/console_logic.h` | Prompt/login predicates, kept pure for testing |
| `esp32/tests/` | Host tests for those predicates, 40 checks |

## Tests

Nothing in the test folders is deployed to the router. The web suites shim the
router commands and use a temporary log; the ESP32 suite compiles the predicates
on the host.

```sh
sh web/tests/run-all.sh        # 12 suites
sh esp32/tests/run-tests.sh    # 40 checks, needs g++
```

Optional browser check (needs Playwright + Chromium):

```sh
python3 web/tests/browser/setup_banner.py
```

## Running it on a router

This is a showcase project, but it does run. Prerequisites: root on the ONT, a
writable `/fhconf`, and the BusyBox tools listed above. Getting the root shell is
the part the ESP32 handles; other units may differ.

```sh
# On the router
mkdir -p /fhconf/mytools
# extender.sh -> /fhconf/mytools/extender.sh
# web/        -> /fhconf/mytools/web/

sh /fhconf/mytools/extender.sh        # scan, pick the uplink, enter its password
sh /fhconf/mytools/web/start.sh       # first run asks for the page password
```

Open `http://192.168.50.1/` and sign in as `admin`. For a headless start:

```sh
sh /fhconf/mytools/extender.sh -u     # APs + page, no uplink
```

For the ESP32, copy `esp32/main.cpp` and `esp32/console_logic.h` into a
PlatformIO `src/` directory, build, and flash. Wire the UART as above.

## Known limits

- The watchdog's rebuild path is implemented and logged, but it has not yet been
  triggered by a real gateway outage on this hardware.
- The page is plain HTTP and the APs are open by default; this is a home tool,
  not a hardened appliance.
- `wl0` cannot take a custom MAC — the uplink rejects it at Layer 2.
- The screenshots are rendered from the project's own page code with demo data,
  not photographed from the router.

## License

MIT. See [LICENSE](LICENSE).
