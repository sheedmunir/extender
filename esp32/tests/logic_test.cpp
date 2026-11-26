// Host tests for the pure console predicates. No Arduino dependencies.
// Build and run: sh esp32/tests/run-tests.sh
#include <cstdio>
#include <cstring>
#include "../console_logic.h"

static int failures = 0;
static int checks = 0;

static void check(bool ok, const char* what) {
  checks++;
  if (!ok) {
    failures++;
    std::printf("FAIL: %s\n", what);
  }
}

static void test_prompt_line() {
  check(isPromptLine("#", 1), "bare # is a prompt");
  check(isPromptLine("  # \t", 5), "padded # is a prompt");
  check(isPromptLine("# ", 2), "hash plus space is a prompt");
  check(!isPromptLine("##", 2), "double hash is not a prompt");
  check(!isPromptLine("x # y", 5), "text after the hash is not a prompt");
  check(!isPromptLine("", 0), "empty line is not a prompt");
  check(!isPromptLine("   ", 3), "spaces only is not a prompt");
  check(isPromptLine("#\r", 2), "trailing CR does not defeat the match");

  // The router's real prompt: BusyBox shows the cwd before the hash.
  check(isPromptLine("~ #", 3), "tilde-space-hash is a prompt");
  check(isPromptLine("~ # ", 4), "tilde-space-hash plus space is a prompt");
  check(isPromptLine("/#", 2), "slash-hash is a prompt");
  check(isPromptLine("root@router:/#", 14), "root@host:/# is a prompt");
  check(isPromptLine("  ~ #  ", 7), "padded tilde prompt still matches");
  check(!isPromptLine("# starting httpd", 16), "a line starting with # is not a prompt");
  check(!isPromptLine("~ # more", 8), "text after the hash is not a prompt");
  check(!isPromptLine("a#b", 3), "hash in the middle is not a prompt");
  check(!isPromptLine("0123456789012345678901234567890123456789012345678#", 49),
        "an over-long line ending in # is not a prompt");
}

static void test_login_line() {
  check(isLoginLine("login:", 6), "login: is a login prompt");
  check(isLoginLine("Password:", 9), "Password: is a login prompt");
  check(isLoginLine("  login:  ", 9), "padded login: still matches");
  check(!isLoginLine("#", 1), "hash is not a login prompt");
  check(!isLoginLine("login", 5), "login without colon is not a prompt");
  check(!isLoginLine("", 0), "empty line is not a login prompt");
}

static void test_line_filter() {
  LineFilter f;
  f.feed("#\r");
  check(f.promptLine, "a completed # line latches the prompt");

  f.reset();
  f.feed("# starting httpd\r");
  check(!f.promptLine, "a boot line that starts with # is not a prompt");

  f.reset();
  f.feed("  # \r");
  check(f.promptLine, "a padded completed # line latches the prompt");

  f.reset();
  f.feed('#');
  check(f.pendingPrompt, "a lone # with no delimiter is pending");
  f.feed(' ');
  check(f.pendingPrompt, "trailing space keeps it pending");
  f.feed('s');
  check(!f.pendingPrompt, "more text clears the pending prompt");

  f.reset();
  f.feed("login:\r");
  check(f.loginLine, "a completed login: line latches");

  f.reset();
  for (int i = 0; i < 200; i++) f.feed('x');
  check(f.overflow, "an overlong line is marked dropped");
  check(!f.pendingPrompt, "an overlong line cannot look like a prompt");
  f.feed('\r');
  check(!f.promptLine, "the tail of an overlong line is not judged at all");
  f.feed("#\r");
  check(f.promptLine, "a real prompt after an overlong line still latches");

  f.reset();
  f.feed("#\r");
  f.reset();
  check(!f.promptLine && !f.loginLine && !f.pendingPrompt, "reset clears every latch");

  // Coloured prompts: the terminal hides the escape, the wire does not.
  f.reset();
  f.feed("\x1b[1;32m~ #\x1b[0m\r");
  check(f.promptLine, "an ANSI-wrapped prompt still matches");
  f.reset();
  f.feed("\x1b[0m#\r");
  check(f.promptLine, "an ANSI reset before the prompt is ignored");
  f.reset();
  f.feed("\x1b[1;32m# starting httpd\x1b[0m\r");
  check(!f.promptLine, "ANSI does not make a boot comment a prompt");
  f.reset();
  f.feed("\x1b]0;title\x07~ #\r");
  check(f.promptLine, "an OSC title sequence is ignored");
  f.reset();
  f.feed("\x1b");
  f.feed("[1;32m");
  f.feed("~ #\r");
  check(f.promptLine, "an escape split across reads is still ignored");
}

int main() {
  test_prompt_line();
  test_login_line();
  test_line_filter();
  std::printf("%d checks, %d failed\n", checks, failures);
  return failures == 0 ? 0 : 1;
}
