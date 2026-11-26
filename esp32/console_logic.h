// console_logic.h - pure predicates for the router console bridge.
// No Arduino headers: the host tests build this exactly as the sketch does.
#pragma once

#include <stddef.h>
#include <string.h>

// A prompt is a short line that ends in "#": bare "#", BusyBox "~ #",
// "root@router:/#". A line that merely starts with "#" (a boot comment) or
// carries text after the hash is not a prompt.
inline bool isPromptLine(const char* line, size_t len) {
  size_t i = 0;
  size_t j = len;
  while (i < j && (line[i] == ' ' || line[i] == '\t')) i++;
  while (j > i && (line[j - 1] == ' ' || line[j - 1] == '\t' ||
                   line[j - 1] == '\r' || line[j - 1] == '\n')) {
    j--;
  }
  size_t n = j - i;
  if (n == 0 || n > 48) return false;
  if (line[j - 1] != '#') return false;
  if (n == 1) return true;

  size_t k = j - 1;                    // index of the '#'
  if (k > i && line[k - 1] == ' ') k--;  // one separator space is allowed
  for (size_t p = i; p < k; p++) {
    if (line[p] == ' ' || line[p] == '\t') return false;
  }
  if (k > i && line[k - 1] == '#') return false;  // "##", "###"
  return true;
}

// "login:" / "Password:" mean the router booted all the way up on its own.
inline bool isLoginLine(const char* line, size_t len) {
  size_t j = len;
  while (j > 0 && (line[j - 1] == ' ' || line[j - 1] == '\t' ||
                   line[j - 1] == '\r' || line[j - 1] == '\n')) {
    j--;
  }
  const char* login = "login:";
  const size_t login_len = 6;
  const char* pass = "Password:";
  const size_t pass_len = 9;
  if (j >= login_len && memcmp(line + (j - login_len), login, login_len) == 0) return true;
  if (j >= pass_len && memcmp(line + (j - pass_len), pass, pass_len) == 0) return true;
  return false;
}

// Line accumulator. A predicate applied to a *partial* line is wrong: a boot
// line like "# starting httpd" begins as a lone "#" and would latch. So completed
// lines latch, and a partial buffer is only reported as `pendingPrompt` (the
// caller must also see a quiet spell before trusting it).
struct LineFilter {
  static const size_t CAP = 96;
  char buf[CAP];
  size_t len;
  bool overflow;
  bool promptLine;
  bool loginLine;
  bool pendingPrompt;
  unsigned char esc;  // 0 none, 1 ESC, 2 CSI, 3 OSC, 4 OSC-then-ESC

  LineFilter() { reset(); }

  void reset() {
    len = 0;
    overflow = false;
    promptLine = false;
    loginLine = false;
    pendingPrompt = false;
    esc = 0;
  }

  void feed(const char* text) {
    for (const char* p = text; *p; p++) feed(*p);
  }

  void feed(char c) {
    unsigned char u = (unsigned char)c;

    // A newline ends the line even mid-escape; never let an escape eat it.
    if (u == '\r' || u == '\n') {
      esc = 0;
      if (!overflow && len > 0) {
        if (isPromptLine(buf, len)) promptLine = true;
        else if (isLoginLine(buf, len)) loginLine = true;
      }
      len = 0;
      overflow = false;
      pendingPrompt = false;
      return;
    }

    // Colour codes and titles are invisible on screen but present on the wire,
    // so they must not decide whether a prompt matched.
    if (esc) {
      if (esc == 1) {
        if (u == '[') esc = 2;
        else if (u == ']') esc = 3;
        else esc = 0;
      } else if (esc == 2) {
        if (u >= 0x40 && u <= 0x7E) esc = 0;  // final byte of a CSI
      } else if (esc == 3) {
        if (u == 0x07) esc = 0;               // BEL ends an OSC
        else if (u == 0x1B) esc = 4;
      } else {
        esc = 0;                              // ESC \ (ST) ends an OSC
      }
      return;
    }
    if (u == 0x1B) {
      esc = 1;
      return;
    }

    if (overflow) return;
    if (len >= CAP) {
      overflow = true;
      pendingPrompt = false;
      return;
    }
    buf[len++] = c;
    pendingPrompt = isPromptLine(buf, len);
  }
};
