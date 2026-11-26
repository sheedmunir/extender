#include <Arduino.h>
#include <WiFi.h>
#include <ESPmDNS.h>
#include <AsyncTCP.h>
#include <ESPAsyncWebServer.h>
#include <ctype.h>

#include "console_logic.h"

// ---------- Config ----------
const char* AP_SSID = "ESP32_Router_Bridge";
const char* AP_PASS = "esp32terminal";
const unsigned long SPAM_DURATION_MS = 60000;
const unsigned long SPAM_INTERVAL_MS = 10;
const unsigned long PROBE_INTERVAL_MS = 500;
const int PRE_PROBES = 3;
const int PROBE_TRIES = 10;
const unsigned long SEND_GAP_MS = 300;
const unsigned long SETUP_WAIT_MS = 60000;

HardwareSerial RouterSerial(2);
AsyncWebServer server(80);
AsyncWebSocket ws("/ws");

// ---------- Preset commands (one table: page and firmware cannot drift) ----------
struct CmdBtn {
  const char* label;
  const char* cmd;
  bool danger;
};

const CmdBtn CMDS[] = {
    {"Setup", "sh /fhconf/mytools/extender.sh -u", false},
    {"Status", "sh /fhconf/mytools/extender.sh -s", false},
    {"Log tail", "tail -n 20 /fhconf/mytools/ext.log", false},
    {"Teardown", "sh /fhconf/mytools/extender.sh -k", true},
};
const size_t CMD_COUNT = sizeof(CMDS) / sizeof(CMDS[0]);

// ---------- Break state ----------
enum BreakPhase {
  PH_IDLE,
  PH_PRECHECK,
  PH_SPAM,
  PH_PROBE,
  PH_SEND,
  PH_DONE,
  PH_FAIL
};

BreakPhase phase = PH_IDLE;
unsigned long phaseStart = 0;
unsigned long lastCtrlC = 0;
unsigned long lastRxMs = 0;
int probeTries = 0;
bool sentSetup = false;

// The web task asks, loop() acts: phase state is written by one task only.
volatile bool startReq = false;
volatile bool stopReq = false;

// Last status line, replayed to a tab that connects late.
char lastStatus[160] = "";

LineFilter lineFilter;

bool promptSeen() {
  if (lineFilter.promptLine) return true;
  // A prompt has no trailing newline, so a quiet "#" also counts.
  return lineFilter.pendingPrompt && (millis() - lastRxMs) >= 200;
}

bool loginSeen() { return lineFilter.loginLine; }

void notify(const char* msg) {
  strncpy(lastStatus, msg, sizeof(lastStatus) - 1);
  lastStatus[sizeof(lastStatus) - 1] = '\0';
  ws.textAll(msg);
}

// ---------- Small ring buffer so a newly-joined browser tab sees recent output ----------
#define RINGSIZE 4096
char ring[RINGSIZE];
size_t ringHead = 0;
bool ringFull = false;
portMUX_TYPE ringMux = portMUX_INITIALIZER_UNLOCKED;

void ringPush(char c) {
  portENTER_CRITICAL(&ringMux);
  ring[ringHead] = c;
  ringHead = (ringHead + 1) % RINGSIZE;
  if (ringHead == 0) ringFull = true;
  portEXIT_CRITICAL(&ringMux);
}

void sendRingToClient(AsyncWebSocketClient *client) {
  static char tmp[RINGSIZE + 1];
  // Snapshot under the same lock ringPush uses: reading head three times while
  // the main loop writes raced and could read past the buffer.
  portENTER_CRITICAL(&ringMux);
  size_t head = ringHead;
  bool full = ringFull;
  if (full) {
    size_t n1 = RINGSIZE - head;
    memcpy(tmp, ring + head, n1);
    memcpy(tmp + n1, ring, head);
    tmp[RINGSIZE] = '\0';
  } else if (head > 0) {
    memcpy(tmp, ring, head);
    tmp[head] = '\0';
  } else {
    tmp[0] = '\0';
  }
  portEXIT_CRITICAL(&ringMux);

  if (tmp[0]) client->text(tmp);
  if (lastStatus[0]) client->text(lastStatus);
}

