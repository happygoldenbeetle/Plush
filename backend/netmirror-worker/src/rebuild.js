// LooStream's reconstruction method, as used by Plush build 315. No sessions or video proxy.
// Attribution: https://github.com/Loo-stick/loostream (MIT; see LICENSE-LooStream.txt).
export const CDN_HEADERS = {
  'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:136.0) Gecko/20100101 Firefox/136.0 /OS.GatuNewTV v1.0',
  Referer: 'https://net52.cc/', Accept: '*/*',
};
const CDN_HOST = /^(?:[sf][0-9]+\.)?freecdn[0-9]+\.top$/;

function fail(code) { throw new Error(code); }
function publicURL(value) {
  let url;
  try { url = new URL(value); } catch { fail('invalid-manifest'); }
  if (url.protocol !== 'https:' || url.username || url.password || url.port || url.hash) fail('invalid-manifest');
  return url;
}

export function validateRebuild(input) {
  if (!input || typeof input.id !== 'string' || !/^[0-9]{1,40}$/.test(input.id) || !['nf', 'pv', 'hs'].includes(input.catalog) ||
      typeof input.master !== 'string' || input.master.length > 128 * 1024 || !input.master.startsWith('#EXTM3U')) fail('invalid-manifest');
  const audio = [], subtitles = [];
  for (const raw of input.master.split(/\r?\n/)) {
    if (!raw.startsWith('#EXT-X-MEDIA:')) continue;
    const uri = /URI="([^"]+)"/.exec(raw)?.[1];
    if (!uri) continue;
    const url = publicURL(uri);
    let line = raw.replace(/LANGUAGE="([a-z]{2,3})(?:-[a-z]{2})?[^"\r\n]*"/i, (_, language) => `LANGUAGE="${language.toLowerCase()}"`);
    if (raw.includes('TYPE=SUBTITLES')) {
      if (!(CDN_HOST.test(url.hostname) || url.hostname === 'subscdn.top') || subtitles.length >= 32) fail('invalid-manifest');
      subtitles.push(line); continue;
    }
    if (!raw.includes('TYPE=AUDIO')) continue;
    // These are the only URLs the Worker may fetch. Client input cannot select arbitrary hosts/paths.
    if (!CDN_HOST.test(url.hostname) || url.search || !new RegExp(`^/(?:[sf][0-9]+\\.freecdn[0-9]+\\.top/)?files/${input.id}/a/[0-9]+/[0-9]+\\.m3u8$`).test(url.pathname) || audio.length >= 24) fail('invalid-manifest');
    if (!line.includes('AUTOSELECT=')) line += ',AUTOSELECT=YES';
    audio.push({ url: url.href, line });
  }
  if (!audio.length) fail('invalid-manifest');
  return { id: input.id, catalog: input.catalog, audio, subtitles };
}

async function read(result, limit, sample) {
  if (!result.body) return new Uint8Array();
  const reader = result.body.getReader(), chunks = [];
  let size = 0;
  try {
    while (true) {
      const { value, done } = await reader.read();
      if (done) break;
      if (!sample && size + value.length > limit) fail('upstream-response-too-large');
      const part = value.subarray(0, Math.max(0, limit - size));
      chunks.push(part); size += part.length;
      if (sample && size >= limit) break;
    }
  } finally { await reader.cancel().catch(() => {}); }
  const bytes = new Uint8Array(size); let offset = 0;
  for (const chunk of chunks) { bytes.set(chunk, offset); offset += chunk.length; }
  return bytes;
}

function pool(limit) {
  let active = 0; const waiting = [];
  return async work => {
    if (active >= limit) await new Promise(resolve => waiting.push(resolve));
    else active++;
    try { return await work(); }
    finally { if (waiting.length) waiting.shift()(); else active--; }
  };
}

