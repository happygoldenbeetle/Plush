import test from 'node:test';
import assert from 'node:assert/strict';
import worker, { createSession, prepare, maintain, validateSession, usable, ORIGIN, USER_AGENT } from '../src/index.js';

const epoch = 978307200;
test('bootstrap retains first party cookies, ignores ad redirects and reuses issued expiry', async () => {
  let polls = 0, requests = 0;
  const session = await createSession({ sleep: async () => {}, fetcher: async (url, options) => {
    requests++;
    assert.equal(options.redirect, 'manual');
    assert.equal(options.headers['User-Agent'], USER_AGENT);
    if (url.includes('/mobile/home')) return new Response('<body data-addhash="fixture"><script>var Qury="token";var Vsite2="userver";</script>', { headers: { 'Set-Cookie': 'addhash=fixture; Path=/' } });
    if (url.startsWith('https://userver.')) {
      assert.equal(options.headers.Cookie, undefined);
      assert.equal(new URL(url).searchParams.get('token'), 'fixture');
      return new Response('', { status: 301, headers: { Location: 'https://ads.invalid/never-follow' } });
    }
    assert.match(options.headers.Cookie, /addhash=fixture/);
    assert.equal(options.body, 'verify=fixture');
    polls++;
    return Response.json({ statusup: polls === 2 ? 'All Done' : 'Waiting' }, {
      headers: polls === 2 ? { 'Set-Cookie': 't_hash_t=issued::valid; Max-Age=43200; Path=/; Secure' } : {},
    });
  }});
  assert.equal(requests, 4);
  assert.equal(session.origin, ORIGIN);
  assert.equal(session.userAgent, USER_AGENT);
  assert.equal(usable(session), true);
  assert.ok(session.expires + epoch <= Date.now() / 1000 + 43201);
  assert.equal(session.cookies.find(item => item.name === 't_hash_t').secure, true);
  assert.equal(usable({ ...session, expires: Date.now() / 1000 - epoch - 1 }), false);
  assert.equal(usable({ ...session, origin: 'https://attacker.invalid' }), false);
});

test('an upstream verification page is not accepted as a session', async () => {
  await assert.rejects(createSession({ fetcher: async () => new Response('<title>Just a moment</title>'), sleep: async () => {} }), /bootstrap-unavailable/);
});

test('failure does not overwrite a previously prepared session', async () => {
  let writes = 0;
  await assert.rejects(prepare({ SESSIONS: { put: () => { writes++; } } }, { fetcher: async () => { throw new Error('offline'); } }));
  assert.equal(writes, 0);
});

test('admin endpoints still deny guest access without reading stored values', async () => {
  const env = { ADMIN_KEY: 'fixture-secret', SESSIONS: { get: () => { throw new Error('must authenticate before reading'); } } };
  for (const path of ['/admin/session', '/admin/prepare']) {
    const result = await worker.fetch(new Request(`https://worker.example${path}`), env);
    assert.equal(result.status, 401);
    assert.equal(result.headers.get('Cache-Control'), 'no-store');
    assert.deepEqual(await result.json(), { error: 'unauthenticated' });
  }
});

test('guests fetch a prepared session without account tokens or starting verification', async () => {
  const session = { origin: ORIGIN, userAgent: USER_AGENT, expires: Date.now() / 1000 - epoch + 3600,
    cookies: [{ name: 't_hash_t', value: 'issued-fixture', domain: 'net52.cc', expires: null }] };
  let reads = 0, writes = 0;
  const env = {
    SESSION_LIMITER: { limit: async ({ key }) => { assert.equal(key, 'session:192.0.2.1'); return { success: true }; } },
    SESSIONS: { get: async () => { reads++; return session; }, put: () => { writes++; } },
  };
  const result = await worker.fetch(new Request('https://worker.example/v1/session', { headers: { 'CF-Connecting-IP': '192.0.2.1' } }), env);
  assert.equal(result.status, 200);
  assert.equal(result.headers.get('Cache-Control'), 'no-store');
  assert.deepEqual(await result.json(), session);
  assert.equal(reads, 1);
  assert.equal(writes, 0);
  assert.equal((await worker.fetch(new Request('https://worker.example/v1/session', { method: 'POST' }), env)).status, 404);
});

