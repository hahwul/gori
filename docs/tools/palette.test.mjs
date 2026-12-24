// Run with node --test docs/tools/palette.test.mjs (Node 22.12+).
import { test } from "node:test";
import assert from "node:assert/strict";
import themes from "../static/data/themes.json" with { type: "json" };
import { generate, groups, isDark, readTheme, warnings, writeTheme } from "../static/js/palette.js";

test("the editor covers every built-in field and checks each palette", () => {
  for (const colors of Object.values(themes)) {
    assert.deepEqual(Object.values(groups).flat().sort(), Object.keys(colors).sort());
    assert.deepEqual(warnings(colors), []);
  }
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
  assert.equal(warnings(colors).length, 1);
  assert.match(warnings(colors)[0], /text \/ bg/);
});

test("mid-tone background locks can still reach black or white", () => {
  for (const bg of ["#757575", "#777777", "#d01239"]) {
    assert.deepEqual(warnings(generate(true, { bg }, () => 0.25)), []);
  }
});
