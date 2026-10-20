"""Serves Velvet updates (server/version.json and the .ipa) to the phone over Wi-Fi, and collects
the app's logs: the phone POSTs them to /log and they're printed here and saved to
logs/velvet-<date>.log.

Run through serve.ps1, or:  python serve.py [port]
"""
import datetime
import json
import os
import sys
import threading
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer

ROOT = os.path.dirname(os.path.abspath(__file__))
SERVED = os.path.join(ROOT, "server")
LOGS = os.path.join(ROOT, "logs")
COLOURS = {"error": "\033[31m", "warning": "\033[33m", "debug": "\033[90m"}
RESET = "\033[0m"
write_lock = threading.Lock()


class Handler(SimpleHTTPRequestHandler):
    def do_POST(self):
        if self.path.split("?")[0] != "/log":
            self.send_error(404)
            return
        length = int(self.headers.get("Content-Length") or 0)
        if length > 5_000_000:
            self.send_error(413)
            return
        try:
            entries = json.loads(self.rfile.read(length))
        except ValueError:
            self.send_error(400)
            return
        if isinstance(entries, dict):
            entries = [entries]
        record([e for e in entries if isinstance(e, dict)])
        self.send_response(204)
        self.end_headers()

    def log_message(self, format, *args):
        # The phone's log uploads would drown out everything else.
        if "/log" not in self.requestline:
            super().log_message(format, *args)


def record(entries):
    os.makedirs(LOGS, exist_ok=True)
    path = os.path.join(LOGS, f"velvet-{datetime.date.today().isoformat()}.log")
    with write_lock, open(path, "a", encoding="utf-8") as log:
        for entry in entries:
            level = str(entry.get("level", "info"))
            line = "{} [build {}] {:<7} {}: {}".format(
                entry.get("time", "?"), entry.get("build", "?"), level.upper(),
                entry.get("category", "app"), entry.get("message", ""))
            log.write(line + "\n")
            print(COLOURS.get(level, "") + line + RESET, flush=True)
            details = entry.get("details")
            if details:
                indented = "\n".join("    " + l for l in str(details).splitlines())
                log.write(indented + "\n")
                print(indented, flush=True)


if __name__ == "__main__":
    os.system("")  # turns on colours in older Windows consoles
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8080
    server = ThreadingHTTPServer(("0.0.0.0", port), partial(Handler, directory=SERVED))
    print(f"Serving {SERVED} on port {port}; logs go to {LOGS}  (Ctrl+C to stop)", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
