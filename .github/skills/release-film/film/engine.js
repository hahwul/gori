/* engine.js — turns window.STORYBOARD into a film whose every frame is a pure function of time.

   Two layers:
   - the FIELD: the landing page's ordered-dither canvas (docs/static/js/home-art.js). Scenes paint
     greys onto a 480x270 cell layer; the mix of the outgoing and incoming scene is quantised to
     the four inks through an 8x8 Bayer matrix. Crossfading luminance under that dither is what
     makes a screen fall apart into dots and re-form as the next one. It is the film's only
     transition. Do not add a second.
   - the WORDS and the SCREEN: DOM over the field. Headlines are the landing's serif with one
     gilded word, small text is its pixel font decoding left to right, and the terminal is a
     fixed window whose camera moves over real captures.

   Nothing here reads the clock. seek(t) sets every animation's currentTime and redraws both
   canvases, so render.js can ask for frame N in any order and get the same picture. */
(() => {
const SB = window.STORYBOARD;
const $ = s => document.querySelector(s), $$ = s => [...document.querySelectorAll(s)];
const el = (tag, cls, html) => { const e = document.createElement(tag); if (cls) e.className = cls; if (html != null) e.innerHTML = html; return e; };
const clamp = (v, a, b) => v < a ? a : v > b ? b : v, lerp = (a, b, u) => a + (b - a) * u;
const ease = u => u < .5 ? 2 * u * u : 1 - Math.pow(-2 * u + 2, 2) / 2;                 // the landing's own ease
const io3 = u => u < .5 ? 4 * u * u * u : 1 - Math.pow(-2 * u + 2, 3) / 2;
const OUT = 'cubic-bezier(0.16,1,0.3,1)', IN = 'cubic-bezier(0.7,0,0.84,0)', LIN = 'linear';

/* ------------------------------------------------------------------ timeline
   title → thesis → (card → screen)* → also → end. Lengths come from the storyboard; the rest is fixed pacing. */
const D = 0.8, CARD = 2.9, RESOLVE = 1.3, GAP = 0.4;   // a dissolve; a chapter card; a screen resolving out of the dither; breath after footage
const X = { thesis: 1.9 };
let cursor = 4.3;
for (const ch of SB.chapters) { ch.card = cursor; ch.scr = cursor + CARD; ch.t0 = ch.scr + RESOLVE; ch.t1 = ch.t0 + ch.len; cursor = ch.t1 + GAP; }
X.also = cursor; X.end = X.also + 3.2 + SB.also.rows.length * 0.4;   // the full list holds about 2.3 s before it dissolves
const DURATION = X.end + 3.9;

/* ------------------------------------------------------------------ WAAPI plumbing (paused; seek sets currentTime) */
const anims = [], used = new Set(), ids = new WeakMap(); let nid = 0;
function anim(e, kf, start, dur, easing = OUT) {
  if (!ids.has(e)) ids.set(e, ++nid);
  let first = true;
  for (const p of Object.keys(kf)) { if (p === 'offset') continue; const k = ids.get(e) + '|' + p; if (used.has(k)) first = false; used.add(k); }
  // a later animation of the same property must not back-fill over the earlier one
  const a = e.animate(kf, { delay: start * 1000, duration: Math.max(1, dur * 1000), easing, fill: first ? 'both' : 'forwards' });
  a.pause(); anims.push(a);
}
const windows = [];                               // [element, from, to] → visibility
const show = (e, a, b) => windows.push([e, a, b]);

/* glyph decode: letters settle left to right, as on the landing. ASCII only — the pixel font's
   subset has no block or arrow glyphs, and a fallback glyph changes the line's width mid-decode. */
const GLYPHS = '@#%&*+=:-.01<>/\\|';
const decodes = [];
const hash = (a, b) => { let h = (a * 374761393 + b * 668265263) >>> 0; h = ((h ^ (h >>> 13)) * 1274126177) >>> 0; return (h ^ (h >>> 16)) >>> 0; };
function decode(e, text, t0, dur = 0.5, t1) { decodes.push({ e, text, t0, dur, t1 }); }
function decoded(d, t) {
  const u = Math.min(1, (t - d.t0) / d.dur), n = Math.floor(u * d.text.length), tick = Math.floor(t * 30);
  let s = d.text.slice(0, n);
  for (let i = n; i < d.text.length; i++) s += d.text[i] === ' ' ? ' ' : GLYPHS[hash(i + d.text.length * 31, tick) % GLYPHS.length];
  return s;
}
function runDecodes(t) {
  let where = '';                                 // #where is shared: whichever entry is live writes it
  for (const d of decodes) {
    if (d.t1 !== undefined) { if (t >= d.t0 && t < d.t1) where = decoded(d, t); continue; }
    const s = t >= d.t0 ? decoded(d, t) : '';
    if (d.e.textContent !== s) d.e.textContent = s;
  }
  if ($('#where').textContent !== where) $('#where').textContent = where;
}

/* ------------------------------------------------------------------ chapters (DOM words) */
const lines = (tag, ls) => `<${tag}>${ls.map(l => `<span class="ln"><span class="li">${l}</span></span>`).join('')}</${tag}>`;
function chapter(html, k, tIn, tOut) {
  const s = el('section', 'ch', `<p class="k"></p>${html}`); $('#words').appendChild(s); show(s, tIn - 0.05, tOut + 0.4);
  decode(s.querySelector('.k'), k, tIn, 0.45);
  s.querySelectorAll('.li').forEach((li, i) => anim(li, { transform: ['translateY(118%)', 'translateY(0)'] }, tIn + 0.08 + i * 0.1, 0.95));
  anim(s, { opacity: [1, 0], transform: ['translateY(0)', 'translateY(-14px)'] }, tOut, 0.38, IN);
  return s;
}
{ // title: the word under the approaching knot
  const s = el('section', 'ch', '<p class="word"></p><p class="k under"></p>'); $('#words').appendChild(s); show(s, 0, X.thesis + 0.5);
  decode(s.querySelector('.word'), SB.title.word, 0.45); decode(s.querySelector('.k'), SB.title.label, 1.0);
  anim(s, { opacity: [1, 0] }, X.thesis + 0.05, 0.35, LIN);
}
chapter(lines('h1', SB.thesis.lines), SB.thesis.k, X.thesis + 0.4, SB.chapters[0].card + 0.05);
for (const ch of SB.chapters) chapter(lines('h2', ch.lines), ch.k, ch.card + 0.4, ch.scr + 0.05);
{
  const s = chapter(`<div class="list">${SB.also.rows.map(() => '<div class="row"><i>+</i><b></b><span></span></div>').join('')}</div>`, SB.also.k, X.also + 0.4, X.end + 0.05);
  s.id = 'also';
  s.querySelectorAll('.row').forEach((row, i) => {
    const t = X.also + 0.72 + i * 0.4;
    anim(row.querySelector('i'), { opacity: [0, 1] }, t, 0.12, LIN);
    decode(row.querySelector('b'), SB.also.rows[i][0], t, 0.38); decode(row.querySelector('span'), SB.also.rows[i][1], t + 0.14, 0.5);
  });
}
{
  const s = chapter(`${lines('h2', SB.end.lines)}<div class="install"></div><p class="site"></p>`, SB.end.k, X.end + 0.55, 99);
  s.querySelector('.install').textContent = SB.end.install;
  anim(s.querySelector('.install'), { opacity: [0, 1], transform: ['translateY(16px)', 'translateY(0)'] }, X.end + 1.25, 0.6);
  decode(s.querySelector('.site'), SB.end.site, X.end + 1.65, 0.5);
}
anim($('#lockup'), { opacity: [0, 1] }, X.thesis + 0.3, 0.5, LIN);
anim($('#rail'), { opacity: [0, 1] }, X.thesis + 0.3, 0.5, LIN);
const rail = [[SB.title.rail, 0], ...SB.chapters.map(ch => [ch.rail, ch.card]), [SB.also.rail, X.also], [SB.end.rail, X.end]];
for (const [label] of rail) $('#rail').appendChild(el('span', '', label));

/* ------------------------------------------------------------------ footage: frames, camera, highlights, keys, captions
   Storyboard times are seconds from the chapter's footage start (ch.t0); null means "until the footage ends".
   Positions are terminal cells: ansi2svg.py draws a cell as 9x18 units inside a 14-unit pad. */
const CELLW = 9, CELLH = 18, PAD = 14, col = c => PAD + CELLW * c, row = r => PAD + CELLH * r;
function footage(ch) {
  const f = ch.footage, T = ch.t0, end = ch.t1, abs = (t, dflt) => t == null ? dflt : T + t;
  ch.frames = f.frames.map(([t, name, h]) => [t <= 0 ? 0 : T + t, name, h || f.h]);
  ch.imgs = ch.frames.map(([, name, h]) => { const im = new Image(); im.src = `/frames/${name}.svg`; im.width = 874; im.height = h; $('#cam').appendChild(im); return im; });
  ch.frameAt = t => { let cur = 0; ch.frames.forEach(([at], i) => { if (t >= at) cur = i; }); return cur; };
  const cam = f.cam.map(([t, dur, x, y, k]) => [t <= 0 ? 0 : T + t, dur, x, y, k]);
  // camera pose → the source rect the 1504x760 window shows, in capture units
  ch.rect = t => {
    let [cx, cy, k] = cam[0].slice(2);
    for (const [at, dur, x, y, z] of cam) { if (t < at) break; const u = io3(clamp((t - at) / dur, 0, 1)); cx = lerp(cx, x, u); cy = lerp(cy, y, u); k = lerp(k, z, u); }
    k *= 1 + 0.02 * clamp((t - T) / (end - T), 0, 1);                                    // a slow push keeps a held shot alive
    const w = 874 / k, h = w * 760 / 1504, full = ch.frames[ch.frameAt(t)][2];
    return { x: clamp(cx - w / 2, 0, 874 - w), y: clamp(cy - h / 2, 0, full - h), w, h };
  };
  for (const [c, r, w, h, tIn, tOut, wipe = 0.4] of f.hl || []) {
    const e = el('div', 'hl'); e.style.cssText = `left:${col(c) - 3}px;top:${row(r) - 1}px;width:${CELLW * w + 6}px;height:${CELLH * h + 2}px`;
    // a highlight never outlives its footage; the screen itself is display:none between chapters
    $('#cam').appendChild(e); show(e, T + tIn, abs(tOut, end + 0.5));
    anim(e, { clipPath: ['inset(-4px 100% -4px -4px)', 'inset(-4px -4px -4px -4px)'] }, T + tIn, wipe, wipe > 1 ? 'cubic-bezier(0.4,0,0.6,1)' : OUT);
  }
  for (const g of f.keys || []) {
    const from = T + g.from, to = abs(g.to, end + 0.2);
    const box = el('div', 'keys'); $('#keys').appendChild(box); show(box, from, to);
    for (const it of g.items) {
      const e = el('span'); box.appendChild(e);
      if (it.type) {                                   // typed text: one span per character
        e.className = 'typed';
        [...it.type].forEach((c, i) => { const s = el('span'); s.textContent = c; e.appendChild(s); anim(s, { opacity: [0, 1] }, T + it.at[i], 0.001, LIN); });
      } else {
        e.className = 'key'; e.textContent = it.key;
        anim(e, { opacity: [0, 1] }, T + it.at[0] - 0.1, 0.1, LIN);
        for (const t of it.at) anim(e, { backgroundColor: ['rgba(200,168,96,1)', 'rgba(200,168,96,0)'], color: ['#080a11', '#f6f5f1'] }, T + t, 0.34, 'cubic-bezier(0.3,0,0.4,1)');
      }
    }
    anim(box, { opacity: [1, 0] }, to - 0.25, 0.25, LIN);
  }
  for (const [text, tIn, tOut] of f.caps || []) {
    const e = el('p', 'cap'), to = abs(tOut, end + 0.2); $('#caps').appendChild(e); show(e, T + tIn, to);
    decode(e, text, T + tIn, 0.4); anim(e, { opacity: [1, 0] }, to - 0.22, 0.22, LIN);
  }
  for (const [text, tIn, tOut] of f.where || []) decode($('#where'), text, abs(tIn, ch.scr + 1.0), 0.45, abs(tOut, end + 0.25));
}
SB.chapters.forEach(footage);
// each screen resolves out of the dither over [scr+0.65, scr+1.3] and returns to it over [t1, t1+0.5]
const reveal = (t, ch) => t < ch.t1 ? clamp((t - ch.scr - 0.65) / 0.65, 0, 1) : 1 - clamp((t - ch.t1) / 0.5, 0, 1);

/* ------------------------------------------------------------------ the field */
const W = 480, H = 270, RECT = { x: 52, y: 40, w: 376, h: 190 };                         // the screen window in cells
const PAL = [[8, 10, 17], [58, 61, 88], [200, 168, 96], [246, 245, 241]];
const BAYER = (() => { const m = [[0, 32, 8, 40, 2, 34, 10, 42], [48, 16, 56, 24, 50, 18, 58, 26], [12, 44, 4, 36, 14, 46, 6, 38], [60, 28, 52, 20, 62, 30, 54, 22], [3, 35, 11, 43, 1, 33, 9, 41], [51, 19, 59, 27, 49, 17, 57, 25], [15, 47, 7, 39, 13, 45, 5, 37], [63, 31, 55, 23, 61, 29, 53, 21]];
  const f = new Float32Array(64); for (let y = 0; y < 8; y++) for (let x = 0; x < 8; x++) f[y * 8 + x] = (m[y][x] + 0.5) / 64 - 0.5; return f; })();
const g = $('#field').getContext('2d'), vg = $('#veil').getContext('2d');
const off = document.createElement('canvas'); off.width = W; off.height = H; const mix = off.getContext('2d', { willReadFrequently: true });
const layers = [0, 1].map(() => { const c = document.createElement('canvas'); c.width = W; c.height = H; return c; });
const lctx = layers.map(c => c.getContext('2d')); let o = lctx[0];
const out = g.createImageData(W, H), vout = vg.createImageData(W, H);
const load = src => { const i = new Image(); i.src = src; return i; };
const knot = load('/docs/static/images/gori.png'), wall = load('/docs/static/images/gori-wallpaper.webp');
const rnd = s => () => { s = (s * 1664525 + 1013904223) >>> 0; return s / 4294967296; };
const grey = l => { const v = Math.round(clamp(l, 0, 1) * 255); o.fillStyle = o.strokeStyle = `rgb(${v},${v},${v})`; };
const stars = (() => { const r = rnd(7), a = []; for (let i = 0; i < Math.floor(W * H / 900); i++) a.push([r() * W, r() * H, r() * 6.28, 0.3 + r() * 0.5]); return a; })();
function drawStars(time, lum) { for (const s of stars) { grey(s[3] * (0.6 + 0.4 * Math.sin(time * 1.3 + s[2])) * lum); o.fillRect(s[0] | 0, s[1] | 0, 1, 1); } }
function ring(cx, cy, rx, ry, w, l, a0, a1) { grey(l); o.lineWidth = w; o.beginPath(); o.ellipse(cx, cy, rx, ry, 0, a0 || 0, a1 == null ? 6.2832 : a1); o.stroke(); }
function pool(cx, cy, r, a) { const gr = o.createRadialGradient(cx, cy, 0, cx, cy, r); gr.addColorStop(0, `rgba(0,0,0,${a})`); gr.addColorStop(1, 'rgba(0,0,0,0)'); o.fillStyle = gr; o.fillRect(0, 0, W, H); }
function drawKnot(cx, cy, size, rot, bright) { o.save(); o.translate(cx, cy); o.rotate(rot || 0); o.filter = `grayscale(1) brightness(${bright || 1.15})`; o.drawImage(knot, -size / 2, -size / 2, size, size); o.restore(); o.filter = 'none'; }

/* the card fields a chapter can name; each is one of the landing's scenes */
const FIELDS = {
  loop(e, time) {                                                                         // packets on the ring
    drawStars(time, 0.3);
    const k = ease(e), cx = W / 2, cy = H / 2, rx = W * 0.4 * (0.7 + 0.3 * k), ry = H * 0.36 * (0.7 + 0.3 * k);
    ring(cx, cy, rx, ry, Math.max(2, H * 0.012), 0.34); ring(cx, cy, rx * 0.985, ry * 0.985, 1, 0.18);
    for (let i = 0; i < 6; i++) { const dir = i % 2 ? 1 : -1, a = (time * 0.7 * dir + i * 1.05) % 6.2832; ring(cx, cy, rx, ry, Math.max(3, H * 0.018), 0.95, a, a + 0.22); }
    grey(0.55); o.beginPath(); o.ellipse(cx - rx, cy, H * 0.03, H * 0.03, 0, 0, 6.3); o.fill(); o.beginPath(); o.ellipse(cx + rx, cy, H * 0.03, H * 0.03, 0, 0, 6.3); o.fill();
    drawKnot(cx, cy - ry, H * 0.14, 0, 1.1);
    pool(cx, cy, W * 0.31, 0.74);
  },
  seam(e, time) {                                                                         // a wire to the knot
    drawStars(time, 0.25);
    const cy = H * 0.8, lx = W * 0.22, rx = W * 0.78, r = H * 0.045;
    grey(0.3); o.fillRect(lx, cy - 1, rx - lx, 2);
    for (let i = 0; i < 4; i++) { const ph = (time * 0.35 + i * 0.25) % 1; ring(rx, cy, r + ph * W * 0.22, r + ph * W * 0.22, 1, 0.5 * (1 - ph) * ease(e)); }
    grey(0.6); o.beginPath(); o.ellipse(lx, cy, r, r, 0, 0, 6.3); o.fill();
    drawKnot(rx, cy, r * 3.2, 0, 1.1);
    for (let k = 0; k < 5; k++) { const dir = k % 2 ? -1 : 1; let u = (time * 0.45 * dir + k * 0.2) % 1; if (u < 0) u += 1; grey(0.95); o.fillRect(lx + (rx - lx) * u, cy - 2, Math.max(3, W * 0.012), 4); }
  },
  rings(e, time) {                                                                        // three rings closing on one
    drawStars(time, 0.3);
    const k = ease(e), cy = H * 0.5, r = H * 0.44, dx = r * (1.7 - 0.95 * k);
    ring(W / 2 - dx, cy, r, r, 1, 0.3); ring(W / 2 + dx, cy, r, r, 1, 0.3); ring(W / 2, cy, r, r, 1, 0.44);
    for (let i = 0; i < 3; i++) { const a = time * 0.5 + i * 2.1; ring(W / 2 + (i - 1) * dx, cy, r, r, 3, 0.95, a, a + 0.1); }
    pool(W / 2, cy, W * 0.3, 0.7);
  },
};
function screenScene(ch) {
  return (e, time) => {
    drawStars(time, 0.3);
    ring(W / 2, H / 2, W * 0.49, H * 0.62, 1, 0.22);
    for (let i = 0; i < 4; i++) { const a = (time * 0.35 * (i % 2 ? 1 : -1) + i * 1.6) % 6.2832; ring(W / 2, H / 2, W * 0.49, H * 0.62, 2, 0.9, a, a + 0.07); }
    // the terminal as the field sees it: the same frame and framing the window shows, as luminance
    const r = ch.rect(time), im = ch.imgs[ch.frameAt(time)];
    grey(0.035); o.fillRect(RECT.x, RECT.y, RECT.w, RECT.h);
    o.save(); o.beginPath(); o.rect(RECT.x, RECT.y, RECT.w, RECT.h); o.clip();
    o.filter = 'grayscale(1) contrast(1.25) brightness(1.5)'; o.globalAlpha = e;
    o.drawImage(im, r.x, r.y, r.w, r.h, RECT.x, RECT.y, RECT.w, RECT.h);
    o.restore(); o.filter = 'none'; o.globalAlpha = 1;
    grey(0.3); o.lineWidth = 1; o.strokeRect(RECT.x - 0.5, RECT.y - 0.5, RECT.w + 1, RECT.h + 1);
  };
}
const SCENES = [
  { at: 0, fn: (e, time) => {                                                             // title: the approaching knot
      drawStars(time, 0.5);
      const s = Math.min(W, H) * (0.2 + 0.24 * (1 - Math.pow(1 - clamp(time / 2.6, 0, 1), 3)));
      drawKnot(W / 2 + Math.sin(time * 0.3) * 2, H * 0.36, s, time * 0.1);
    } },
  { at: X.thesis, fn: (e, time) => {                                                      // thesis: the knot behind the words
      drawStars(time, 0.35);
      drawKnot(W / 2, H / 2, Math.min(W * 0.8, H * 1.0) * (0.6 + 0.4 * ease(e)) * 1.25, -0.2 + time * 0.05, 0.72);
      pool(W / 2, H / 2, W * 0.36, 0.84);
    } },
  ...SB.chapters.flatMap(ch => [{ at: ch.card, fn: FIELDS[ch.field] }, { at: ch.scr, fn: screenScene(ch) }]),
  { at: X.also, fn: (e, time) => {                                                        // a History table raining past
      const rowH = Math.max(4, H * 0.028), n = Math.ceil(H / rowH) + 2, scroll = (time * rowH * 1.4) % rowH;
      for (let i = -1; i < n; i++) {
        const y = i * rowH - scroll, rr = rnd(((i + Math.floor(time * 1.4)) | 0) * 31 + 7), cols = 6 + Math.floor(rr() * 3); let x = W * 0.06;
        for (let c = 0; c < cols; c++) { const w = W * (0.03 + rr() * 0.11); grey(c === 2 && rr() > 0.6 ? 0.5 : 0.1 + rr() * 0.12); o.fillRect(x, y, w, Math.max(1, rowH * 0.35)); x += w + W * 0.02; if (x > W * 0.94) break; }
      }
      grey(0); o.globalAlpha = 1 - 0.6 * ease(e); o.fillRect(0, 0, W, H); o.globalAlpha = 1;
      pool(W / 2, H / 2, W * 0.5, 0.88);
    } },
  { at: X.end, fn: (e, time) => {                                                         // close: the wallpaper rises
      const k = ease(e), s = Math.max(W / wall.naturalWidth, H / wall.naturalHeight) * 1.06, dw = wall.naturalWidth * s, dh = wall.naturalHeight * s;
      o.filter = `grayscale(1) contrast(1.25) brightness(${0.25 + 0.75 * k})`;
      o.drawImage(wall, (W - dw) / 2 + Math.sin(time * 0.1) * W * 0.02, (H - dh) / 2 + (1 - k) * H * 0.35, dw, dh); o.filter = 'none';
      grey(0); o.globalAlpha = 0.35; o.fillRect(0, 0, W, H); o.globalAlpha = 1;
      pool(W / 2, H * 0.5, W * 0.33, 0.82);
    } },
];
function paint(layer, idx, e, time) { o = lctx[layer]; o.globalAlpha = 1; o.filter = 'none'; o.fillStyle = '#000'; o.fillRect(0, 0, W, H); SCENES[idx].fn(e, time); o.globalAlpha = 1; }
function renderField(t) {
  let a = 0; for (let i = 0; i < SCENES.length; i++) if (t >= SCENES[i].at) a = i;
  // a dissolve runs over the first D seconds of each scene, out of the one before it
  const f = a > 0 ? ease(clamp((t - SCENES[a].at) / D, 0, 1)) : 1;
  mix.globalAlpha = 1; mix.fillStyle = '#000'; mix.fillRect(0, 0, W, H);
  if (f < 0.999) { paint(0, a - 1, 1 - f, t); mix.globalAlpha = 1 - f; mix.drawImage(layers[0], 0, 0); }
  paint(1, a, f, t); mix.globalAlpha = a > 0 && f < 0.999 ? f : 1; mix.drawImage(layers[1], 0, 0); mix.globalAlpha = 1;
  const src = mix.getImageData(0, 0, W, H).data, dst = out.data;
  for (let y = 0, i = 0; y < H; y++) { const by = (y & 7) << 3;
    for (let x = 0; x < W; x++, i += 4) {
      const L = (src[i] * 0.2126 + src[i + 1] * 0.7152 + src[i + 2] * 0.0722) / 255;
      let q = Math.round(L * 3 + BAYER[by | (x & 7)]); q = q < 0 ? 0 : q > 3 ? 3 : q;
      const c = PAL[q]; dst[i] = c[0]; dst[i + 1] = c[1]; dst[i + 2] = c[2]; dst[i + 3] = 255;
    } }
  g.putImageData(out, 0, 0);
}
/* the veil is the field again, drawn OVER the crisp terminal; cells drop out in Bayer order as the screen resolves */
function renderVeil(r) {
  const dst = vout.data, src = out.data; dst.fill(0);
  if (r < 1) for (let y = RECT.y; y < RECT.y + RECT.h; y++) { const by = (y & 7) << 3;
    for (let x = RECT.x; x < RECT.x + RECT.w; x++) {
      const edge = r * 1.7 - 0.7 * (x - RECT.x) / RECT.w;                                 // sweeps left to right, dithered at the front
      if (BAYER[by | (x & 7)] + 0.5 >= edge) { const i = (y * W + x) * 4; dst[i] = src[i]; dst[i + 1] = src[i + 1]; dst[i + 2] = src[i + 2]; dst[i + 3] = 255; }
    } }
  vg.putImageData(vout, 0, 0);
}

/* ------------------------------------------------------------------ seek */
window.DURATION = DURATION;
window.TIMELINE = { thesis: X.thesis, chapters: SB.chapters.map(ch => ({ rail: ch.rail, card: ch.card, footage: ch.t0, end: ch.t1 })), also: X.also, end: X.end, duration: DURATION };
window.seek = t => {
  for (const a of anims) a.currentTime = t * 1000;
  for (const [e, a, b] of windows) e.style.visibility = (t >= a && t < b) ? 'visible' : 'hidden';
  runDecodes(t);
  $$('#rail span').forEach((s, i) => s.classList.toggle('on', t >= rail[i][1] && (i === rail.length - 1 || t < rail[i + 1][1])));
  renderField(t);
  const ch = SB.chapters.find(c => t >= c.scr + 0.6 && t < c.t1 + 0.55);
  // display, not visibility: a visible child would show through a hidden parent
  $('#screen').style.display = ch ? 'block' : 'none';
  for (const c of SB.chapters) c.imgs.forEach(im => im.style.visibility = 'hidden');
  if (ch) {
    const rc = ch.rect(t), sc = 1504 / rc.w;
    ch.imgs[ch.frameAt(t)].style.visibility = 'visible';
    $('#cam').style.transform = `translate(${(-rc.x * sc).toFixed(3)}px,${(-rc.y * sc).toFixed(3)}px) scale(${sc.toFixed(5)})`;
    renderVeil(reveal(t, ch));
  } else renderVeil(1);
};
window.ready = Promise.all([document.fonts.load('40px "DotGothic16"'), document.fonts.load('40px "Charis SIL"'), document.fonts.load('italic 40px "Charis SIL"'), document.fonts.ready,
  ...[knot, wall, ...$$('img')].map(im => im.decode().catch(() => {}))]).then(() => { seek(0); return true; });
// preview in a browser: ?t=12.5 shows one frame, ?play runs the timeline in real time
const q = new URLSearchParams(location.search);
if (q.has('t')) window.ready.then(() => seek(parseFloat(q.get('t'))));
if (q.has('play')) window.ready.then(() => { const s = performance.now(); (function f() { seek(((performance.now() - s) / 1000) % DURATION); requestAnimationFrame(f); })(); });
})();