test('rate limits block excess guest reads before accessing KV', async () => {
  const env = {
    SESSION_LIMITER: { limit: async () => ({ success: false }) },
    SESSIONS: { get: () => { throw new Error('must limit before reading'); } },
  };
  const result = await worker.fetch(new Request('https://worker.example/v1/session'), env);
  assert.equal(result.status, 429);
});

test('missing prepared sessions fail promptly instead of starting guest verification', async () => {
  const env = { SESSION_LIMITER: { limit: async () => ({ success: true }) }, SESSIONS: { get: async () => null } };
  const result = await worker.fetch(new Request('https://worker.example/v1/session'), env);
  assert.equal(result.status, 503);
});

function readySession() {
  return { origin: ORIGIN, userAgent: USER_AGENT, expires: Date.now() / 1000 - epoch + 43200,
    cookies: [{ name: 't_hash_t', value: 'issued-fixture', domain: 'net52.cc', expires: null }] };
}

test('scheduled validation checks signed HLS metadata without fetching video', async () => {
  const requests = [];
  assert.equal(await validateSession(readySession(), { fetcher: async (url, options) => {
    requests.push(url);
    assert.match(options.headers.Cookie, /t_hash_t=issued-fixture/);
    assert.equal(options.redirect, 'manual');
    if (url.includes('/playlist.php')) return Response.json([{ sources: [{ label: 'Mid HD', file: '/mobile/hls/check.m3u8' }] }]);
    assert.equal(url, ORIGIN + '/mobile/hls/check.m3u8');
    return new Response('#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=400000\nhttps://cdn.example/video.m3u8\n');
  } }), true);
  assert.equal(requests.length, 2);
});

test('unexpired cookies with rejected, placeholder or foreign streams fail validation', async () => {
  for (const result of [
    () => new Response('', { status: 403 }),
    () => new Response('<html>Verification required</html>'),
    () => Response.json([{ sources: [{ file: '/mobile/hls/check.m3u8?in=unknown::kp' }] }]),
    () => Response.json([{ sources: [{ file: 'https://foreign.example/mobile/hls/check.m3u8' }] }]),
  ]) {
    let calls = 0;
    assert.equal(await validateSession(readySession(), { fetcher: async () => { calls++; return result(); } }), false);
    assert.equal(calls, 1);
  }
});

test('invalid signed roots fail validation even when the playlist returned a URL', async () => {
  assert.equal(await validateSession(readySession(), { fetcher: async url => url.includes('/playlist.php')
    ? Response.json([{ sources: [{ file: '/mobile/hls/check.m3u8' }] }])
    : new Response('#EXTM3U\nhttps://cdn.example/video.m3u8?in=unknown%3A%3Akp\n') }), false);
});

test('scheduled health checks retain accepted sessions without repeating verification or writing KV', async () => {
  const session = readySession();
  const result = await maintain({ SESSIONS: { get: async () => session, put: () => { throw Error('no write expected'); } } }, {
    fetcher: async url => url.includes('/playlist.php')
      ? Response.json([{ sources: [{ file: '/mobile/hls/check.m3u8' }] }]) : new Response('#EXTM3U\nhttps://cdn.example/video.m3u8\n'),
  });
  assert.equal(result, session);
});

