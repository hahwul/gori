---
name: release-film
description: Make the release film for a gori version — a 1080p60 MP4 in the landing page's own visual language (ordered-dither field, serif headline with one gilded word, pixel-font labels) with real TUI footage. Use when asked for a release video, launch video, social video or "the film" for a release, or to re-cut an existing one.
---

# Release film

The film is the landing page (`gori.hahwul.com`) set in motion, with a real terminal in the
middle of it. Every picture of gori in it is a capture of the TUI doing the thing the caption
says. `storyboards/0.10.0.js` is the first one; watch `gori-0.10.0-film.mp4` from that release
if you have it, or render stills from that storyboard, before changing anything.

```
film/film.html      the look: the site's inks, fonts and sizes, nothing release-specific
film/engine.js      field, dissolve, words, screen, camera, keys, captions — all driven by seek(t)
storyboards/*.js    one release each: the words, the frames, where the camera looks
render.js           serves the page and renders stills or the MP4 in headless Chrome
capture/tui.sh      drive a real TUI in tmux and save frames
capture/frames.py   ANSI captures → SVG frames; prints row numbers for a storyboard
capture/mock_origin.py, capture/record-0.10.0.sh   the 0.10.0 demo origin and recording, as worked examples
```

## The look is the site's, and it is not negotiable

A first cut of the 0.10.0 film used an ink-cloud backdrop with whip pans and an iris wipe, and
was rejected as looking like a student project. The cut that passed took everything from the
landing page instead. So:

- **One transition: the dither dissolve.** Scenes paint greys on a 480×270 cell canvas, the
  mix is quantised to four inks through an 8×8 Bayer matrix (`docs/static/js/home-art.js` is
  the original), and one screen falls into dots and re-forms as the next. The terminal enters
  and leaves the same way (the "veil" in `engine.js`). No wipes, pans between scenes, motion
  blur, glows, gradients or drop shadows.
- **Four inks**: `#080a11`, `#3a3d58`, `#c8a860`, `#f6f5f1` (`--art-0..3`). Captures keep their
  own theme colours inside the screen.
- **Type**: headlines in Charis SIL 400 with the last key word in `<em>` (the gilded italic),
  as in "HTTP security testing from the *terminal.*". Everything small is DotGothic16 and
  decodes left to right. That font is a Latin-1 subset: captions and key caps are ASCII plus
  `·`, so write `->`, `>`, `CTRL+P`, `ENTER`, `RIGHT`, never `→ ⌃ ↵`.
- **Field scenes** are the landing's: the knot, the loop with packets, the seam, the rings,
  the History rain, the wallpaper. A chapter card picks one with `field: 'loop' | 'seam' | 'rings'`.
- The screen is a fixed window on the 4px grid (208,160 · 1504×760). The camera moves inside
  it; the window never moves, and nothing else overlaps it.

If the landing page is redesigned, re-read `docs/static/js/home-art.js` and the `.home-*`
rules in `docs/static/css/style.css`, and bring `film.html`/`engine.js` back in line before
making a film.

## What goes in

Decide this with the owner before capturing; it was the part of 0.10.0 that took two passes.

- **Lead with what only gori does.** A feature other tools have had for years (follow
  redirects, change method, crack a JWT secret) is a line in the Also list, however useful.
  0.10.0 demoted its whole Repeater scene for this reason.
- **Only this release.** Check each shot against `CHANGELOG.md` *and the previous release's
  section*. The first 0.10.0 cut made the LLM pane its climax; that pane shipped in 0.9.0.
  The new part was the `llm:` query and the Probe check, so the scene was rebuilt around those.
- **Three chapters**, each one claim a card can say in six words, then an Also list of four
  or five lines. Three chapters come to about 58 seconds; a fourth needs something cut.
- Headline copy is yours to draft and the owner's to approve. Say which lines you wrote.

## Capturing

Work in a scratch directory (`$WORK`), never in the repo and never against `~/.gori`.

1. Build the binary from HEAD (`crystal build src/main.cr -o "$WORK/gori"`): the installed
   `bin/gori` may predate the features you are filming.
2. Write a demo origin (start from `capture/mock_origin.py`) and reach it through project host
   overrides, so the frames show `shop.acme.test`, not `127.0.0.1` or a real host. Send the
   seed traffic through the proxy with `via` so History holds real captured flows.
3. `source capture/tui.sh`, then one key and one `shot` at a time. After any step whose
   result you have not seen before, `peek` and read the screen before the next key.
4. `python3 capture/frames.py "$WORK"`; then `--rows NAME…` to read off the cell positions.

What bit last time:

