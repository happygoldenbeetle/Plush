import test from 'node:test';
import assert from 'node:assert/strict';
import worker, { createSession, prepare, usable, ORIGIN, USER_AGENT } from '../src/index.js';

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