void enterPhase(BreakPhase p) {
  phase = p;
  phaseStart = millis();
  if (p == PH_PRECHECK) {
    probeTries = 0;
    lineFilter.reset();
  } else if (p == PH_SPAM) {
    sentSetup = false;
    lineFilter.reset();
    lastCtrlC = millis();
  } else if (p == PH_PROBE) {
    probeTries = 0;
    lineFilter.reset();
  } else if (p == PH_SEND) {
    sentSetup = false;
    lineFilter.reset();
    RouterSerial.print("dmesg -n 1\r\n");
  }
  if (p == PH_DONE) notify("\n[ESP32] setup mode requested\n");
  if (p == PH_FAIL) notify("\n[ESP32] no prompt - boot likely continued\n");
}

void startSpam() {
  enterPhase(PH_SPAM);  // Start on the page skips the precheck on purpose
}

void stopSpam() {
  RouterSerial.write((uint8_t)0x03);
  enterPhase(PH_IDLE);
  notify("\n[ESP32] Spam cancelled by Stop\n");
}

// ---------- Serial pumping ----------
#define OUTBUFSIZE 256
char outbuf[OUTBUFSIZE];
size_t outlen = 0;

void flushOut() {
  if (outlen > 0) {
    outbuf[outlen] = '\0';
    ws.textAll(outbuf);
    outlen = 0;
  }
}

void pushOut(char c) {
  if (outlen < OUTBUFSIZE - 1) outbuf[outlen++] = c;
  if (outlen >= OUTBUFSIZE - 1 || c == '\n') flushOut();
}

void feedLine(char c) {
  lineFilter.feed(c);
  lastRxMs = millis();
}

void pumpSerial() {
  char c;
  while (RouterSerial.available()) {
    c = (char)RouterSerial.read();
    Serial.write(c);
    ringPush(c);
    pushOut(c);
    feedLine(c);
  }
  flushOut();
}

// ---------- WebSocket message protocol (first byte = command) ----------
// S = start spam | X = stop (send Ctrl+C + cancel spam loop) | M = dmesg -n1
// K<letter> = Ctrl+<letter> | U = up arrow | J = down arrow
// I = tab | E = esc | T<text> = literal text to send (Enter button)
void onWsEvent(AsyncWebSocket *server, AsyncWebSocketClient *client,
               AwsEventType type, void *arg, uint8_t *data, size_t len) {
  (void)server;
  if (type == WS_EVT_CONNECT) {
    sendRingToClient(client);
  } else if (type == WS_EVT_DATA) {
    AwsFrameInfo *info = (AwsFrameInfo*)arg;
    if (info->final && info->index == 0 && info->len == len && info->opcode == WS_TEXT) {
      if (len == 0) return;
      char tag = (char)data[0];
      switch (tag) {
        case 'S': startReq = true; break;
        case 'X': stopReq = true; break;
        case 'M': RouterSerial.print("dmesg -n 1\r\n"); break;
        case 'K':
          if (len >= 2) {
            char letter = toupper((char)data[1]);
            if (letter >= 'A' && letter <= 'Z') {
              RouterSerial.write((uint8_t)(letter - 'A' + 1)); // Ctrl+A=1 .. Ctrl+Z=26
            }
          }
          break;
        case 'U': RouterSerial.print("\x1b[A"); break;
        case 'J': RouterSerial.print("\x1b[B"); break;
        case 'I': RouterSerial.write((uint8_t)'\t'); break;
        case 'E': RouterSerial.write((uint8_t)0x1b); break;
        case 'T':
          if (len > 1) RouterSerial.write(data + 1, len - 1);
          break;
      }
    }
  }
}