- **Terminal size sets the shot.** 96×24 is the default and fills the window. A list that
  needs height (Preferences, the Sitemap tree, Fuzzer results) is shot at 96×36 and only ever
  shown through the camera; a frame can carry its own height (`[t, name, 658]`). A toast on
  the status row of a 36-row capture is 26 rows from the list it is about — reshoot that step at 24.
- **The editor cursor swallows a glyph.** `capture-pane` does not draw the terminal's cursor,
  and the cell under it comes out dark on dark ("OST /login"). Run `cursor`; if it says
  `visible=1` on that cell, pass the frame to `frames.py --cursor`. Otherwise move the cursor
  to a blank line before the shot.
- **Typing a filter flashes "invalid filter"** at `llm:` or `path:` with no value yet. Leave
  that one frame out of the storyboard.
- **Panes wrap mid-word.** Size the origin's text so the line ends on a word.
- **A capital letter is not a tmux key name.** `k J` did nothing; `lit J` types it.
- A step that claims an agent did something is done by a real MCP call
  (`record-0.10.0.sh` pipes JSON-RPC into `gori mcp --db`), not by the CLI standing in.
- If a key does nothing, do not paper over it in the film: reproduce it, record the
  workaround in the script, and tell the owner. (0.10.0: the Sitemap Display card's `J` did
  nothing on its first press after launch.)

The only edits a frame gets are the three `frames.py` makes (port label, squared corners,
cursor block) and leaving a frame out. Say so when you hand the film over.

## Storyboard

Copy `storyboards/0.10.0.js` and rewrite all of it; its header documents every field. Times
inside `footage` count from the moment the screen has resolved.

- A shot is: key cap → frame changes → camera moves to where it changed → highlight wipes
  in → caption says what it was. Leave 0.6–0.9 s after a highlight before the next key.
- The camera is `[time, seconds, cx, cy, k]` in capture units (a cell is 9×18, plus a 14
  pad). At zoom `k` the window shows `874/k` units across: past about 1.1 a full-width row is
  cut at both ends, so for a long line zoom in on its start and pan (the leak line and the tool
  description in 0.10.0), and keep full-width lists at 1.0–1.05.
- When a chapter cuts between captures of different heights, give the camera a `0.01`-second
  move at the cut.
- Captions state what is on screen and nothing else. A number in a caption ("16 flows -> 4
  LLM calls", "6 sent, one answers 200") is read off the frame it sits under.
- Run `node render.js timeline …` to get each chapter's absolute start for picking stills.

## Rendering and checking

```sh
cd "$WORK" && npm i puppeteer-core@24 && export NODE_PATH="$WORK/node_modules"
R=.github/skills/release-film
node $R/render.js stills --storyboard SB.js --frames "$WORK/frames" --out "$WORK/out" 5.6 12.3 17.9
node $R/render.js video  --storyboard SB.js --frames "$WORK/frames" --out "$WORK/out"     # ~10 min for 58 s
```

- Iterate on stills: one per key event, one inside every dissolve and **one in every words
  section** (title, thesis, each card, the Also list, the end card), tiled with
  `magick montage`, and look at them. A still takes a fraction of a second; the video takes minutes.
- Comparing footage stills is not a check of the words. The first film rendered from this
  skill shipped with every card, the Also list and the end card blank, because only terminal
  shots had been compared.
- After `video`, check the file, not the page: pull filmstrips across each dissolve
  (`ffmpeg -ss T -t 1.5 -i film.mp4 -vf "fps=8,scale=480:-1:flags=neighbor,tile=4x3" -frames:v 1 strip.png`)
  and a full frame from a zoomed shot and from the end card.
- You cannot watch it. Say that the pacing was checked from frames, not by playback, and ask
  the owner to play it once.
- Deliver the MP4 together with its frames (they live in scratch and are gone otherwise) to a
  folder the owner names, commit the new storyboard beside `0.10.0.js`, and list: length, what
  each chapter shows, every line of copy you wrote, and the frame edits above.

## Engine rules, if you change `engine.js`

- Every frame is a function of `t` alone: animations are paused WAAPI animations and `seek(t)`
  sets `currentTime`; nothing reads the clock, so frames render in any order.
- A second animation of a property on the same element is created `fill: 'forwards'`; with
  `'both'` it back-fills over the first one's result.
- A `visibility: visible` child shows through a `visibility: hidden` parent. The screen is
  `display: none` between chapters, and a highlight's window never outlasts its footage.
- The field needs its images back as pixels, so the page is served over http, never `file://`.
- Keep the cell grid whole: the frame is 1920×1080 and a cell is exactly 4 px. A non-integer
  scale makes the dither shimmer.
