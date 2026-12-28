+++
title = "TUI Themes"
description = "Switch between gori's built-in colour themes, or drop in your own."
weight = 100

[extra]
group = "Customize"
shot = "theme-dancheong"
+++

Switch between light and dark themes or create your own colour palette.

[Open the Theme Playground](/themes/) to compare built-ins, lock your favourite colours and download a custom palette.

Switching between English and Korean keeps your edits, locked colours and generation mode. **Share** copies a link with just the palette. If a contrast warning appears, expand it to see which colours are hard to read together.

Add an [ASCII wallpaper to the project picker](/guide/wallpapers/) and its colours will follow your theme.

<details class="theme-list">
<summary>Browse all 34 built-in themes</summary>

gori ships thirty-four built-in colour themes, including `goridark` (the default), `goriday`, `dancheong`, `hanji`, `latte`, `espresso`, `tokyonight`, `gruvbox`, `nord`, `dracula`, `solarized_light`, `rosepine_dawn`, `catppuccin_mocha`, `monokai`, `everforest`, `onedark`, `kanagawa`, `github_dark`, `zenburn`, `synthwave84`, `cyberpunk`, `matrix`, `cobalt2`, `high_contrast`, `github_light`, `gruvbox_light`, `one_light`, `ayu_light`, `rosepine`, `tokyonight_day`, `solarized_dark`, `everforest_light`, `cheongja` (light celadon), and `najeon` (dark with mother-of-pearl accents).

</details>

## Switching Themes

Open Settings with `Ctrl-,` (or the `⚙` chip in the top bar), go to **Appearance**, and press `↵` on the **Theme** row. The row previews the current theme inline, with its name and a small swatch of its palette. `Ctrl-P` → **Settings: Theme** opens the same picker in one step.

The picker is a vertical, scrollable list. Each row shows a small swatch of the theme's palette, and selecting a row previews it live. Press `r` to preview a random theme from the list. `Enter` saves the choice. Press `Esc` and confirm to discard changes.

<figure class="tui-shot">
  <img src="/images/tui/appearance-themes.svg" alt="Theme picker with a row of colour swatches beside each theme name" width="1206" height="466" loading="lazy" decoding="async">
  <figcaption>Move between <strong>dancheong</strong> and <strong>hanji</strong> with <code>↑</code> and <code>↓</code> to compare a dark theme with a light one.</figcaption>
</figure>

`Ctrl-,` works in the project picker too, so you can set your theme on first launch before opening a project. Every form section is editable there, but Theme is the only opener that works. The other openers (Tabs, Env, Hotkeys, the Keyset playground, hostname overrides, and User-Agents) need a project open.

In the project picker, `r` also previews a random theme and `Esc` restores the previous one immediately.

Here is the same History view in six of the built-ins:

<div class="tui-gallery">
  <figure>
    <img src="/images/tui/theme-goridark.svg" alt="gori History tab in the goridark theme: near-black canvas with a subtle gold focus outline" width="1206" height="520">
    <figcaption>goridark (default)</figcaption>
  </figure>
  <figure>
    <img src="/images/tui/theme-goriday.svg" alt="gori History tab in the goriday light theme: warm off-white canvas with dark text" width="1206" height="520" loading="lazy" decoding="async">
    <figcaption>goriday (light)</figcaption>
  </figure>
  <figure>
    <img src="/images/tui/theme-tokyonight.svg" alt="gori History tab in the tokyonight theme: deep blue canvas with cool accent colours" width="1206" height="520" loading="lazy" decoding="async">
    <figcaption>tokyonight</figcaption>
  </figure>
  <figure>
    <img src="/images/tui/theme-gruvbox.svg" alt="gori History tab in the gruvbox theme: warm dark canvas with retro amber and green accents" width="1206" height="520" loading="lazy" decoding="async">
    <figcaption>gruvbox</figcaption>
  </figure>
  <figure>
    <img src="/images/tui/theme-dancheong.svg" alt="gori History tab in the dancheong theme: green-black lacquer canvas carrying the vivid obangsaek pigments of a painted temple beam, with a gilt focus outline" width="1206" height="520" loading="lazy" decoding="async">
    <figcaption>dancheong</figcaption>
  </figure>
  <figure>
    <img src="/images/tui/theme-hanji.svg" alt="gori History tab in the hanji light theme: warm ivory mulberry-paper canvas written in ink, with an indigo focus outline" width="1206" height="520" loading="lazy" decoding="async">
    <figcaption>hanji (light)</figcaption>
  </figure>
