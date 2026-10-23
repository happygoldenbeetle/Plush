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
import struct
import sys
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
        range_total = 440
        if parsed.path == '/progressive.mp4':
            def box(kind, data):
                return struct.pack('>I', len(data) + 8) + kind + data
            ftyp = box(b'ftyp', b'isom')
            moov = box(b'moov', b'metadata')
            mdat = box(b'mdat', bytes(range(256)) * 4)
            payload = ftyp + moov + mdat if scenario == 'mp4-front' else ftyp + mdat + moov
            range_total = len(payload)
            status = 206
            header = self.headers.get('Range', '')
            if not header:
                start, end = 0, 163 if scenario == 'mp4-front' else 147
            else:
                start, end = int(header.removeprefix('bytes=').split('-')[0]), len(payload) - 1
                time.sleep(0.4)
            payload = payload[start:end + 1]
        elif parsed.path == '/seg8.ts' and (scenario.startswith('partial') or scenario == 'complete206'):
            payload = bytes(i % 256 for i in range(752))
            header = self.headers.get('Range', '')
            ranges[scenario].append(header)
            range_total = 752
            status = 206
            if scenario == 'complete206':
                start, end = 0, 751
            elif gen == 1 and count == 1:
                start, end = 0, 375
            else:
                start = int(header.removeprefix('bytes=').split('-')[0])
                end = 751
                if scenario == 'partial-relaunch':
                    time.sleep(0.35)
                if scenario == 'partial-expiry' and gen == 1:
                    status = 403
                elif scenario == 'partial-restart':
                    status = 200
                    payload = bytes([0x66]) * 752
            if status == 206:
                payload = payload[start:end + 1]
        elif parsed.path == '/shared.mp4':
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
                time.sleep(0.5 if scenario == 'prefill' and int(parsed.path.removeprefix('/seg').removesuffix('.ts')) >= 480 else 0.02)
        self.send_response(status)
        if status == 206:
            self.send_header('Content-Range', f'bytes {start}-{end}/{range_total}')
        self.send_header('Content-Length', str(len(payload)))
        self.end_headers()
        try:
            self.wfile.write(payload)
        except (BrokenPipeError, ConnectionResetError):
            pass

# Use Linux's local filesystem, not the Windows mount: hundreds of metadata operations
# over /mnt/d otherwise dominate the test's delegate-drain timing.
with tempfile.TemporaryDirectory(prefix='plush-recovery-') as temp:
    folder = pathlib.Path(temp)
    source = (ROOT / 'Sources/Plush/DownloadManager.swift').read_text()
    substitutions = {
        'import UIKit': 'import FoundationNetworking',
        'private init() {': 'init() {',
        'root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Downloads", isDirectory: true)': 'root = DownloadHarness.root',
        'documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]': 'documents = DownloadHarness.root.appendingPathComponent("Documents")',
        'URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)': 'URLSessionConfiguration.ephemeral',
        'config.sessionSendsLaunchEvents = true; ': '',
        'attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]': 'attributes: nil',
        'URLRequest(url: key.url)': 'URLRequest(url: DownloadHarness.route(key.url))',
        'task.earliestBeginDate = recoveries[id]?.retries[resource.name]?.notBefore': '// earliestBeginDate unavailable on Linux; policy tested independently',
        'queue: .main) { _ in': 'queue: nil) { _ in',  # Test notifications are posted directly on MainActor.
    }
    for old, new in substitutions.items():
        assert old in source, f'Platform seam changed: {old}'
        source = source.replace(old, new)
    source = source.replace('lastProgress[id] = .now', 'lastProgress[id] = .now; DownloadHarness.progressPublications += 1')
    source += '''
@MainActor extension DownloadManager {
    var taskCountForChecks: Int { active.count }
    var finishedCountForChecks: Int { finished.values.map { $0.count }.reduce(0, +) }
    var committedBytesForChecks: Int64 { finished.values.flatMap { $0.values }.reduce(0, +) }
    var pendingForChecks: Int { bridge.pendingCompletions }
    var partialBytesForChecks: Int64 { partialBytes.values.flatMap { $0.values }.reduce(0, +) }
    func holdDeliveryForChecks(_ gate: DownloadGate) { bridge.fence { _ in await gate.wait() } }
    func finishBackgroundForChecks() { bridge.fence { await $0.finishedBackgroundEvents() } }
}
'''
    adapted = folder / 'DownloadManager.swift'
    adapted.write_text(source)
    plan = (ROOT / 'Sources/Plush/DownloadPlan.swift').read_text()
    assert 'URLRequest(url: url)' in plan
    adapted_plan = folder / 'DownloadPlan.swift'
    adapted_plan.write_text(plan.replace('URLRequest(url: url)', 'URLRequest(url: DownloadHarness.route(url))'))
    executable = folder / 'checks'
    subprocess.run(['/opt/swift/usr/bin/swiftc', '-swift-version', '6',
                    str(ROOT / 'Sources/Plush/StreamSupport.swift'),
                    str(ROOT / 'Sources/Plush/StreamPlaylist.swift'),
                    str(adapted_plan), str(ROOT / 'Sources/Plush/DownloadSize.swift'),
                    str(ROOT / 'Sources/Plush/DownloadDiagnostics.swift'),
                    str(ROOT / 'Sources/Plush/DownloadTransfer.swift'),
                    str(ROOT / 'Sources/Plush/DownloadEvent.swift'), str(ROOT / 'Sources/Plush/DownloadPlayback.swift'),
                    str(ROOT / 'Sources/Plush/DownloadRecovery.swift'), str(ROOT / 'Sources/Plush/DownloadStorage.swift'), str(adapted),
                    str(ROOT / 'Verification/DownloadManagerFixture.swift'), '-o', str(executable)], check=True)
    server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        storage_only = '--documents-only' in sys.argv
        subprocess.run([str(executable), str(folder / 'downloads'), str(server.server_port)] + (['--documents-only'] if storage_only else []), check=True, timeout=120)
        if storage_only:
            sys.exit(0)
        assert counts['transient', '/seg8.ts', 1] == 3, counts
        for scenario in ['expiry', 'exhausted', 'exhausted-relaunch', 'relaunch']:
            assert counts[scenario, '/seg0.ts', 2] == 0, f'{scenario}: redownloaded a compatible saved segment'
            assert counts[scenario, '/seg8.ts', 2] > 0, f'{scenario}: did not use fresh signed URL'
        assert counts['rotated-key', '/seg0.ts', 2] > 0, 'Reused encrypted media after key rotation'
        for scenario in ['ranges', 'ranges-ignored']:
            assert sorted(ranges[scenario]) == sorted(['bytes=0-63', 'bytes=64-251', 'bytes=252-439']), ranges
        print('PASS: HTTP request counts prove retries, fresh signing, saved segment reuse, and safe restart after key rotation')
        print('PASS: actual 206 ranges and ignored-Range 200 responses save exact declared bytes')
        for scenario in ['partial', 'partial-restart', 'partial-relaunch', 'partial-expiry']:
            assert ranges[scenario][0] == '' and all(r == 'bytes=376-' for r in ranges[scenario][1:]), ranges
        assert counts['partial-expiry', '/seg8.ts', 2] > 0, counts
        print('PASS: ordinary 206, resumed append offsets, 200 restart, partial relaunch and refresh reuse, and exact file contents')
    finally:
        server.shutdown()
