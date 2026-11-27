"""Small local HEAD-only probes. No providers, players, or video downloads."""
import collections
import http.server
import pathlib
import subprocess
import tempfile
import threading
import time

ROOT = pathlib.Path(__file__).resolve().parents[1]
counts = collections.Counter()
active = collections.Counter()
peaks = collections.Counter()
gets = collections.Counter()
bad_headers = []
lock = threading.Lock()


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        # Only the one-byte length probe for hosts that refuse HEAD; never a segment body.
        assert self.headers.get('Range') == 'bytes=0-0', 'Sizing must not request segment bodies'
        scenario, index = self.path.strip('/').split('/')
        with lock:
            gets[scenario] += 1
        try:
            if scenario == 'rangeonly':
                self.send_response(206)
                self.send_header('Content-Range', 'bytes 0-0/1000')
                self.send_header('Content-Length', '1')
                self.end_headers()
                self.wfile.write(b'G')
            else:
                self.send_response(405)
                self.end_headers()
        except (BrokenPipeError, ConnectionResetError):
            pass

    def do_HEAD(self):
        scenario, index = self.path.strip('/').split('/')
        with lock:
            counts[scenario] += 1
            active[scenario] += 1
            peaks[scenario] = max(peaks[scenario], active[scenario])
            if (self.headers.get('Referer') != 'https://provider.example/' or
                    self.headers.get('Origin') != 'https://provider.example' or
                    self.headers.get('Cookie') != 'token=fixture' or
                    self.headers.get('Accept-Encoding') != 'identity'):
                bad_headers.append(dict(self.headers))
        try:
            time.sleep(1 if scenario == 'slow' else 0.03)
            self.send_response(405 if scenario in ('unsupported', 'rangeonly') else 503 if scenario == 'mixed' and index == '1' else 200)
            if scenario != 'missing':
                self.send_header('Content-Length', '1000')
            self.end_headers()
        except (BrokenPipeError, ConnectionResetError):
            pass
        finally:
            with lock:
                active[scenario] -= 1


with tempfile.TemporaryDirectory(prefix='plush-size-', dir=ROOT / '.build') as temp:
    executable = pathlib.Path(temp) / 'checks'
    sources = ['StreamSupport', 'StreamPlaylist', 'DownloadPlan', 'DownloadSize', 'DownloadDiagnostics']
    subprocess.run(['/opt/swift/usr/bin/swiftc', '-swift-version', '6',
                    *[str(ROOT / f'Sources/Plush/{name}.swift') for name in sources],
                    str(ROOT / 'Verification/DownloadSizeChecks.swift'), '-o', str(executable)], check=True)
    server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        subprocess.run([str(executable), str(server.server_port)], check=True, timeout=20)
        assert not bad_headers, bad_headers
        assert counts['range'] == 0, counts
        assert counts['head'] == 24 and 8 < peaks['head'] <= 24, (counts, peaks)
        assert counts['unsupported'] <= 26, counts  # 24 initial tasks, then two in a new plan.
        assert counts['rangeonly'] <= 24 and gets['rangeonly'] == 24, (counts, gets)  # HEAD dropped after the first refusal.
        assert counts['slow'] <= 48, counts  # Deadline run and cancellation run, 24 each at most.
        print('PASS: HEAD request headers, concurrency <= 24, unsupported host short circuit, and range fast path')
    finally:
        server.shutdown()