</div>

## Custom Themes

You can add your own themes as JSON files, dropped into:

```
~/.gori/themes/<name>.json
```

(`~/.gori` is the gori home directory. Override it with `$GORI_HOME`.) The file name is the theme name. `ocean.json` becomes the theme `ocean`. Custom themes appear in the picker after the built-ins, in file-name order. gori loads them at startup and again each time you open the theme picker, so you can drop a file in and reopen it without restarting.

### Format

A theme is a JSON object mapping palette fields to `#rrggbb` hex colours. Use the optional `"base"` key to inherit every colour you don't override from a built-in theme, so a theme can override a single colour:

```json
{
  "base": "goridark",
  "accent": "#ff33cc",
  "syn_header": "#33ccff"
}
```

Without `"base"`, the default (`goridark`) supplies any omitted colour.

### A Full Theme

This lists every field. Each one inherits from `base` when omitted:

```json
{
  "base": "goridark",

  "bg":            "#0a0a0b",
  "panel":         "#141417",
  "elevated":      "#1b1b1f",
  "border":        "#2a2a30",
  "border_focus":  "#3a3a42",
  "focus_gold":    "#d9c28b",
  "accent":        "#fafafa",
  "accent_bg":     "#26262c",
  "selection_dim": "#19191c",
  "text":          "#c8c8cc",
  "text_bright":   "#fafafa",
  "muted":         "#6f6f77",
  "green":         "#52c77a",
  "yellow":        "#d6a13a",
  "red":           "#e5534b",
  "orange":        "#d9813f",
  "syn_header":    "#82a8c4",
  "syn_string":    "#8fb87a",
  "syn_number":    "#ca9b6a",
  "syn_literal":   "#b08ec2",
  "syn_comment":   "#6f8172",
  "syn_keyword":   "#d08c9a"
}
```

| Field | Used For |
|-------|----------|
| `bg` | The canvas (main background) |
| `panel` | Top bar, status bar, overlays |
| `elevated` | Header bands, active segments |
| `border` | Resting hairline dividers |
| `border_focus` | The outline of an active modal card |
| `focus_gold` | The focused body pane's outline |
| `accent` | The highlight colour (selection marker, emphasis) |
| `accent_bg` | The selection band in the focused pane |
| `selection_dim` | The selection band in an unfocused pane |
| `text` | Body text |
| `text_bright` | Emphasised / active text |
| `muted` | Secondary / dimmed text |
| `green` | 2xx status |
| `yellow` | 4xx status |
| `red` | 5xx status / errors |
| `orange` | Accent for warnings |
| `syn_header` | Header/field names, JSON keys, tag names |
| `syn_string` | Quoted strings |
| `syn_number` | Numbers, tag attribute names |
| `syn_literal` | `true` / `false` / `null` |
| `syn_comment` | Comments (GraphQL `#`, JSONC `//`, HTML `<!-- -->`) |
| `syn_keyword` | Language keywords, auth schemes |

### Notes

- `"base"` must name a built-in theme. A custom theme can't be the base of another, and an unknown base falls back to `goridark`.
- The file name is normalised to lower-case `a-z 0-9 - _`, and other characters are dropped (`My Theme!.json` → `mytheme`).
- A file whose name collides with a built-in (e.g. `goridark.json`) is ignored. The built-ins can't be redefined.
- An unreadable file, invalid JSON, or a non-object is skipped. A malformed colour falls back to the `base` value, and the rest of the theme still loads. A broken theme file never crashes the TUI.
- For readability, keep your functional colours (text, status, syntax) well-contrasted against `bg`. The built-ins target WCAG AA (≥ 4.5:1).

## Next Steps

- [Hotkeys](/guide/hotkeys/): rebind gori's keyboard shortcuts the same way
- [Settings](/guide/settings/): the Settings modal and every section in it
- [Configuration](/getting-started/configuration/): where `settings.json` lives and what else it holds
