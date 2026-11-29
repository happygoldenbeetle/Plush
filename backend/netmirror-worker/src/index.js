// Prepares anonymous sessions and rebuilds playlist metadata. Video is never proxied.
import { rebuild, validateRebuild } from './rebuild.js';
export const ORIGIN = 'https://net52.cc';
export const USER_AGENT = 'Mozilla/5.0 (Linux; Android 12; RMX2117 Build/SP1A.210812.016; wv) AppleWebKit/537.36 (KHTML, like Gecko) Version/4.0 Chrome/147.0.7727.55 Mobile Safari/537.36 /OS.Gatu v3.0';
const APP_ID = 'app.netmirror.netmirrornew';
const SESSION_KEY = 'native-session-v1';
const SWIFT_EPOCH = 978307200;
let refreshTask;

function response(status, value) {
  return Response.json(value, { status, headers: { 'Cache-Control': 'no-store', 'X-Content-Type-Options': 'nosniff' } });
}

export function usable(session, now = Date.now()) {
  const seconds = now / 1000 - SWIFT_EPOCH;
  return session?.origin === ORIGIN && session.userAgent === USER_AGENT &&
    Number.isFinite(session.expires) && session.expires > seconds + 60 && session.expires <= seconds + 43200 &&
    Array.isArray(session.cookies) && session.cookies.some(item => item.name === 't_hash_t' && item.value &&
      item.domain.replace(/^\./, '') === 'net52.cc' && (item.expires == null || item.expires > seconds));
}

async function readText(result, limit = 65536) {
  if (!result.body) return '';
  const reader = result.body.getReader(), decoder = new TextDecoder();
  let text = '', size = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) return text + decoder.decode();
      size += value.byteLength;
      if (size > limit) throw new Error('upstream-response-too-large');
      text += decoder.decode(value, { stream: true });
    }
  } finally { await reader.cancel().catch(() => {}); }
}

