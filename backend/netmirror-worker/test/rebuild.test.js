import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/index.js';
import { rebuild, validateRebuild } from '../src/rebuild.js';

const root = 'https://f6.freecdn4.top/s26.freecdn51.top/files/81257205';
function input() {
  return { id: '81257205', catalog: 'nf', master: '#EXTM3U\n' +
    `#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aac",LANGUAGE="eng",NAME="English",DEFAULT=YES,URI="${root}/a/0/0.m3u8"\n` +
    `#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aac",LANGUAGE="hin",NAME="Hindi",DEFAULT=NO,URI="${root}/a/1/1.m3u8"\n` +
    '#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",LANGUAGE="en",NAME="English",URI="https://subscdn.top/subs/81257205/en.m3u8"\n' +
    '#EXT-X-STREAM-INF:BANDWIDTH=1000000\nhttps://s20.freecdn1.top/files/220884/720p/dummy.m3u8?in=unknown::kp\n' };
}
function upstream({ count = 65, badVideo = false, blocked = false } = {}) {
  let active = 0, maximum = 0, requests = 0;
  const fetcher = async (address, options) => {
    requests++; active++; maximum = Math.max(maximum, active);
    try {
      await new Promise(resolve => setTimeout(resolve, 1));
      assert.equal(options.redirect, 'manual');
      assert.equal(options.headers.Cookie, undefined);
      assert.equal(options.headers.Authorization, undefined);
      assert.ok(address.startsWith(root + '/'));
      if (blocked) return new Response('blocked', { status: 403 });
      if (address.endsWith('.m3u8')) {
        assert.equal(options.headers.Range, undefined);
        return new Response('#EXTM3U\n' + Array.from({ length: 64 }, (_, index) => `#EXTINF:10,\n4196_${String(index).padStart(3, '0')}.js`).join('\n') + '\n#EXT-X-ENDLIST\n');
      }
      assert.equal(options.headers.Range, 'bytes=0-1023');
      const match = /\/(480|720|1080)p\/4196_([0-9]+)\.jpg$/.exec(address);
      assert.ok(match);
      if (Number(match[2]) >= count) return new Response('', { status: 404 });
      if (badVideo) return new Response('<html>not video</html>');
      const bytes = new Uint8Array(1024); bytes[0] = bytes[188] = bytes[376] = 71;
      return new Response(bytes, { status: 206 });
    } finally { active--; }
  };
  return { fetcher, counts: () => ({ maximum, requests }) };
}

test('cloud rebuild retains audio/subtitles and independently verifies real video end with bounded parallel probes', async () => {
  const fixture = upstream(), source = await rebuild(input(), fixture);
  assert.equal(source.duration, 650);
  assert.deepEqual(source.qualities.map(item => item.height), [480, 720, 1080]);
  assert.match(source.master, /LANGUAGE="eng"/);
  assert.match(source.master, /LANGUAGE="hin"/);
  assert.match(source.master, /SUBTITLES="subs"/);
  assert.doesNotMatch(JSON.stringify(source), /unknown::|220884/);
  for (const quality of source.qualities) {
    assert.match(quality.master, /TYPE=AUDIO/);
    const video = source.playlists[`https://plush.invalid/netmirror/nf/81257205/${quality.height}-video.m3u8`];
    assert.equal((video.match(/#EXTINF:/g) ?? []).length, 65);
    assert.match(video, /#EXT-X-ENDLIST\n$/);
    assert.match(video, /4196_064\.jpg/); assert.doesNotMatch(video, /4196_065\.jpg/);
  }
  assert.ok(fixture.counts().maximum > 1 && fixture.counts().maximum <= 4);
  assert.ok(fixture.counts().requests <= 48);
});

test('arbitrary hosts, local addresses, foreign content IDs and oversized manifests are rejected before any upstream request', () => {
  const source = input();
  for (const value of ['http://127.0.0.1/', 'https://f6.freecdn4.top.attacker.invalid/', 'https://attacker.invalid/', 'https://u:p@f6.freecdn4.top/']) {
    assert.throws(() => validateRebuild({ ...source, master: source.master.replace(root + '/', value) }), /invalid-manifest/);
  }
  assert.throws(() => validateRebuild({ ...source, id: '950149' }), /invalid-manifest/);
  assert.throws(() => validateRebuild({ ...source, id: 81257205 }), /invalid-manifest/);
  assert.throws(() => validateRebuild({ ...source, master: '#EXTM3U\n' + 'x'.repeat(130000) }), /invalid-manifest/);
});

test('parallel audio-neighbor checks and distant video-end search both retain the exact segment count', async () => {
  for (const count of [63, 64, 65, 200]) {
    const result = await rebuild(input(), upstream({ count }));
    assert.equal(result.duration, count * 10);
    assert.equal(result.playlists['https://plush.invalid/netmirror/nf/81257205/720-video.m3u8'].match(/#EXTINF:/g).length, count);
  }
});

test('HTTP refusals and HTML cannot masquerade as a missing video end', async () => {
  await assert.rejects(rebuild(input(), upstream({ blocked: true })), /audio-unavailable/);
  await assert.rejects(rebuild(input(), upstream({ badVideo: true })), /invalid-video/);
  await assert.rejects(rebuild(input(), upstream({ count: 10 })), /incomplete-video/);
});

test('rebuild endpoint limits requests and validates body before upstream access', async () => {
  const url = 'https://worker.example/v1/rebuild';
  let checks = 0;
  const env = { REBUILD_LIMITER: { limit: async () => { checks++; return { success: true }; } } };
  const invalid = await worker.fetch(new Request(url, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: '{}' }), env);
  assert.equal(invalid.status, 400);
  const limited = await worker.fetch(new Request(url, { method: 'POST' }), { REBUILD_LIMITER: { limit: async () => ({ success: false }) } });
  assert.equal(limited.status, 429); assert.equal(checks, 1);
});
