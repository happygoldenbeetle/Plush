"""Run in WSL: python3 Verification/MangaSourceFixture.py. No external network needed."""
import json
from pathlib import Path
import subprocess
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

ROOT = Path(__file__).resolve().parents[1]
MANGA = '11111111-1111-4111-8111-111111111111'


def cid(number):
    return f'00000000-0000-4000-8000-{number:012d}'


def title(mapped=True):
    return {'id': MANGA if mapped else cid(100), 'attributes': {
        'title': {'ja-ro': 'Fixture Manga'}, 'altTitles': [{'en': 'Fixture Manga'}],
        'links': {'kt': '42', 'mal': '77'} if mapped else {},
        'year': 2020, 'originalLanguage': 'ja', 'contentRating': 'safe'}}


def chapter(number, **overrides):
    attrs = {'title': None, 'chapter': str(number), 'volume': '1', 'pages': 2,
             'translatedLanguage': 'en', 'publishAt': '2020-01-01T00:00:00+00:00',
             'readableAt': '2020-01-01T00:00:00.000Z', 'externalUrl': None, 'isUnavailable': False}
    attrs.update(overrides)
    return {'id': cid(number), 'attributes': attrs, 'relationships': [
        {'id': MANGA, 'type': 'manga'},
        {'id': cid(99), 'type': 'scanlation_group', 'attributes': {'name': 'Fixture Group'}}]}


ROWS = [chapter(1), chapter(1), chapter(3, translatedLanguage='ja'),
        chapter(4, chapter='1.5'), chapter(5, isUnavailable=True), chapter(6, pages=0),
        chapter(7, publishAt='2999-01-01T00:00:00Z'),
        chapter(8, pages=0, externalUrl='https://publisher.example/chapter/8'),
        chapter(9, readableAt='2999-01-01T00:00:00Z'), chapter(2)]


class Handler(BaseHTTPRequestHandler):
    deliveries = 0

    def log_message(self, *_):
        pass

    def do_GET(self):
        parsed = urlparse(self.path)
        q = parse_qs(parsed.query)
        assert self.headers.get('User-Agent', '').startswith('Velvet/'), 'Missing app identification'
        assert self.headers.get('Authorization') is None, 'Public API must not send auth'
        status, extra = 200, {}
        if parsed.path == '/manga':
            assert q['contentRating[]'] == ['safe', 'suggestive']
            name = q['title'][0]
            offset = int(q['offset'][0])
            data = [] if name == 'Missing Manga' else [title()]
            total = len(data)
            if name == 'Paged Manga':
                data, total = [title(mapped=offset > 0)], 2
            if name == 'Broken Manga':
                status = 503
            if name == 'Rate Manga':
                status, extra = 429, {'Retry-After': '60'}
            body = {'result': 'ok', 'data': data, 'offset': offset, 'limit': 100, 'total': total}
        elif parsed.path == f'/manga/{MANGA}/feed':
            assert q['translatedLanguage[]'] == ['en']
            assert q['includeUnavailable'] == ['0'] and q['includeFuturePublishAt'] == ['0']
            assert q['order[volume]'] == ['asc'] and q['order[chapter]'] == ['asc']
            assert q['includes[]'] == ['scanlation_group']
            offset = int(q['offset'][0])
            body = {'result': 'ok', 'data': ROWS[offset:offset + 3], 'offset': offset, 'limit': 3, 'total': len(ROWS)}
        elif parsed.path.startswith('/at-home/server/'):
            assert q['forcePort443'] == ['true']
            Handler.deliveries += 1
            token = 'signed-token' if Handler.deliveries == 1 else 'new-token'
            body = {'result': 'ok', 'baseUrl': f'https://cdn.example/{token}', 'chapter': {
                'hash': 'hash', 'data': ['10.png', '2.png'],
                'dataSaver': [] if parsed.path.endswith(cid(4)) else ['10.jpg', '2.jpg']}}
        else:
            status, body = 404, {}
        payload = json.dumps(body).encode()
        self.send_response(status)
        for name, value in extra.items():
            self.send_header(name, value)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)


with tempfile.TemporaryDirectory(prefix='velvet-manga-', dir=ROOT / '.build') as temp:
    executable = Path(temp) / 'checks'
    sources = ['MangaSource', 'MangaDex', 'Kitsu']
    subprocess.run(['/opt/swift/usr/bin/swiftc', '-swift-version', '6',
                    *[str(ROOT / f'Sources/Velvet/{name}.swift') for name in sources],
                    str(ROOT / 'Verification/MangaSourceChecks.swift'), '-o', str(executable)], check=True)
    server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        subprocess.run([str(executable), f'http://127.0.0.1:{server.server_port}'], check=True)
    finally:
        server.shutdown()
    if '--live' in __import__('sys').argv:
        subprocess.run([str(executable), '--live'], check=True)
