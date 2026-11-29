#!/usr/bin/env node
// render.js — render a release film frame by frame in headless Chrome.
//
//   node render.js timeline --storyboard FILE --frames DIR
//   node render.js stills   --storyboard FILE --frames DIR --out DIR 0.5 8.9 12.3
//   node render.js video    --storyboard FILE --frames DIR --out DIR [--fps 60]
//
// It serves three things over a local port, because the field canvas has to read its images
// back and a file:// page may not: the page and engine (film/), the storyboard as
// /storyboard.js, the captures as /frames/, and the site's fonts and art as /docs/.
// `video` pipes PNG frames straight into ffmpeg — the ordered dither does not survive JPEG.
//
// Needs puppeteer-core (npm i puppeteer-core in a scratch dir, then NODE_PATH=<dir>/node_modules),
// Google Chrome, and ffmpeg for `video`.
const http = require('http');
const fs = require('fs');
const path = require('path');
const { spawn } = require('child_process');

const [mode, ...argv] = process.argv.slice(2);
const opt = { fps: '60', out: 'out', chrome: '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome' }, times = [];
for (let i = 0; i < argv.length; i++) argv[i].startsWith('--') ? (opt[argv[i].slice(2)] = argv[++i]) : times.push(Number(argv[i]));
if (!['timeline', 'stills', 'video'].includes(mode) || !opt.storyboard || !opt.frames) {
  console.error(fs.readFileSync(__filename, 'utf8').split('\n').slice(1, 6).join('\n')); process.exit(2);
}
let puppeteer;
try { puppeteer = require('puppeteer-core'); } catch { console.error('puppeteer-core not found: npm i puppeteer-core in a scratch dir and set NODE_PATH to its node_modules'); process.exit(2); }

const repo = path.resolve(__dirname, '..', '..', '..');
const TYPES = { '.html': 'text/html', '.js': 'text/javascript', '.svg': 'image/svg+xml', '.woff2': 'font/woff2', '.png': 'image/png', '.webp': 'image/webp', '.css': 'text/css' };
const server = http.createServer((req, res) => {
  const url = decodeURIComponent(req.url.split('?')[0]);
  const file = url === '/storyboard.js' ? path.resolve(opt.storyboard)
    : url.startsWith('/frames/') ? path.join(path.resolve(opt.frames), path.basename(url))
    : url.startsWith('/docs/') ? path.join(repo, path.normalize(url))
    : path.join(__dirname, 'film', path.basename(url === '/' ? '/film.html' : url));
  fs.readFile(file, (err, data) => {
    if (err) { res.writeHead(404); res.end(); if (!url.endsWith('favicon.ico')) console.error('missing', url); return; }
    res.writeHead(200, { 'Content-Type': TYPES[path.extname(file)] || 'application/octet-stream' }); res.end(data);
  });
});

(async () => {
  await new Promise(r => server.listen(0, '127.0.0.1', r));
  const browser = await puppeteer.launch({ executablePath: opt.chrome, headless: true, args: ['--hide-scrollbars', '--force-color-profile=srgb'] });
  try {
    const page = await browser.newPage();
    page.on('pageerror', e => console.error('PAGE ERROR', e.message));
    await page.setViewport({ width: 1920, height: 1080, deviceScaleFactor: 1 });
    await page.goto(`http://127.0.0.1:${server.address().port}/film.html`);
    await page.evaluate(() => window.ready);
    const timeline = await page.evaluate(() => window.TIMELINE);
    const shot = async t => { await page.evaluate(t => window.seek(t), t); return page.screenshot({ type: 'png', optimizeForSpeed: true }); };
    if (mode === 'timeline') { console.log(JSON.stringify(timeline, null, 2)); return; }
    const out = path.resolve(opt.out); fs.mkdirSync(out, { recursive: true });
    if (mode === 'stills') {
      for (const t of times) fs.writeFileSync(path.join(out, `still-${t.toFixed(2)}.png`), await shot(t));
      console.log(`wrote ${times.length} stills to ${out}`);
    } else {
      const fps = Number(opt.fps), total = Math.round(timeline.duration * fps), file = path.join(out, 'film.mp4');
      const ff = spawn('ffmpeg', ['-y', '-loglevel', 'error', '-f', 'image2pipe', '-framerate', String(fps), '-c:v', 'png', '-i', '-',
        '-vf', 'scale=in_range=full:out_range=tv:out_color_matrix=bt709,format=yuv420p',
        '-c:v', 'libx264', '-preset', 'slow', '-crf', '14', '-colorspace', 'bt709', '-color_primaries', 'bt709', '-color_trc', 'bt709',
        '-movflags', '+faststart', file], { stdio: ['pipe', 'inherit', 'inherit'] });
      const started = Date.now();
      for (let f = 0; f < total; f++) {
        const buf = await shot(f / fps);
        if (!ff.stdin.write(buf)) await new Promise(r => ff.stdin.once('drain', r));
        if (f % 300 === 0) console.log(`frame ${f}/${total} (${((Date.now() - started) / 1000).toFixed(0)}s)`);
      }
      ff.stdin.end(); await new Promise(r => ff.on('close', r));
      console.log('wrote', file);
    }
  } finally { await browser.close(); server.close(); }
})();
