const fs = require('node:fs');
const vm = require('node:vm');
const path = require('node:path');
const assert = require('node:assert/strict');

const source = fs.readFileSync(path.join(__dirname, '../Sources/Velvet/KissStreamProvider.swift'), 'utf8');
const script = source.match(/private static let script = #"""\n([\s\S]*?)\n    """#/)[1];
let played = 0, fetched = 0;
const reports = [];
class Media { play() { played++; return Promise.resolve(); } }
class MediaSource { addSourceBuffer() { return {}; } }
class XHR { open() {} addEventListener() {} }
const context = {
    HTMLMediaElement: Media, MediaSource, XMLHttpRequest: XHR, Promise, Error, JSON, String,
    window: { MediaSource, webkit: { messageHandlers: { velvetToken: { postMessage: value => reports.push(value) } } },
        open: () => {}, fetch: async url => { fetched++; return { url, clone: () => ({ text: async () => '{"Video":"https://cdn.example/video.m3u8"}' }) }; } },
};
vm.runInNewContext(script, context);
(async () => {
    await new Media().play().catch(() => {});
    for (const ext of ['m3u8', 'mp4', 'm4s', 'ts', 'mp3', 'aac']) {
        await assert.rejects(context.window.fetch(`https://cdn.example/video.${ext}?token=test`));
    }
    assert.throws(() => new MediaSource().addSourceBuffer());
    await context.window.fetch('https://kisskh.co/api/DramaList/Episode/147731.png?kkey=test');
    await Promise.resolve(); await Promise.resolve();
    assert.equal(played, 0);
    assert.equal(fetched, 1);
    assert.equal(reports.length, 1);
    assert.ok(JSON.parse(reports[0].text).Video);
    assert.equal(context.window.open('https://ad.example'), null);
    console.log('PASS: embedded play, media fetch, MSE and popup blocked; signed JSON still captured');
})().catch(error => { console.error(error); process.exitCode = 1; });