export async function createSession({ fetcher = fetch, sleep = ms => new Promise(resolve => setTimeout(resolve, ms)), now = () => Date.now() } = {}) {
  const cookies = new Map();
  async function request(url, form) {
    const headers = { 'User-Agent': USER_AGENT, 'X-Requested-With': APP_ID, Referer: `${ORIGIN}/mobile/home?app=1`, Accept: '*/*' };
    if (new URL(url).hostname === 'net52.cc') {
      headers.Cookie = [...cookies.values()].map(item => `${item.name}=${item.value}`).concat(['ott=nf', 'hd=on']).join('; ');
    }
    if (form) { headers['X-Requested-With'] = 'XMLHttpRequest'; headers['Content-Type'] = 'application/x-www-form-urlencoded'; }
    const result = await fetcher(url, { headers, method: form ? 'POST' : 'GET',
      body: form ? new URLSearchParams(form).toString() : undefined, redirect: 'manual', signal: AbortSignal.timeout(12000) });
    if (new URL(url).hostname === 'net52.cc') {
      const values = result.headers.getSetCookie?.() ?? result.headers.getAll?.('Set-Cookie') ?? [];
      for (const value of values) {
        const [pair, ...attributes] = value.split(';').map(part => part.trim()), equal = pair.indexOf('=');
        if (equal < 1) continue;
        const item = { name: pair.slice(0, equal), value: pair.slice(equal + 1), domain: 'net52.cc', path: '/', secure: false, expires: null };
        if (!/^[a-zA-Z0-9_]+$/.test(item.name) || /[\r\n]/.test(item.value)) continue;
        const attrs = new Map(attributes.map(part => { const i = part.indexOf('='); return [part.slice(0, i < 0 ? undefined : i).toLowerCase(), i < 0 ? '' : part.slice(i + 1)]; }));
        item.domain = attrs.get('domain') || item.domain; item.path = attrs.get('path') || '/'; item.secure = attrs.has('secure');
        if (item.domain.replace(/^\./, '') !== 'net52.cc') continue;
        const maxAge = attrs.get('max-age'), expires = attrs.get('expires');
        if (maxAge != null && Number.isFinite(Number(maxAge))) item.expires = now() / 1000 + Number(maxAge) - SWIFT_EPOCH;
        else if (expires && Number.isFinite(Date.parse(expires))) item.expires = Date.parse(expires) / 1000 - SWIFT_EPOCH;
        cookies.set(item.name, item);
      }
    }
    if (result.status >= 300 && result.status < 400) { await result.body?.cancel(); return ''; }
    if (!result.ok) { await result.body?.cancel(); throw new Error('upstream-unavailable'); }
    return readText(result);
  }
  const home = await request(`${ORIGIN}/mobile/home?app=1`);
  const hash = /data-addhash\s*=\s*["']([^"']+)/.exec(home)?.[1];
  const parameter = /\bQury\s*=\s*["']([^"']+)/.exec(home)?.[1];
  const server = /\bVsite2\s*=\s*["']([^"']+)/.exec(home)?.[1];
  if (!hash || !parameter || !/^[a-zA-Z0-9-]+$/.test(server ?? '')) throw new Error('bootstrap-unavailable');
  const handshake = `https://${server}.net52.cc/?${new URLSearchParams({ [parameter]: hash, a: 'y', t: String(now()) })}`;
  // A refusal here (such as a Cloudflare check) is reported apart from the home page failing.
  try { await request(handshake); }
  catch (error) { throw error.message === 'upstream-unavailable' ? new Error('handshake-unavailable') : error; }
  for (let attempt = 0; attempt < 12; attempt++) {
    await sleep(4000);
    const result = JSON.parse(await request(`${ORIGIN}/mobile/verify2.php`, { verify: hash }));
    const issued = cookies.get('t_hash_t'), seconds = now() / 1000 - SWIFT_EPOCH;
    if (result.statusup === 'All Done' && issued) {
      const session = { origin: ORIGIN, userAgent: USER_AGENT, expires: Math.min(issued.expires ?? seconds + 43200, seconds + 43200), cookies: [...cookies.values()] };
      if (usable(session, now())) return session;
    }
  }
  throw new Error('verification-timeout');
}

export async function prepare(env, options) {
  if (refreshTask) return refreshTask;
  refreshTask = (async () => {
    const session = await createSession(options);
    if (!await validateSession(session, options)) throw new Error('prepared-session-rejected');
    await env.SESSIONS.put(SESSION_KEY, JSON.stringify(session), { expirationTtl: Math.max(60, Math.floor(session.expires + SWIFT_EPOCH - Date.now() / 1000 - 60)) });
    return session;
  })();
  try { return await refreshTask; } finally { refreshTask = undefined; }
}

// Cookie expiry alone does not mean NetMirror still accepts a session. Check small
// metadata documents on the schedule, never video and never in the guest read path.
export async function validateSession(session, { fetcher = fetch } = {}) {
  if (!usable(session)) return false;
  const cookie = session.cookies.filter(item => !['ott', 'hd'].includes(item.name))
    .map(item => `${item.name}=${item.value}`).concat(['ott=nf', 'hd=on']).join('; ');
  const headers = { 'User-Agent': USER_AGENT, 'X-Requested-With': APP_ID, Cookie: cookie,
    Referer: `${ORIGIN}/mobile/home?app=1`, Accept: '*/*' };
  async function text(url) {
    const result = await fetcher(url, { headers, redirect: 'manual', signal: AbortSignal.timeout(12000) });
    if ([301, 302, 303, 307, 308, 401, 403].includes(result.status)) { await result.body?.cancel(); return ''; }
    if (!result.ok) { await result.body?.cancel(); throw new Error('validation-upstream-unavailable'); }
    return readText(result);
  }
  const stamp = Math.floor(Date.now() / 1000);
  const body = await text(`${ORIGIN}/mobile/playlist.php?id=950149&tm=${stamp}&t=${stamp}`);
  let playlist;
  try { playlist = JSON.parse(body); } catch { return false; }
  const sources = Array.isArray(playlist) ? playlist.flatMap(item => item.sources ?? []) : [];
  const source = sources.find(item => /720|Mid/i.test(`${item.label} ${item.file}`)) ?? sources[0];
  if (!source?.file || /unknown(?:::|%3a%3a)/i.test(source.file)) return false;
  const url = new URL(source.file.replaceAll('\\', ''), ORIGIN);
  // Never forward the session to another origin, including provider supplied redirects.
  if (url.origin !== ORIGIN || !url.pathname.startsWith('/mobile/hls/')) return false;
  const master = await text(url.href);
  return master.trimStart().startsWith('#EXTM3U') && !/unknown(?:::|%3a%3a)/i.test(master);
}

export async function maintain(env, options) {
  const session = await env.SESSIONS.get(SESSION_KEY, 'json');
  const remaining = session?.expires + SWIFT_EPOCH - Date.now() / 1000;
  if (usable(session) && remaining > 6 * 3600 && await validateSession(session, options)) return session;
  return prepare(env, options);
}

// The addresses Plush's in-app NetMirror check may open. Change them without a new app build:
//   npx wrangler kv key put --binding SESSIONS --remote browser-routes-v1 "$(cat routes.json)"
// The app checks the shape and keeps its last copy if this is missing or malformed.
export const BROWSER_ROUTES_KEY = 'browser-routes-v1';
export const DEFAULT_BROWSER_ROUTES = {
  webHosts: ['net77.cc', 'net11.cc'],
  webPaths: ['', '/', '/home', '/verify2', '/playlist.php', '/login-status'],
  webPathPatterns: ['^/login_[0-9A-Fa-f:.\\-]{3,45}$'],
  extra: ['https://accounts.google.com/', 'https://accounts.google.com.pk/accounts/',
    'https://accounts.youtube.com/accounts/', 'https://net52.cc/move.php'],
};

export async function browserRoutes(env) {
  const stored = await env.SESSIONS.get(BROWSER_ROUTES_KEY, 'json').catch(() => null);
  const lists = ['webHosts', 'webPaths', 'webPathPatterns', 'extra'];
  return stored && lists.every(name => Array.isArray(stored[name]) && stored[name].every(item => typeof item === 'string'))
    ? Object.fromEntries(lists.map(name => [name, stored[name]])) : DEFAULT_BROWSER_ROUTES;
}

export default {
  async fetch(request, env) {
    const path = new URL(request.url).pathname;
    if (path === '/health' && request.method === 'GET') return response(200, { ok: true });
    if (path === '/v1/browser-routes' && request.method === 'GET') return response(200, await browserRoutes(env));
    if (path === '/v1/rebuild' && request.method === 'POST') {
      const { success } = await env.REBUILD_LIMITER.limit({ key: `rebuild:${request.headers.get('CF-Connecting-IP') || 'unknown'}` });
      if (!success) return response(429, { error: 'too-many-requests' });
      if (request.headers.get('Content-Type')?.split(';')[0] !== 'application/json') return response(415, { error: 'json-required' });
      if (Number(request.headers.get('Content-Length')) > 128 * 1024) return response(413, { error: 'manifest-too-large' });
      let input;
      try { input = JSON.parse(await readText(request, 128 * 1024)); validateRebuild(input); }
      catch { return response(400, { error: 'invalid-manifest' }); }
      try { return response(200, await rebuild(input, { signal: AbortSignal.timeout(8000) })); }
      catch (error) {
        const code = ['cdn-unavailable', 'audio-unavailable', 'invalid-video', 'video-unavailable', 'timeline-too-large',
          'incomplete-video', 'rebuild-budget-exceeded', 'rebuild-timeout', 'upstream-response-too-large'].includes(error.message)
          ? error.message : 'rebuild-unavailable';
        return response(502, { error: code });
      }
    }
    if (path === '/v1/session' && request.method === 'GET') {
      // Guest access is read-only: it cannot initiate verification or modify the stored session.
      const { success } = await env.SESSION_LIMITER.limit({ key: `session:${request.headers.get('CF-Connecting-IP') || 'unknown'}` });
      if (!success) return response(429, { error: 'too-many-requests' });
      const session = await env.SESSIONS.get(SESSION_KEY, 'json');
      if (!usable(session)) return response(503, { error: 'session-not-ready' });
      return response(200, session);
    }
    // Bootstrap/debug access is a separate server-side secret, never embedded in the app.
    if (path.startsWith('/admin/')) {
      if (!env.ADMIN_KEY || request.headers.get('Authorization') !== `Bearer ${env.ADMIN_KEY}`) return response(401, { error: 'unauthenticated' });
      if (path === '/admin/prepare' && request.method === 'POST') {
        try { const session = await prepare(env); return response(200, { ready: true, expires: session.expires }); }
        catch (error) {
          const code = ['bootstrap-unavailable', 'upstream-unavailable', 'verification-timeout', 'upstream-response-too-large', 'prepared-session-rejected', 'validation-upstream-unavailable',
            'handshake-unavailable'].includes(error.message) ? error.message : 'network-failure';
          return response(502, { error: 'preparation-failed', code });
        }
      }
      if (path === '/admin/session' && request.method === 'GET') {
        const session = await env.SESSIONS.get(SESSION_KEY, 'json');
        return usable(session) ? response(200, session) : response(503, { error: 'session-not-ready' });
      }
    }
    return response(404, { error: 'not-found' });
  },
  async scheduled(_event, env) {
    try { await maintain(env); console.log('NetMirror session checked and ready'); }
    catch { console.error('NetMirror session preparation failed'); }
  },
};
