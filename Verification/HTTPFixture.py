"""Exercise Swift HTTP memory bounds and cancellation without external services."""
import http.server
import subprocess
import sys
import threading
import time


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_GET(self):
        if self.path == "/slow":
            time.sleep(3)
        self.send_response(200)
        self.send_header("Content-Length", str(32 * 1024 * 1024))
        self.end_headers()
        try:
            for _ in range(2048):
                self.wfile.write(b"x" * 16384)
        except (BrokenPipeError, ConnectionResetError):
            pass


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
thread = threading.Thread(target=server.serve_forever, daemon=True)
thread.start()
try:
    result = subprocess.run([sys.argv[1], "--fixture", f"http://127.0.0.1:{server.server_port}"], timeout=30)
finally:
    server.shutdown()
    server.server_close()
sys.exit(result.returncode)