// ---------- Web page ----------
const char index_html[] PROGMEM = R"HTML(
<!doctype html>
<html>
<head>
<meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no" />
<title>Router Console</title>
<style>
:root {
  --bg: #111318;
  --surface: #1a1d23;
  --text: #e6e6e6;
  --muted: #8b93a1;
  --accent: #4c9aff;
  --danger: #ff5c5c;
  --term: #0b0d10;
  --line: #2a2f38;
  --term-fs: 13px;
}
@media (min-width: 768px) {
  :root { --term-fs: 15px; }
}
* { box-sizing: border-box; }
html, body { height: 100%; margin: 0; }
body {
  padding: 12px;
  background: var(--bg);
  color: var(--text);
  font-family: ui-monospace, Menlo, Consolas, monospace;
  display: flex;
  flex-direction: column;
  gap: 12px;
  height: 100dvh;
}
header {
  display: flex;
  justify-content: space-between;
  align-items: center;
  gap: 8px;
  flex-wrap: wrap;
  flex-shrink: 0;
}
h1 { margin: 0; font-size: 15px; font-weight: 600; color: var(--accent); }
.dot {
  width: 8px; height: 8px; border-radius: 50%;
  background: var(--danger); display: inline-block; margin-right: 6px;
}
.dot.on { background: #3ddc84; }
#statusText { color: var(--muted); font-size: 12px; }
#banner {
  background: #3a1d1d; color: #fff; padding: 8px 12px; font-size: 12px;
  border-radius: 8px; display: none; flex-shrink: 0;
}
#terminal {
  flex: 1 1 auto;
  min-height: 0;
  overflow-y: auto;
  background: var(--term);
  border: 1px solid var(--line);
  border-radius: 8px;
  padding: 12px;
  white-space: pre-wrap;
  word-wrap: break-word;
  font-size: var(--term-fs);
  line-height: 1.45;
}
#controls {
  display: flex;
  flex-direction: column;
  gap: 8px;
  flex-shrink: 0;
}
.inputrow { display: flex; gap: 8px; }
#inputline {
  flex: 1 1 auto;
  background: var(--surface);
  color: var(--text);
  border: 1px solid var(--line);
  border-radius: 8px;
  font: inherit;
  font-size: 13px;
  padding: 10px 12px;
  resize: none;
}
.btn {
  padding: 10px 12px;
  background: var(--surface);
  color: var(--text);
  border: 1px solid var(--line);
  border-radius: 8px;
  font: inherit;
  font-size: 13px;
  cursor: pointer;
}
.btn:hover { background: #242830; }
.btn:active { border-color: var(--accent); }
.btn.danger { color: var(--danger); border-color: var(--danger); }
.btn.danger:hover { background: #2a1a1a; }
#send { background: var(--accent); color: #04101f; border-color: var(--accent); font-weight: 600; }
#util, #presets { display: grid; gap: 8px; }
#util { grid-template-columns: repeat(4, 1fr); }
#presets { grid-template-columns: repeat(2, 1fr); }
@media (min-width: 768px) {
  #presets { grid-template-columns: repeat(4, 1fr); }
}
.row2 {
  display: flex; justify-content: space-between; align-items: center;
  gap: 12px; font-size: 12px; color: var(--muted); flex-wrap: wrap;
}
.row2 label { display: inline-flex; align-items: center; gap: 6px; }
.zoom { display: inline-flex; gap: 8px; }
.zoom .btn { padding: 6px 10px; font-size: 12px; }
</style>
</head>
<body>
<header>
  <h1>Router Console</h1>
  <span><span id="dot" class="dot"></span><span id="statusText">connecting...</span></span>
</header>
<div id="banner">Reconnecting...</div>
<div id="terminal"></div>
<div id="controls">
  <div class="inputrow">
    <textarea id="inputline" rows="2"
      placeholder="Type a command, Enter sends it"></textarea>
    <button id="send" class="btn">Send</button>
  </div>
  <div id="util">
    <button id="btnStart" class="btn">Start</button>
    <button id="btnStop" class="btn danger">Stop</button>
    <button id="btnDmesg" class="btn">Dmesg</button>
    <button id="btnClear" class="btn">Clear</button>
  </div>
  <div id="presets"></div>
  <div class="row2">
    <label><input type="checkbox" id="autoscroll" checked /> autoscroll</label>
    <span class="zoom">
      <button id="fontDown" class="btn">A&minus;</button>
      <button id="fontUp" class="btn">A+</button>
    </span>
    <span id="spamStatus"></span>
  </div>
</div>
<script>
let ws, lines = [""], spamTimer = null, spamLeft = 0;
let history = [], histPos = 0;
const terminal = document.getElementById("terminal");
const inputline = document.getElementById("inputline");
const dot = document.getElementById("dot");
const statusText = document.getElementById("statusText");
const banner = document.getElementById("banner");
const autoscrollBox = document.getElementById("autoscroll");
const spamStatus = document.getElementById("spamStatus");
const presets = document.getElementById("presets");

function loadHistory() {
  const saved = localStorage.getItem("rc_lines");
  if (saved) {
    try { lines = JSON.parse(saved); } catch (e) { lines = [""]; }
  }
  const h = localStorage.getItem("rc_hist");
  if (h) {
    try { history = JSON.parse(h); } catch (e) { history = []; }
  }
  histPos = history.length;
}
function saveHistory() {
  localStorage.setItem("rc_lines", JSON.stringify(lines));
  localStorage.setItem("rc_hist", JSON.stringify(history.slice(-50)));
}
function renderTerminal() {
  terminal.textContent = lines.join("\n");
  if (autoscrollBox.checked) terminal.scrollTop = terminal.scrollHeight;
}
function appendOutput(text) {
  for (const ch of text) {
    if (ch === "\n") lines.push("");
    else lines[lines.length - 1] += ch;
  }
  while (lines.length > 500) lines.shift();
  renderTerminal();
  saveHistory();
}
function applyFont(px) {
  document.documentElement.style.setProperty("--term-fs", px + "px");
  localStorage.setItem("termFs", String(px));
  fontPx = px;
}
let fontPx = 13;
function initFont() {
  const saved = parseInt(localStorage.getItem("termFs"), 10);
  fontPx = isNaN(saved) ? (window.innerWidth >= 768 ? 15 : 13) : saved;
  if (!isNaN(saved)) applyFont(saved);
}
function connect() {
  ws = new WebSocket("ws://" + location.hostname + "/ws");
  ws.onopen = () => {
    dot.classList.add("on");
    statusText.textContent = "connected";
    banner.style.display = "none";
    loadCmds();
  };
  ws.onclose = () => {
    dot.classList.remove("on");
    statusText.textContent = "disconnected";
    banner.style.display = "block";
    setTimeout(connect, 2000);
  };
  ws.onmessage = (e) => appendOutput(e.data);
}
function send(msg) {
  if (ws && ws.readyState === 1) ws.send(msg);
}
function sendLine(text) {
  if (!text) return;
  let out = text.replace(/\n/g, "\r\n");
  if (!out.endsWith("\r\n")) out += "\r\n";
  send("T" + out);
  history.push(text);
  history = history.slice(-50);
  histPos = history.length;
  saveHistory();
  inputline.value = "";
}
function loadCmds() {
  fetch("/cmds").then(r => r.json()).then(list => {
    presets.innerHTML = "";
    for (const c of list) {
      const b = document.createElement("button");
      b.textContent = c.l;
      b.className = c.d ? "btn danger" : "btn";
      b.onclick = () => sendLine(c.c);
      presets.appendChild(b);
    }
  }).catch(() => {});
}
function stopSpamCountdown() {
  clearInterval(spamTimer);
  spamTimer = null;
  spamStatus.textContent = "";
}
function startSpamCountdown() {
  stopSpamCountdown();
  spamLeft = 60;
  spamStatus.textContent = "Spamming... " + spamLeft + "s left";
  spamTimer = setInterval(() => {
    spamLeft--;
    if (spamLeft <= 0) stopSpamCountdown();
    else spamStatus.textContent = "Spamming... " + spamLeft + "s left";
  }, 1000);
}

document.getElementById("btnStart").onclick = () => { send("S"); startSpamCountdown(); };
document.getElementById("btnStop").onclick = () => { send("X"); stopSpamCountdown(); };
document.getElementById("btnDmesg").onclick = () => send("M");
document.getElementById("btnClear").onclick = () => {
  lines = [""];
  renderTerminal();
  saveHistory();
};
document.getElementById("send").onclick = () => sendLine(inputline.value);
document.getElementById("fontDown").onclick = () => applyFont(Math.max(8, fontPx - 1));
document.getElementById("fontUp").onclick = () => applyFont(Math.min(24, fontPx + 1));

inputline.addEventListener("keydown", (e) => {
  if (e.key === "Enter" && !e.shiftKey) {
    e.preventDefault();
    sendLine(inputline.value);
  } else if (e.key === "ArrowUp") {
    if (histPos > 0) {
      e.preventDefault();
      histPos--;
      inputline.value = history[histPos];
    }
  } else if (e.key === "ArrowDown") {
    if (histPos < history.length) {
      e.preventDefault();
      histPos++;
      inputline.value = histPos === history.length ? "" : history[histPos];
    }
  }
});

initFont();
loadHistory();
renderTerminal();
connect();
startSpamCountdown(); // reflects the automatic break attempt on power-on
</script>
</body>
</html>
)HTML";

void setup() {
  Serial.begin(115200);
  RouterSerial.begin(115200, SERIAL_8N1, 26, 25);

  WiFi.softAP(AP_SSID, AP_PASS);
  Serial.print("AP IP: ");
  Serial.println(WiFi.softAPIP());

  if (MDNS.begin("router-bridge")) {
    Serial.println("mDNS: http://router-bridge.local/");
  }

  server.on("/cmds", HTTP_GET, [](AsyncWebServerRequest *request) {
    String body = "[";
    for (size_t i = 0; i < CMD_COUNT; i++) {
      if (i) body += ",";
      body += "{\"l\":\"";
      body += CMDS[i].label;
      body += "\",\"c\":\"";
      body += CMDS[i].cmd;
      body += "\",\"d\":";
      body += CMDS[i].danger ? "1" : "0";
      body += "}";
    }
    body += "]";
    request->send(200, "application/json", body);
  });

  ws.onEvent(onWsEvent);
  server.addHandler(&ws);
  server.on("/", HTTP_GET, [](AsyncWebServerRequest *request) {
    request->send_P(200, "text/html", index_html);
  });
  server.begin();

  // One check at power-on: if a shell answers, leave the router alone.
  enterPhase(PH_PRECHECK);
}

void loop() {
  pumpSerial();

  // Commands from the web task are applied here, so phase state has one writer.
  if (stopReq) {
    stopReq = false;
    stopSpam();
  }
  if (startReq) {
    startReq = false;
    startSpam();
  }

  switch (phase) {
    case PH_PRECHECK:
      if (promptSeen()) {
        notify("\n[ESP32] router already at a shell - not breaking\n");
        enterPhase(PH_IDLE);
      } else if (loginSeen()) {
        notify("\n[ESP32] router booted normally - not breaking\n");
        enterPhase(PH_IDLE);
      } else if (millis() - phaseStart >= PROBE_INTERVAL_MS) {
        if (probeTries < PRE_PROBES) {
          RouterSerial.print("\r\n");
          probeTries++;
          phaseStart = millis();
        } else if (probeTries == PRE_PROBES) {
          // A shell busy with its own command ignores a bare newline but answers
          // Ctrl+C at once. A booting router just ignores it, like the spam does.
          RouterSerial.write((uint8_t)0x03);
          probeTries++;
          phaseStart = millis();
        } else {
          enterPhase(PH_SPAM);
        }
      }
      break;

    case PH_SPAM:
      // Deliberately runs the full window: the break happens somewhere inside it.
      if (millis() - phaseStart >= SPAM_DURATION_MS) {
        enterPhase(PH_PROBE);
      } else if (millis() - lastCtrlC >= SPAM_INTERVAL_MS) {
        RouterSerial.write((uint8_t)0x03);
        lastCtrlC = millis();
      }
      break;

    case PH_PROBE:
      if (promptSeen()) {
        enterPhase(PH_SEND);
      } else if (millis() - phaseStart >= PROBE_INTERVAL_MS) {
        if (probeTries >= PROBE_TRIES) {
          enterPhase(PH_FAIL);
        } else {
          RouterSerial.print("\r\n");
          probeTries++;
          phaseStart = millis();
        }
      }
      break;

    case PH_SEND:
      if (!sentSetup) {
        if (millis() - phaseStart >= SEND_GAP_MS) {
          RouterSerial.print("sh /fhconf/mytools/extender.sh -u\r\n");
          sentSetup = true;
          phaseStart = millis();
        }
      } else if (promptSeen() || millis() - phaseStart >= SETUP_WAIT_MS) {
        enterPhase(PH_DONE);
      }
      break;

    case PH_DONE:
    case PH_FAIL:
      enterPhase(PH_IDLE);
      break;

    case PH_IDLE:
    default:
      break;
  }

  ws.cleanupClients();
}