test('newly issued but rejected sessions never replace a cached session', async () => {
  let writes = 0;
  await assert.rejects(prepare({ SESSIONS: { put: () => { writes++; } } }, {
    sleep: async () => {}, fetcher: async url => {
      if (url.includes('/mobile/home')) return new Response('<body data-addhash="fixture"><script>var Qury="token";var Vsite2="userver";</script>');
      if (url.startsWith('https://userver.')) return new Response('', { status: 301 });
      if (url.includes('/verify2.php')) return Response.json({ statusup: 'All Done' }, { headers: { 'Set-Cookie': 't_hash_t=bad; Max-Age=43200; Path=/' } });
      return Response.json([{ sources: [{ file: '/mobile/hls/check.m3u8?in=unknown::kp' }] }]);
    },
  }), /prepared-session-rejected/);
  assert.equal(writes, 0);
});

test('scheduled health check replaces a rejected unexpired session with validated cookies', async () => {
  const old = readySession(); old.cookies[0].value = 'revoked-fixture'; let saved;
  const fresh = await maintain({ SESSIONS: { get: async () => old, put: async (_key, value) => { saved = JSON.parse(value); } } }, {
    sleep: async () => {}, fetcher: async (url, options) => {
      if (url.includes('/mobile/home')) return new Response('<body data-addhash="fixture"><script>var Qury="token";var Vsite2="userver";</script>');
      if (url.startsWith('https://userver.')) return new Response('', { status: 301 });
      if (url.includes('/verify2.php')) return Response.json({ statusup: 'All Done' }, { headers: { 'Set-Cookie': 't_hash_t=fresh-fixture; Max-Age=43200; Path=/' } });
      if (url.includes('/playlist.php')) return options.headers.Cookie.includes('revoked-fixture')
        ? Response.json([{ sources: [{ file: '/mobile/hls/check.m3u8?in=unknown::kp' }] }])
        : Response.json([{ sources: [{ file: '/mobile/hls/check.m3u8' }] }]);
      return new Response('#EXTM3U\nhttps://cdn.example/video.m3u8\n');
    },
  });
  assert.equal(fresh.cookies.find(item => item.name === 't_hash_t').value, 'fresh-fixture');
  assert.deepEqual(saved, fresh);
});

test('a handshake behind a Cloudflare check is reported as such', async () => {
  await assert.rejects(createSession({ sleep: async () => {}, fetcher: async url => url.includes('/mobile/home')
    ? new Response('<body data-addhash="fixture"><script>var Qury="token";var Vsite2="userver";</script>')
    : new Response('<title>Just a moment...</title>', { status: 403 }) }), /handshake-unavailable/);
});

test('browser routes come from KV, falling back to the built-in list', async () => {
  const { DEFAULT_BROWSER_ROUTES, BROWSER_ROUTES_KEY } = await import('../src/index.js');
  const ask = env => worker.fetch(new Request('https://worker.test/v1/browser-routes'), env).then(r => r.json());
  assert.deepEqual(await ask({ SESSIONS: { get: async () => null } }), DEFAULT_BROWSER_ROUTES);
  assert.deepEqual(await ask({ SESSIONS: { get: async () => ({ webHosts: 3 }) } }), DEFAULT_BROWSER_ROUTES);
  const stored = { webHosts: ['net99.cc'], webPaths: ['/'], webPathPatterns: [], extra: [], other: 'dropped' };
  let key;
  const result = await ask({ SESSIONS: { get: async name => { key = name; return stored; } } });
  assert.equal(key, BROWSER_ROUTES_KEY);
  assert.deepEqual(result, { webHosts: ['net99.cc'], webPaths: ['/'], webPathPatterns: [], extra: [] });
  assert.ok(new RegExp(DEFAULT_BROWSER_ROUTES.webPathPatterns[0]).test('/login_2001:df6:85c0:575:8ca:4591:f7bd:1773'));
  assert.ok(new RegExp(DEFAULT_BROWSER_ROUTES.webPathPatterns[0]).test('/login_192-0-2-1'));
  assert.ok(!new RegExp(DEFAULT_BROWSER_ROUTES.webPathPatterns[0]).test('/login_ad-redirect'));
});
