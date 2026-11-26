#!/usr/bin/env python3
"""Browser check for the setup banner (no router needed).

Serves web/www with http.server and answers the CGIs from Playwright
routes, so the page runs its real JS. Two cases:
  1. mode=setup + result=failed -> banner visible with the prefixed reason,
     5GHz switch locked.
  2. mode=normal -> banner hidden, switch enabled.

Needs Playwright (dev machine only): pip install playwright && playwright install chromium
Run: python3 web/tests/browser/setup_banner.py
"""
import functools
import http.server
import pathlib
import socketserver
import sys
import threading

from playwright.sync_api import sync_playwright

WWW = pathlib.Path(__file__).resolve().parents[2] / "www"
fails = 0


def check(cond, msg):
    global fails
    if cond:
        print(f"ok   {msg}")
    else:
        fails += 1
        print(f"FAIL {msg}")


class Quiet(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *args):
        pass


class Server(socketserver.TCPServer):
    allow_reuse_address = True


def serve():
    handler = functools.partial(Quiet, directory=str(WWW))
    httpd = Server(("127.0.0.1", 0), handler)
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    return httpd


def load(page, ctx, setup_body, url):
    ctx["setup"] = setup_body
    page.goto(url)
    page.wait_for_load_state("networkidle")
    page.wait_for_timeout(100)


def main():
    httpd = serve()
    url = f"http://127.0.0.1:{httpd.server_address[1]}/index.html"
    with sync_playwright() as p:
        browser = p.chromium.launch()
        page = browser.new_page()
        ctx = {"setup": ""}
        # Playwright matches routes newest-first: the wildcard must go in first.
        page.route("**/cgi-bin/*", lambda r: r.fulfill(
            status=200, content_type="text/plain", body=""))
        page.route("**/cgi-bin/status.cgi", lambda r: r.fulfill(
            status=200, content_type="text/plain", body="<table></table>"))
        page.route("**/cgi-bin/setup.cgi", lambda r: r.fulfill(
            status=200, content_type="text/plain", body=ctx["setup"]))

        # 1. A failed reconnect must explain itself in the banner.
        load(page, ctx, "mode=setup\nresult=failed\nreason=Reconnect failed: wrong password\nlan=\n", url)
        check(page.locator("#appView").is_visible(), "dashboard rendered")
        banner = page.locator("#setupBanner")
        check(banner.is_visible(), "setup banner visible in setup mode")
        text = banner.inner_text()
        check("Reconnect failed: wrong password" in text, "banner shows the prefixed reason")
        check(page.locator("#swAp5g").is_disabled(), "5GHz switch locked in setup mode")

        # 2. Normal mode must show nothing (the stale-banner regression).
        load(page, ctx, "mode=normal\nresult=ok\nlan=192.168.1.1\nreason=\n", url)
        check(page.locator("#setupBanner").is_hidden(), "no banner in normal mode")
        check(not page.locator("#swAp5g").is_disabled(), "5GHz switch enabled in normal mode")

        browser.close()
    httpd.shutdown()
    print(f"setup banner ui: {6 - fails} passed, {fails} failed")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
