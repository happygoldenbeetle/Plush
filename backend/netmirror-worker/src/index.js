// Only prepares anonymous provider sessions. Video never passes through this Worker.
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
  await request(`https://${server}.net52.cc/?${new URLSearchParams({ [parameter]: hash, a: 'y', t: String(now()) })}`);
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
    await env.SESSIONS.put(SESSION_KEY, JSON.stringify(session), { expirationTtl: Math.max(60, Math.floor(session.expires + SWIFT_EPOCH - Date.now() / 1000 - 60)) });
    return session;
  })();
  try { return await refreshTask; } finally { refreshTask = undefined; }
}

export default {
  async fetch(request, env) {
    const path = new URL(request.url).pathname;
    if (path === '/health' && request.method === 'GET') return response(200, { ok: true });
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
          const code = ['bootstrap-unavailable', 'upstream-unavailable', 'verification-timeout', 'upstream-response-too-large'].includes(error.message) ? error.message : 'network-failure';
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
    try { await prepare(env); console.log('NetMirror session prepared'); }
    catch { console.error('NetMirror session preparation failed'); }
  },
};
