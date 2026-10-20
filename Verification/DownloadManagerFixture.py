"""Exercise the actual manager with real small HTTP downloads and injected 403/503 responses.

Linux cannot run UIKit or Apple's background daemon. Adapt ONLY those platform boundaries,
the private singleton constructor/storage root, and the fixture network destination. Production
retry/recovery, generation guards, durable state, file commits and URLSession delegates run intact.
earliestBeginDate is iOS-only; its delay policy is covered by DownloadRecoveryChecks.swift.
"""
import collections
import http.server
import pathlib
import re
import subprocess
import tempfile
import threading
import time
import urllib.parse

ROOT = pathlib.Path(__file__).resolve().parents[1]
counts = collections.Counter()
ranges = collections.defaultdict(list)
fixed = set()
lock = threading.Lock()

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_HEAD(self):
        self.send_response(200)
        self.send_header('Content-Length', '16' if self.path.startswith('/key.bin') else '752')
        self.end_headers()

    def do_GET(self):
        parsed = urllib.parse.urlsplit(self.path)
        query = urllib.parse.parse_qs(parsed.query)
        scenario = query.get('scenario', [''])[0]
        gen = int(query.get('token', ['0'])[0])
        if parsed.path == '/control':
            fixed.add(scenario)
            self.send_response(200); self.end_headers(); self.wfile.write(b'ok'); return
        with lock:
            counts[scenario, parsed.path, gen] += 1
            count = counts[scenario, parsed.path, gen]
        status = 200
        if parsed.path == '/shared.mp4':
            time.sleep(0.04)
            payload = bytes(i % 256 for i in range(440))
            header = self.headers.get('Range', '')
            ranges[scenario].append(header)
            if scenario == 'ranges':
                start, end = map(int, header.removeprefix('bytes=').split('-'))
                payload = payload[start:end + 1]
                status = 206
        elif parsed.path == '/key.bin':
            payload = bytes([2 if scenario == 'rotated-key' and gen > 1 else 1]) * 16
        else:
            payload = b'\x47' + bytes(187)
            payload *= 4
            if scenario in ['expiry', 'rotated-key', 'relaunch'] and gen == 1 and parsed.path == '/seg8.ts':
                time.sleep(0.5); status = 403
            elif scenario == 'transient' and parsed.path == '/seg8.ts' and count <= 2:
                status = 503
            elif scenario.startswith('exhausted') and parsed.path == '/seg8.ts' and scenario not in fixed:
                time.sleep(0.1); status = 503
            else:
                time.sleep(0.02)
        self.send_response(status)
        if status == 206:
            self.send_header('Content-Range', f'bytes {start}-{end}/440')
        self.send_header('Content-Length', str(len(payload)))
        self.end_headers()
        try:
            self.wfile.write(payload)
        except (BrokenPipeError, ConnectionResetError):
            pass

with tempfile.TemporaryDirectory(prefix='velvet-recovery-', dir=ROOT / '.build') as temp:
    folder = pathlib.Path(temp)
    source = (ROOT / 'Sources/Velvet/DownloadManager.swift').read_text()
    substitutions = {
        'import UIKit': 'import FoundationNetworking',
        'private init() {': 'init() {',
        'root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Downloads", isDirectory: true)': 'root = DownloadHarness.root',
        'URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)': 'URLSessionConfiguration.ephemeral',
        'config.sessionSendsLaunchEvents = true; ': '',
        'attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]': 'attributes: nil',
        'URLRequest(url: key.url)': 'URLRequest(url: DownloadHarness.route(key.url))',
        'task.earliestBeginDate = recoveries[id]?.retries[resource.name]?.notBefore': '// earliestBeginDate unavailable on Linux; policy tested independently',
    }
    for old, new in substitutions.items():
        assert old in source, f'Platform seam changed: {old}'
        source = source.replace(old, new)
    source += '\n@MainActor extension DownloadManager { var taskCountForChecks: Int { active.count } }\n'
    adapted = folder / 'DownloadManager.swift'
    adapted.write_text(source)
    plan = (ROOT / 'Sources/Velvet/DownloadPlan.swift').read_text()
    assert 'URLRequest(url: url)' in plan
    adapted_plan = folder / 'DownloadPlan.swift'
    adapted_plan.write_text(plan.replace('URLRequest(url: url)', 'URLRequest(url: DownloadHarness.route(url))'))
    executable = folder / 'checks'
    subprocess.run(['/opt/swift/usr/bin/swiftc', '-swift-version', '6',
                    str(ROOT / 'Sources/Velvet/StreamSupport.swift'),
                    str(ROOT / 'Sources/Velvet/StreamPlaylist.swift'),
                    str(adapted_plan), str(ROOT / 'Sources/Velvet/DownloadSize.swift'),
                    str(ROOT / 'Sources/Velvet/DownloadDiagnostics.swift'),
                    str(ROOT / 'Sources/Velvet/DownloadRecovery.swift'), str(adapted),
                    str(ROOT / 'Verification/DownloadManagerFixture.swift'), '-o', str(executable)], check=True)
    server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        subprocess.run([str(executable), str(folder / 'downloads'), str(server.server_port)], check=True, timeout=120)
        assert counts['transient', '/seg8.ts', 1] == 3, counts
        for scenario in ['expiry', 'exhausted', 'exhausted-relaunch', 'relaunch']:
            assert counts[scenario, '/seg0.ts', 2] == 0, f'{scenario}: redownloaded a compatible saved segment'
            assert counts[scenario, '/seg8.ts', 2] > 0, f'{scenario}: did not use fresh signed URL'
        assert counts['rotated-key', '/seg0.ts', 2] > 0, 'Reused encrypted media after key rotation'
        for scenario in ['ranges', 'ranges-ignored']:
            assert sorted(ranges[scenario]) == sorted(['bytes=0-63', 'bytes=64-251', 'bytes=252-439']), ranges
        print('PASS: HTTP request counts prove retries, fresh signing, saved segment reuse, and safe restart after key rotation')
        print('PASS: actual 206 ranges and ignored-Range 200 responses save exact declared bytes')
    finally:
        server.shutdown()
