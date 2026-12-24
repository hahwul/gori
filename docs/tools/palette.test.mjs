// Run with node --test docs/tools/palette.test.mjs (Node 22.12+).
import { test } from "node:test";
import assert from "node:assert/strict";
import samples from "../static/data/theme-samples.json" with { type: "json" };
import themes from "../static/data/themes.json" with { type: "json" };
import { generate, groups, isDark, readTheme, warnings, writeTheme } from "../static/js/palette.js";

test("the editor covers every built-in field and checks each palette", () => {
  for (const colors of Object.values(themes)) {
    assert.deepEqual(Object.values(groups).flat().sort(), Object.keys(colors).sort());
    assert.deepEqual(warnings(colors), []);
  }
});

test("sample frames fit the grid and exercise the whole palette", () => {
  const roles = new Set();
  for (const { cols, panes } of samples.screens) {
    assert.deepEqual(Object.keys(panes), ["history", "detail", "settings"]);
    for (const lines of Object.values(panes)) {
      for (const line of lines) {
        let width = 0;
        for (const [id, text] of line) {
          const [fg, bg] = samples.styles[id];
          roles.add(fg).add(bg);
          width += Array.from(text).length;
        }
        assert.equal(width, cols);
      }
    }
  }
  for (const key of Object.values(groups).flat()) assert.ok(roles.has(key), key);
  for (const base of Object.keys(themes)) assert.ok(base.length <= samples.name.length, base);
});

test("files inherit the default or a named base and export only overrides", () => {
  const read = json => readTheme(JSON.stringify(json), themes);
  assert.deepEqual(read({}).colors, themes.goridark);
  const theme = read({ base: "hanji", accent: "AbCDEF", text: themes.hanji.text });
  assert.deepEqual(theme.colors, { ...themes.hanji, accent: "#abcdef" });
  const data = writeTheme(theme, themes);
  assert.deepEqual(data, { base: "hanji", accent: "#abcdef" });
  assert.deepEqual(read(data), theme);
});

test("invalid themes do not become colors or base names", () => {
  for (const input of [null, [], "x", { base: "constructor" }, { base: ["hanji"] },
    { accent: 123456 }, { bg: "#fff" }, { accent: "var(--bg)" }, { other: "123456" }]) {
    assert.throws(() => readTheme(JSON.stringify(input), themes));
  }
});

test("generated palettes pass contrast checks in both modes and survive export", () => {
  let seed = 42;
  const random = () => (seed = (seed * 16807) % 2147483647) / 2147483647;
  for (const dark of [true, false]) {
    for (let i = 0; i < 256; i++) {
      const colors = generate(dark, {}, random);
      assert.equal(isDark(colors.bg), dark);
      assert.deepEqual(warnings(colors), []);
      const data = writeTheme({ base: "goridark", colors }, themes);
      assert.deepEqual(readTheme(JSON.stringify(data), themes).colors, colors);
    }
  }
});

test("locks override generation, with warnings for conflicts", () => {
  const locked = { bg: "#fafafa", text: "#fafafa", syn_header: "#000099" };
  const colors = generate(true, locked);
  for (const key of Object.keys(locked)) assert.equal(colors[key], locked[key]);
  const issues = warnings(colors);
  assert.equal(issues.length, 2);
  assert.match(issues[0], /text \/ bg/);
  assert.match(issues[1], /text \/ panel/);
});

test("mid-tone background locks can still reach black or white", () => {
  for (const bg of ["#757575", "#777777", "#d01239"]) {
    assert.deepEqual(warnings(generate(true, { bg }, () => 0.25)), []);
  }
});

test("contrast checks include the surfaces behind preview text", () => {
  const base = themes.goridark;
  for (const [key, surface] of [
    ["text_bright", "accent_bg"], ["green", "accent_bg"], ["accent", "accent_bg"],
    ["muted", "selection_dim"], ["muted", "panel"], ["text_bright", "elevated"]
  ]) {
    const issues = warnings({ ...base, [surface]: base[key] });
    assert.ok(issues.some(message => message.startsWith(key + " / " + surface)), key + " / " + surface);
  }
});

test("conflicting locked surfaces keep the foreground readable on the canvas", () => {
  const locked = { bg: "#111111", accent_bg: "#ffffff" };
  const colors = generate(true, locked, () => 0.5);
  assert.equal(colors.accent_bg, locked.accent_bg);
  const issues = warnings(colors);
  assert.ok(issues.some(message => message.startsWith("text_bright / accent_bg")));
  assert.ok(!issues.some(message => message.includes(" / bg ")));
  // Green and accent must get darker here, even though the canvas is dark.
  assert.ok(issues.every(message => message.startsWith("text_bright / ")));
});
