#!/usr/bin/env python3
"""frames.py — turn the ANSI captures in WORK/ansi into the SVG frames the film reads.

    python3 frames.py WORK                       # WORK/ansi/*.ansi → WORK/frames/*.svg
    python3 frames.py WORK --cursor f-01 f-02    # draw the terminal cursor on these frames
    python3 frames.py WORK --rows p-detail m-10  # print those frames with row numbers

Three things happen to a capture, and they are the only edits a frame gets:
- the proxy port in the header becomes the documented default (8070), keeping the line's width;
- the window's rounded corners are squared, to sit in the film's hard-edged screen;
- with --cursor, the cell gori paints for the editor cursor gets a light block. tmux does not
  capture the terminal's own cursor, so without this the glyph under it vanishes. Only pass a
  frame here after `cursor` (tui.sh) reported visible=1 on that cell.

--rows is how you find the (column, row) numbers a storyboard's highlights and camera need.
"""
import argparse, glob, os, re, subprocess, sys

HERE = os.path.dirname(os.path.abspath(__file__))
ANSI2SVG = os.path.join(HERE, "..", "..", "..", "..", "docs", "tools", "tui-capture", "ansi2svg.py")
CURSOR = "\x1b[38;2;10;10;11m\x1b[48;2;38;38;44m"       # how gori paints the editor's cursor cell
BLOCK = "\x1b[38;2;10;10;11m\x1b[48;2;200;200;204m"     # how a terminal shows a block cursor there
SGR = re.compile(r"\x1b\[[0-9;]*m")

ap = argparse.ArgumentParser()
ap.add_argument("work")
ap.add_argument("--cursor", nargs="*", default=[])
ap.add_argument("--rows", nargs="*", default=[])
ap.add_argument("--port", default="18999", help="the capture port to rewrite to 8070")
a = ap.parse_args()

src, out = os.path.join(a.work, "ansi"), os.path.join(a.work, "frames")
os.makedirs(out, exist_ok=True)
if a.rows:
    for name in a.rows:
        print("==", name)
        for i, line in enumerate(SGR.sub("", open(os.path.join(src, name + ".ansi"), encoding="utf-8").read()).split("\n")):
            if line.strip():
                print(f"{i:2d}|{line}")
    sys.exit(0)

sizes = {}
for path in sorted(glob.glob(os.path.join(src, "*.ansi"))):
    name = os.path.basename(path)[:-5]
    text = open(path, encoding="utf-8").read()
    # one column shorter: pad before the dot so the header keeps its width
    text = re.sub(r"●((?:\x1b\[[0-9;]*m)*) ((?:\x1b\[[0-9;]*m)*)localhost:" + a.port, r" ●\1 \2localhost:8070", text)
    if name in a.cursor:
        if text.count(CURSOR) != 1:
            sys.exit(f"{name}: expected one cursor cell, found {text.count(CURSOR)}")
        text = text.replace(CURSOR, BLOCK)
    tmp = os.path.join(out, name + ".ansi")
    open(tmp, "w", encoding="utf-8").write(text)
    svg = os.path.join(out, name + ".svg")
    subprocess.run([sys.executable, ANSI2SVG, tmp, svg, "--fs", "15", "--pad", "14"], check=True, capture_output=True)
    os.remove(tmp)
    body = open(svg).read().replace('rx="10" ry="10"', 'rx="0" ry="0"', 1)
    open(svg, "w").write(body)
    sizes.setdefault(re.search(r'width="(\d+)" height="(\d+)"', body).groups(), []).append(name)
for (w, h), names in sizes.items():
    print(f"{len(names):3d} frames at {w}x{h}: {names[0]} … {names[-1]}")