export async function rebuild(input, { fetcher = fetch, signal } = {}) {
  const spec = validateRebuild(input), run = pool(4);
  let requests = 0;
  async function request(url, sample = false) {
    return run(async () => {
      if (signal?.aborted) fail('rebuild-timeout');
      if (++requests > 48) fail('rebuild-budget-exceeded');
      const timeout = AbortSignal.timeout(4000);
      const result = await fetcher(url, { headers: { ...CDN_HEADERS, ...(sample ? { Range: 'bytes=0-1023' } : {}) },
        redirect: 'manual', signal: signal ? AbortSignal.any([signal, timeout]) : timeout });
      if (sample && result.status === 404) { await result.body?.cancel(); return null; }
      if (!result.ok) { await result.body?.cancel(); fail('cdn-unavailable'); }
      return read(result, sample ? 1024 : 512 * 1024, sample);
    });
  }
  async function segmentExists(url) {
    const bytes = await request(url, true);
    if (bytes == null) return false;
    if (bytes.length <= 376 || bytes[0] !== 71 || bytes[188] !== 71 || bytes[376] !== 71) fail('invalid-video');
    return true;
  }
  const tracks = await Promise.all(spec.audio.map(async track => {
    try {
      const text = new TextDecoder('utf-8', { fatal: true }).decode(await request(track.url));
      const lines = text.split(/\r?\n/), durations = lines.filter(line => line.startsWith('#EXTINF:')).map(line => Number(line.slice(8).split(',')[0]));
      const segment = lines.find(line => line && !line.startsWith('#'));
      const prefix = /^([0-9]+)_[0-9]+\.js$/.exec(segment ?? '')?.[1];
      if (!text.startsWith('#EXTM3U') || !lines.includes('#EXT-X-ENDLIST') || !prefix || durations.length < 30 || durations.length > 10000 ||
          durations.some(value => !Number.isFinite(value) || value <= 0 || value > 30) || durations.reduce((a, b) => a + b, 0) <= 300) return null;
      // Embedded audio playlists may contain only their expected relative transport segments.
      for (const line of lines) if (line && !line.startsWith('#') && !new RegExp(`^${prefix}_[0-9]+\\.js$`).test(line)) return null;
      return { ...track, text, durations, prefix };
    } catch { return null; }
  }));
  const audio = tracks.filter(Boolean), reference = audio[0];
  if (!reference) fail('audio-unavailable');
  const cdn = reference.url.replace(/\/a\/[0-9]+\/[0-9]+\.m3u8$/, '');
  const segment = (height, index) => `${cdn}/${height}p/${reference.prefix}_${String(index).padStart(3, '0')}.jpg`;
  const first = await Promise.all([480, 720, 1080].map(async height => ({ height, exists: await segmentExists(segment(height, 0)) })));
  const heights = first.filter(item => item.exists).map(item => item.height);
  const chosen = heights.includes(720) ? 720 : heights[0];
  if (!chosen) fail('video-unavailable');
  const estimate = reference.durations.length;
  // Audio and video usually differ by at most one segment. Check that neighborhood
  // in one parallel batch before using dependent binary-search requests.
  const nearby = await Promise.all([estimate - 2, estimate - 1, estimate, estimate + 1].map(index => segmentExists(segment(chosen, index))));
  if (nearby.some((exists, index) => index > 0 && exists && !nearby[index - 1])) fail('incomplete-video');
  let low = 0, high = estimate - 2;
  const missing = nearby.indexOf(false);
  if (missing > 0) { low = estimate - 3 + missing; high = low + 1; }
  else if (missing === -1) {
    low = estimate + 1; high = Math.min(10000, estimate * 2);
    while (high < 10000) {
      if (!await segmentExists(segment(chosen, high))) break;
      low = high; high = Math.min(10000, high * 2);
    }
    if (high >= 10000) fail('timeline-too-large');
  }
  while (high - low > 1) {
    const middle = Math.floor((low + high) / 2);
    if (await segmentExists(segment(chosen, middle))) low = middle;
    else high = middle;
  }
  const count = high;
  if (count < 30) fail('incomplete-video');
  const validHeights = await Promise.all(heights.map(async height => {
    if (height === chosen) return height;
    const [last, after] = await Promise.all([segmentExists(segment(height, count - 1)), segmentExists(segment(height, count))]);
    return last && !after ? height : null;
  }));
  if (!await segmentExists(segment(chosen, Math.floor(count / 2)))) fail('incomplete-video');
  const average = reference.durations.reduce((a, b) => a + b, 0) / estimate;
  const root = `https://plush.invalid/netmirror/${spec.catalog}/${spec.id}/`;
  const playlists = {}, qualities = [];
  const compatible = audio.filter(track => track.prefix === reference.prefix && track.durations.length === estimate);
  for (const track of compatible) playlists[track.url] = track.text;
  const common = ['#EXTM3U', '#EXT-X-VERSION:3', ...compatible.map(track => track.line), ...spec.subtitles];
  const variants = [];
  for (const height of validHeights.filter(Boolean)) {
    const videoURL = `${root}${height}-video.m3u8`, url = `${root}${height}-master.m3u8`;
    const video = ['#EXTM3U', '#EXT-X-VERSION:3', '#EXT-X-PLAYLIST-TYPE:VOD', `#EXT-X-TARGETDURATION:${Math.max(12, Math.ceil(average))}`, '#EXT-X-MEDIA-SEQUENCE:0'];
    for (let index = 0; index < count; index++) video.push(`#EXTINF:${average.toFixed(6)},`, segment(height, index));
    playlists[videoURL] = video.join('\n') + '\n#EXT-X-ENDLIST\n';
    const resolution = height === 1080 ? '1920x1080' : height === 720 ? '1280x720' : '854x480';
    const bandwidth = height === 1080 ? 3000000 : height === 720 ? 1500000 : 800000;
    const variant = `#EXT-X-STREAM-INF:BANDWIDTH=${bandwidth},RESOLUTION=${resolution},AUDIO="aac"${spec.subtitles.length ? ',SUBTITLES="subs"' : ''}`;
    const master = [...common, variant, videoURL].join('\n') + '\n';
    variants.push(variant, videoURL); qualities.push({ height, url, master });
  }
  return { version: 1, id: spec.id, catalog: spec.catalog, duration: count * average,
    url: `${root}master.m3u8`, master: [...common, ...variants].join('\n') + '\n', qualities, playlists };
}
