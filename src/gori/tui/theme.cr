require "json"
require "../paths"
require "./cell_style"

module Gori::Tui
  # The TUI colour palette. gori ships thirty-four themes — GORIDARK (the default; a
  # monochrome palette in the spirit of Grok Build: near-black canvas, white/grey
  # text, a white highlight, hairline dividers), GORIDAY (the same relationships
  # inverted onto an off-white canvas with dark ink), DANCHEONG (Korean temple-beam
  # ornament — obangsaek pigments on a dark green-black lacquer canvas), HANJI
  # (Korean mulberry paper — ink text and natural-dye accents on warm ivory;
  # DANCHEONG's light pair), LATTE (a soft, cool light palette inspired by
  # Catppuccin Latte — lavender-grey paper with pastel-but-AA accents), ESPRESSO (a
  # warm, slightly muddy dark-brown palette with tan text + earthy accents),
  # TOKYONIGHT (the popular dark blue palette), GRUVBOX (the warm retro dark
  # palette), NORD (the cool arctic blue-grey palette), DRACULA (the popular
  # high-contrast purple palette), SOLARIZED_LIGHT (the iconic cream/beige light
  # palette), ROSEPINE_DAWN (a soft rosy light palette), CATPPUCCIN_MOCHA (the
  # popular dark lavender-tinted palette), MONOKAI (the classic olive-dark
  # code-editor palette), EVERFOREST (a muted, forest-green-toned dark palette),
  # ONEDARK (the Atom/VS Code blue-grey dark palette), KANAGAWA (an ink-dark palette
  # after Hokusai's Great Wave), GITHUB_DARK (GitHub's Primer dark palette), ZENBURN
  # (the classic low-contrast grey-green dark palette), SYNTHWAVE84 (the neon
  # retro-futurist palette after the famous VS Code theme), CYBERPUNK (neon
  # yellow/cyan/red on a near-black night-city canvas), MATRIX (green
  # phosphor-on-black in the spirit of the classic CRT terminal), COBALT2 (Wes
  # Bos's vivid cobalt-blue palette with the signature yellow), HIGH_CONTRAST (a
  # maximum-contrast black/white accessibility palette after VS Code's High
  # Contrast), GITHUB_LIGHT (GitHub's Primer light palette on pure white),
  # GRUVBOX_LIGHT (GRUVBOX's warm cream light counterpart), ONE_LIGHT (the Atom One
  # Light grey-white palette), AYU_LIGHT (a bright light palette with Ayu's orange
  # accent), ROSEPINE (the deep-indigo dark base that ROSEPINE_DAWN inverts),
  # TOKYONIGHT_DAY (TOKYONIGHT's official light counterpart on a cool blue-grey
  # canvas), SOLARIZED_DARK (SOLARIZED_LIGHT's dark pair on the deep teal base03),
  # EVERFOREST_LIGHT (EVERFOREST's official light variant on warm paper), CHEONGJA
  # (light Korean celadon) and NAJEON (dark mother-of-pearl inlay). Only HTTP
  # status keeps functional colour.
  #
  # `Termisu::Color` is a value struct, so colours can't be mutated in place to
  # re-theme. Instead one Palette is active at a time (`@@active`) and every colour
  # is exposed as a module accessor (`Theme.bg`, `Theme.accent`, …) that reads from
  # it — so switching themes is just swapping the active palette and bumping
  # `revision`. Render caches that BAKE colours (the styled head of a windowed body,
  # a text-area highlight overlay, …) compare `Theme.revision` and rebuild when it
  # changes; bodies styled per visible line pick up the new palette for free.
  module Theme
    # A full palette. Field names mirror the colour accessors (and the old
    # `Theme::CONST` names, lower-cased) so the macro below can generate them.
    record Palette,
      bg : Color, panel : Color, elevated : Color, border : Color, border_focus : Color,
      focus_gold : Color, accent : Color, accent_bg : Color, selection_dim : Color,
      text : Color, text_bright : Color, muted : Color,
      green : Color, yellow : Color, red : Color, orange : Color,
      syn_header : Color, syn_string : Color, syn_number : Color, syn_literal : Color,
      syn_comment : Color, syn_keyword : Color

    GORIDARK = Palette.new(
      bg: Color.from_hex("#0a0a0b"),            # near-black canvas
      panel: Color.from_hex("#141417"),         # top bar / status / overlays (lifted)
      elevated: Color.from_hex("#1b1b1f"),      # one notch above PANEL: header band, active segment
      border: Color.from_hex("#2a2a30"),        # hairline dividers (resting)
      border_focus: Color.from_hex("#3a3a42"),  # brighter hairline for an active modal card
      focus_gold: Color.from_hex("#d9c28b"),    # logo body gold (gori-wallpaper.webp / gori.svg) — brand mark + focus outline
      accent: Color.from_hex("#fafafa"),        # the white highlight (Grok signature)
      accent_bg: Color.from_hex("#26262c"),     # selection band (focused pane)
      selection_dim: Color.from_hex("#19191c"), # selection band (unfocused pane)
      text: Color.from_hex("#c8c8cc"),          # body text
      text_bright: Color.from_hex("#fafafa"),   # emphasis / active
      muted: Color.from_hex("#6f6f77"),         # secondary
      green: Color.from_hex("#52c77a"),         # 2xx
      yellow: Color.from_hex("#d6a13a"),        # 4xx
      red: Color.from_hex("#e5534b"),           # 5xx / error
      orange: Color.from_hex("#d9813f"),
      # Low-saturation syntax accents so they sit calmly on the near-black canvas.
      syn_header: Color.from_hex("#82a8c4"),  # header/field names, JSON keys, tag names
      syn_string: Color.from_hex("#8fb87a"),  # quoted strings
      syn_number: Color.from_hex("#ca9b6a"),  # numbers, tag attribute names
      syn_literal: Color.from_hex("#b08ec2"), # true / false / null
      syn_comment: Color.from_hex("#6f8172"), # comments (GraphQL #, JSONC //, HTML <!-- -->)
      syn_keyword: Color.from_hex("#d08c9a"), # language keywords / auth schemes
    )

    # The GORIDARK relationships inverted onto an off-white canvas: BG lightest,
    # panels a step toward contrast, the highlight is dark ink (mirroring the
    # white-on-dark signature). Functional colours are darkened/desaturated to clear
    # WCAG AA contrast on white (pure yellow/green are unreadable on a light canvas).
    GORIDAY = Palette.new(
      bg: Color.from_hex("#faf9f7"),            # warm off-white canvas
      panel: Color.from_hex("#f0efea"),         # top bar / status / overlays (faint warm grey)
      elevated: Color.from_hex("#e7e5de"),      # header band, active segment (one notch more)
      border: Color.from_hex("#a89a86"),        # hairline dividers (resting) — 2.6:1, a visible-but-subtle line
      border_focus: Color.from_hex("#9c9180"),  # brighter hairline for an active modal card (~3:1)
      focus_gold: Color.from_hex("#8a6a28"),    # light-logo deep gold (--grad-logo tail); ~4.8:1 on paper for focus/brand
      accent: Color.from_hex("#1b1b1d"),        # the highlight ink (mirrors GORIDARK's white highlight)
      accent_bg: Color.from_hex("#dbd6ca"),     # selection band (focused pane) — deepened for a visible focus band on light (1.38:1)
      selection_dim: Color.from_hex("#eeece5"), # selection band (unfocused pane)
      text: Color.from_hex("#33322f"),          # body text (ink)
      text_bright: Color.from_hex("#111110"),   # emphasis / active (near-black)
      muted: Color.from_hex("#6b6454"),         # secondary — AA on canvas (5.6:1) AND on selection bands (4.4:1)
      green: Color.from_hex("#1f7a40"),         # 2xx (AA: 5.1:1 on canvas)
      yellow: Color.from_hex("#8a5d0a"),        # 4xx (dark amber — pure yellow is invisible on white; 5.5:1)
      red: Color.from_hex("#c23b32"),           # 5xx / error (5.0:1)
      orange: Color.from_hex("#9d5a1a"),        # (5.1:1)
      syn_header: Color.from_hex("#2f6d99"),    # header/field names, JSON keys, tag names
      syn_string: Color.from_hex("#2f7a30"),    # quoted strings (AA: 5.1:1)
      syn_number: Color.from_hex("#9c5d1f"),    # numbers, tag attribute names
      syn_literal: Color.from_hex("#864f9e"),   # true / false / null
      syn_comment: Color.from_hex("#6d774f"),   # comments (GraphQL #, JSONC //, HTML <!-- -->)
      syn_keyword: Color.from_hex("#a8386a"),   # language keywords / auth schemes
    )

    # A soft, cool light palette inspired by Catppuccin Latte: a lavender-grey
    # "paper" canvas with a dark blue-grey ink. The base/surfaces/text keep the
    # recognizable Latte tones; the functional + syntax hues are the Latte accents
    # darkened to clear WCAG AA (≥4.5:1) on the light base (the pastels are too
    # faint as-is — same treatment as GORIDAY).
    LATTE = Palette.new(
      bg: Color.from_hex("#eff1f5"),            # Latte base — lavender-grey paper
      panel: Color.from_hex("#e6e9ef"),         # top bar / status / overlays (mantle)
      elevated: Color.from_hex("#dce0e8"),      # header band, active segment (crust)
      border: Color.from_hex("#9498a8"),        # hairline dividers (resting) — 2.5:1, visible-but-subtle
      border_focus: Color.from_hex("#7c7f93"),  # brighter hairline for an active modal card (~3.5:1)
      focus_gold: Color.from_hex("#8a640c"),    # focused body pane outline (deepened so it clearly reads on light, 4.8:1)
      accent: Color.from_hex("#4c4f69"),        # the highlight ink (Latte text)
      accent_bg: Color.from_hex("#ccd2e2"),     # selection band (focused pane) — deepened for a visible focus band on light (1.34:1)
      selection_dim: Color.from_hex("#e2e5ee"), # selection band (unfocused pane)
      text: Color.from_hex("#4c4f69"),          # body text (Latte text)
      text_bright: Color.from_hex("#3a3d52"),   # emphasis / active (darker ink)
      muted: Color.from_hex("#5f6178"),         # secondary — AA on canvas (5.4:1) + on selection bands (4.4:1)
      green: Color.from_hex("#2f7d1f"),         # 2xx (AA: 4.6:1)
      yellow: Color.from_hex("#8f6410"),        # 4xx (4.6:1)
      red: Color.from_hex("#c20d35"),           # 5xx / error (5.5:1)
      orange: Color.from_hex("#aa4408"),        # (5.3:1)
      syn_header: Color.from_hex("#2060c8"),    # header/field names, JSON keys, tag names (blue)
      syn_string: Color.from_hex("#2f7d1f"),    # quoted strings (green)
      syn_number: Color.from_hex("#bd2f43"),    # numbers, tag attribute names (maroon)
      syn_literal: Color.from_hex("#7a30d6"),   # true / false / null (mauve)
      syn_comment: Color.from_hex("#616a4d"),   # comments (green-grey)
      syn_keyword: Color.from_hex("#b83a8f"),   # language keywords / auth schemes (magenta)
    )

    # A warm, slightly muddy dark-brown palette: espresso-brown canvas, tan body
    # text, a warm cream highlight, and earthy/olive accents. Functional + syntax
    # colours clear AA (≥5.7:1) on the brown canvas.
    ESPRESSO = Palette.new(
      bg: Color.from_hex("#2b2018"),            # muddy dark-brown canvas
      panel: Color.from_hex("#332a20"),         # top bar / status / overlays (lifted brown)
      elevated: Color.from_hex("#3d3226"),      # header band, active segment
      border: Color.from_hex("#4d4030"),        # hairline dividers (resting)
      border_focus: Color.from_hex("#63513c"),  # brighter hairline for an active modal card
      focus_gold: Color.from_hex("#d2a86a"),    # focused body pane outline (warm gold, 7.2:1)
      accent: Color.from_hex("#f2e7d5"),        # warm cream highlight
      accent_bg: Color.from_hex("#4a3c2c"),     # selection band (focused pane)
      selection_dim: Color.from_hex("#3a2f23"), # selection band (unfocused pane)
      text: Color.from_hex("#d8c6a8"),          # body text (warm tan)
      text_bright: Color.from_hex("#f5ecdb"),   # emphasis / active
      muted: Color.from_hex("#b29d80"),         # secondary — readable on the brown canvas + selection bands
      green: Color.from_hex("#a3b16a"),         # 2xx (olive)
      yellow: Color.from_hex("#e0b56a"),        # 4xx (amber)
      red: Color.from_hex("#e08368"),           # 5xx / error (warm terracotta-red)
      orange: Color.from_hex("#d99356"),
      syn_header: Color.from_hex("#8fb0b0"),  # header/field names, JSON keys, tag names (dusty teal)
      syn_string: Color.from_hex("#a3b16a"),  # quoted strings (olive)
      syn_number: Color.from_hex("#d99356"),  # numbers, tag attribute names (warm orange)
      syn_literal: Color.from_hex("#c79bc0"), # true / false / null (dusty mauve)
      syn_comment: Color.from_hex("#9c8c6c"), # comments (dim tan)
      syn_keyword: Color.from_hex("#db9aa8"), # language keywords / auth schemes (dusty rose)
    )

    # The popular Tokyo Night palette: deep blue-purple canvas with bright,
    # saturated accents. Functional colours are the upstream Tokyo Night hues
    # (already AA on the dark canvas); the comment/muted tone is lifted slightly
    # from upstream so secondary text clears our readability guard.
    TOKYONIGHT = Palette.new(
      bg: Color.from_hex("#1a1b26"),            # deep blue-purple canvas
      panel: Color.from_hex("#1f2335"),         # top bar / status / overlays (lifted)
      elevated: Color.from_hex("#292e42"),      # header band, active segment
      border: Color.from_hex("#3b4261"),        # hairline dividers (resting)
      border_focus: Color.from_hex("#545c7e"),  # brighter hairline for an active modal card
      focus_gold: Color.from_hex("#7aa2f7"),    # focused body pane outline (Tokyo Night blue, 6.8:1)
      accent: Color.from_hex("#c0caf5"),        # bright lavender-white highlight
      accent_bg: Color.from_hex("#2e3c64"),     # selection band (focused pane)
      selection_dim: Color.from_hex("#232a45"), # selection band (unfocused pane)
      text: Color.from_hex("#a9b1d6"),          # body text
      text_bright: Color.from_hex("#c0caf5"),   # emphasis / active
      muted: Color.from_hex("#7c86af"),         # secondary (lifted comment tone, 4.8:1 on canvas)
      green: Color.from_hex("#9ece6a"),         # 2xx
      yellow: Color.from_hex("#e0af68"),        # 4xx
      red: Color.from_hex("#f7768e"),           # 5xx / error
      orange: Color.from_hex("#ff9e64"),
      syn_header: Color.from_hex("#7aa2f7"),  # header/field names, JSON keys, tag names (blue)
      syn_string: Color.from_hex("#9ece6a"),  # quoted strings (green)
      syn_number: Color.from_hex("#ff9e64"),  # numbers, tag attribute names (orange)
      syn_literal: Color.from_hex("#bb9af7"), # true / false / null (magenta)
      syn_comment: Color.from_hex("#6b74a3"), # comments (lifted blue-grey)
      syn_keyword: Color.from_hex("#f294a4"), # language keywords / auth schemes (rose)
    )

    # The warm retro Gruvbox (dark, medium) palette: a muddy brown-grey canvas with
    # cream text and the recognizable earthy Gruvbox accents. The functional red is
    # lifted a touch from upstream's #fb4934 so it clears AA on the canvas.
    GRUVBOX = Palette.new(
      bg: Color.from_hex("#282828"),            # gruvbox bg0 — muddy brown-grey canvas
      panel: Color.from_hex("#32302f"),         # top bar / status / overlays (bg0_s, lifted)
      elevated: Color.from_hex("#3c3836"),      # header band, active segment (bg1)
      border: Color.from_hex("#504945"),        # hairline dividers (resting, bg2)
      border_focus: Color.from_hex("#665c54"),  # brighter hairline for an active modal card (bg3)
      focus_gold: Color.from_hex("#d79921"),    # focused body pane outline (gruvbox yellow, 5.9:1)
      accent: Color.from_hex("#fbf1c7"),        # the highlight (gruvbox fg0 cream)
      accent_bg: Color.from_hex("#45403d"),     # selection band (focused pane)
      selection_dim: Color.from_hex("#363230"), # selection band (unfocused pane)
      text: Color.from_hex("#ebdbb2"),          # body text (gruvbox fg1)
      text_bright: Color.from_hex("#fbf1c7"),   # emphasis / active (fg0)
      muted: Color.from_hex("#a89984"),         # secondary (gruvbox gray/fg4, 5.3:1)
      green: Color.from_hex("#b8bb26"),         # 2xx (bright green)
      yellow: Color.from_hex("#fabd2f"),        # 4xx (bright yellow)
      red: Color.from_hex("#fb6055"),           # 5xx / error (lifted bright red, 4.9:1)
      orange: Color.from_hex("#fe8019"),        # (bright orange)
      syn_header: Color.from_hex("#83a598"),    # header/field names, JSON keys, tag names (blue)
      syn_string: Color.from_hex("#b8bb26"),    # quoted strings (green)
      syn_number: Color.from_hex("#d3869b"),    # numbers, tag attribute names (purple)
      syn_literal: Color.from_hex("#8ec07c"),   # true / false / null (aqua)
      syn_comment: Color.from_hex("#928374"),   # comments (gruvbox gray)
      syn_keyword: Color.from_hex("#f2846b"),   # language keywords / auth schemes (red-orange)
    )

    # The cool arctic Nord palette: a desaturated blue-grey (Polar Night) canvas with
    # Snow Storm text and the Frost/Aurora accents. The Aurora red/orange and the
    # purple are lightened from upstream so they clear AA on the muted canvas.
    NORD = Palette.new(
      bg: Color.from_hex("#2e3440"),            # nord0 — Polar Night canvas
      panel: Color.from_hex("#333b4a"),         # top bar / status / overlays (lifted)
      elevated: Color.from_hex("#3b4252"),      # header band, active segment (nord1)
      border: Color.from_hex("#434c5e"),        # hairline dividers (resting, nord2)
      border_focus: Color.from_hex("#4c566a"),  # brighter hairline for an active modal card (nord3)
      focus_gold: Color.from_hex("#ebcb8b"),    # focused body pane outline (nord13 yellow, 8:1)
      accent: Color.from_hex("#eceff4"),        # the highlight (nord6 Snow Storm)
      accent_bg: Color.from_hex("#3f4a5c"),     # selection band (focused pane)
      selection_dim: Color.from_hex("#353d4b"), # selection band (unfocused pane)
      text: Color.from_hex("#d8dee9"),          # body text (nord4)
      text_bright: Color.from_hex("#eceff4"),   # emphasis / active (nord6)
      muted: Color.from_hex("#8d99ae"),         # secondary (lifted nord3 tone, 4.3:1)
      green: Color.from_hex("#a3be8c"),         # 2xx (nord14)
      yellow: Color.from_hex("#ebcb8b"),        # 4xx (nord13)
      red: Color.from_hex("#dd8a94"),           # 5xx / error (lifted aurora red, 4.8:1)
      orange: Color.from_hex("#d99a7d"),        # (lifted aurora orange, 5.3:1)
      syn_header: Color.from_hex("#88c0d0"),    # header/field names, JSON keys, tag names (frost cyan)
      syn_string: Color.from_hex("#a3be8c"),    # quoted strings (green)
      syn_number: Color.from_hex("#d3a3b3"),    # numbers, tag attribute names (soft maroon)
      syn_literal: Color.from_hex("#c49bc0"),   # true / false / null (lifted purple)
      syn_comment: Color.from_hex("#859bb0"),   # comments (frost grey)
      syn_keyword: Color.from_hex("#8fb0d6"),   # language keywords / auth schemes (frost blue)
    )

    # The popular high-contrast Dracula palette: a blue-tinted charcoal canvas with
    # off-white text and the vivid Dracula accents (pink, purple, cyan, green). The
    # bright upstream hues already clear AA; the comment/muted tone is lifted so
    # secondary text stays legible.
    DRACULA = Palette.new(
      bg: Color.from_hex("#282a36"),            # dracula background — blue-charcoal canvas
      panel: Color.from_hex("#2f313f"),         # top bar / status / overlays (lifted)
      elevated: Color.from_hex("#383a4a"),      # header band, active segment
      border: Color.from_hex("#44475a"),        # hairline dividers (resting, current line)
      border_focus: Color.from_hex("#565a75"),  # brighter hairline for an active modal card
      focus_gold: Color.from_hex("#f1fa8c"),    # focused body pane outline (dracula yellow)
      accent: Color.from_hex("#f8f8f2"),        # the highlight (dracula foreground)
      accent_bg: Color.from_hex("#3d4058"),     # selection band (focused pane)
      selection_dim: Color.from_hex("#313342"), # selection band (unfocused pane)
      text: Color.from_hex("#f8f8f2"),          # body text (dracula foreground)
      text_bright: Color.from_hex("#ffffff"),   # emphasis / active
      muted: Color.from_hex("#8a8fb0"),         # secondary (lifted comment tone, 4.5:1)
      green: Color.from_hex("#50fa7b"),         # 2xx
      yellow: Color.from_hex("#f1fa8c"),        # 4xx
      red: Color.from_hex("#ff6e6e"),           # 5xx / error (lifted red)
      orange: Color.from_hex("#ffb86c"),
      syn_header: Color.from_hex("#8be9fd"),  # header/field names, JSON keys, tag names (cyan)
      syn_string: Color.from_hex("#f1fa8c"),  # quoted strings (yellow)
      syn_number: Color.from_hex("#bd93f9"),  # numbers, tag attribute names (purple)
      syn_literal: Color.from_hex("#ff79c6"), # true / false / null (pink)
      syn_comment: Color.from_hex("#7d8ac2"), # comments (lifted dracula comment)
      syn_keyword: Color.from_hex("#bd93f9"), # language keywords / auth schemes (purple)
    )

    # The iconic Solarized Light palette: a warm cream/beige "paper" canvas (base3)
    # with blue-grey ink (base00/base01) and the recognizable Solarized accents. The
    # accents are darkened from upstream (which targets a fixed tone, not AA on paper)
    # so every functional colour clears WCAG AA on the light base — the light-theme
    # treatment applied to GORIDAY/LATTE.
    SOLARIZED_LIGHT = Palette.new(
      bg: Color.from_hex("#fdf6e3"),            # base3 — warm cream paper canvas
      panel: Color.from_hex("#eee8d5"),         # top bar / status / overlays (base2)
      elevated: Color.from_hex("#e4ddc8"),      # header band, active segment (one notch more)
      border: Color.from_hex("#ac9f80"),        # hairline dividers (resting) — 2.4:1, visible-but-subtle
      border_focus: Color.from_hex("#9c8e6e"),  # brighter hairline for an active modal card (~3:1)
      focus_gold: Color.from_hex("#886400"),    # focused body pane outline (deepened solarized yellow, clearly reads on paper, 5.0:1)
      accent: Color.from_hex("#586e75"),        # the highlight ink (base01)
      accent_bg: Color.from_hex("#e0d8bf"),     # selection band (focused pane) — deepened for a visible focus band on light (1.32:1)
      selection_dim: Color.from_hex("#f2ebd8"), # selection band (unfocused pane)
      text: Color.from_hex("#556a72"),          # body text (base00, slightly deepened — 5.3:1)
      text_bright: Color.from_hex("#3f5359"),   # emphasis / active (darker ink)
      muted: Color.from_hex("#726a51"),         # secondary — AA on canvas (5.0:1) + stays legible on the deepened selection band (3.8:1)
      green: Color.from_hex("#5e6b00"),         # 2xx (darkened solarized green, 5.4:1)
      yellow: Color.from_hex("#8a6a00"),        # 4xx (darkened amber, 4.7:1)
      red: Color.from_hex("#cb2f2b"),           # 5xx / error (4.9:1)
      orange: Color.from_hex("#bd4712"),        # (4.8:1)
      syn_header: Color.from_hex("#1f74b3"),    # header/field names, JSON keys, tag names (blue)
      syn_string: Color.from_hex("#5e6b00"),    # quoted strings (green)
      syn_number: Color.from_hex("#167068"),    # numbers, tag attribute names (cyan)
      syn_literal: Color.from_hex("#6455bd"),   # true / false / null (violet)
      syn_comment: Color.from_hex("#6b7266"),   # comments (base grey)
      syn_keyword: Color.from_hex("#b32d6e"),   # language keywords / auth schemes (magenta)
    )

    # The Rosé Pine Dawn palette: a soft rosy "paper" canvas with muted blue-violet
    # ink and elegant, low-saturation accents. The golds/roses/greens are darkened
    # from upstream so every functional colour clears WCAG AA on the light base.
    ROSEPINE_DAWN = Palette.new(
      bg: Color.from_hex("#faf4ed"),            # dawn base — soft rosy paper canvas
      panel: Color.from_hex("#f2e9e1"),         # top bar / status / overlays (overlay)
      elevated: Color.from_hex("#e9ddd2"),      # header band, active segment
      border: Color.from_hex("#b39c85"),        # hairline dividers (resting) — 2.4:1, visible-but-subtle
      border_focus: Color.from_hex("#ab917b"),  # brighter hairline for an active modal card
      focus_gold: Color.from_hex("#8f6410"),    # focused body pane outline (deepened dawn gold, clearly reads on light, 4.8:1)
      accent: Color.from_hex("#575279"),        # the highlight ink (dawn text)
      accent_bg: Color.from_hex("#e0d4c4"),     # selection band (focused pane) — deepened for a visible focus band on light (1.34:1)
      selection_dim: Color.from_hex("#f0e8de"), # selection band (unfocused pane)
      text: Color.from_hex("#575279"),          # body text (dawn text, 6.7:1)
      text_bright: Color.from_hex("#423d5c"),   # emphasis / active (darker ink)
      muted: Color.from_hex("#6c6883"),         # secondary — AA on canvas (4.9:1) + stays legible on the deepened selection band (3.6:1)
      green: Color.from_hex("#467730"),         # 2xx (sage green, darkened — 4.9:1)
      yellow: Color.from_hex("#8a6410"),        # 4xx (darkened dawn gold, 4.9:1)
      red: Color.from_hex("#b03a56"),           # 5xx / error (dawn love, 5.4:1)
      orange: Color.from_hex("#a5501f"),        # (darkened terracotta, 5.1:1)
      syn_header: Color.from_hex("#286983"),    # header/field names, JSON keys, tag names (dawn pine)
      syn_string: Color.from_hex("#467730"),    # quoted strings (sage green)
      syn_number: Color.from_hex("#96611e"),    # numbers, tag attribute names (warm brown)
      syn_literal: Color.from_hex("#7a5fa0"),   # true / false / null (dawn iris)
      syn_comment: Color.from_hex("#6f6a54"),   # comments (muted olive)
      syn_keyword: Color.from_hex("#a5445f"),   # language keywords / auth schemes (dawn rose)
    )

    # The popular Catppuccin Mocha palette: a dark blue-purple canvas with the
    # recognizable pastel Catppuccin accents. The bright upstream hues already clear
    # AA on the canvas, so they're used as-is.
    CATPPUCCIN_MOCHA = Palette.new(
      bg: Color.from_hex("#1e1e2e"),            # base — dark blue-purple canvas
      panel: Color.from_hex("#26283a"),         # top bar / status / overlays (lifted)
      elevated: Color.from_hex("#313244"),      # header band, active segment (surface0)
      border: Color.from_hex("#45475a"),        # hairline dividers (resting, surface1)
      border_focus: Color.from_hex("#585b70"),  # brighter hairline for an active modal card (surface2)
      focus_gold: Color.from_hex("#f9e2af"),    # focused body pane outline (catppuccin yellow)
      accent: Color.from_hex("#b4befe"),        # the highlight (catppuccin lavender)
      accent_bg: Color.from_hex("#3a3d5c"),     # selection band (focused pane)
      selection_dim: Color.from_hex("#282b3f"), # selection band (unfocused pane)
      text: Color.from_hex("#cdd6f4"),          # body text (catppuccin text)
      text_bright: Color.from_hex("#ffffff"),   # emphasis / active
      muted: Color.from_hex("#9399b2"),         # secondary (overlay2, 5.8:1)
      green: Color.from_hex("#a6e3a1"),         # 2xx
      yellow: Color.from_hex("#f9e2af"),        # 4xx
      red: Color.from_hex("#f38ba8"),           # 5xx / error
      orange: Color.from_hex("#fab387"),        # peach
      syn_header: Color.from_hex("#89b4fa"),    # header/field names, JSON keys, tag names (blue)
      syn_string: Color.from_hex("#a6e3a1"),    # quoted strings (green)
      syn_number: Color.from_hex("#fab387"),    # numbers, tag attribute names (peach)
      syn_literal: Color.from_hex("#cba6f7"),   # true / false / null (mauve)
      syn_comment: Color.from_hex("#787c94"),   # comments (overlay grey)
      syn_keyword: Color.from_hex("#f2a0bd"),   # language keywords / auth schemes (pink)
    )

    # The classic Monokai code-editor palette: an olive-dark canvas with the
    # recognizable high-saturation lime/pink/orange accents. The iconic pink/red
    # (#f92672) is lifted to #fa518e so it clears AA on the canvas — the same
    # treatment other dark themes give an upstream hue that's too dim as-is.
    MONOKAI = Palette.new(
      bg: Color.from_hex("#272822"),            # classic Monokai olive-dark canvas
      panel: Color.from_hex("#2d2e27"),         # top bar / status / overlays (lifted)
      elevated: Color.from_hex("#3e3d32"),      # header band, active segment (current-line tone)
      border: Color.from_hex("#49483e"),        # hairline dividers (resting)
      border_focus: Color.from_hex("#5c5b50"),  # brighter hairline for an active modal card
      focus_gold: Color.from_hex("#e6db74"),    # focused body pane outline (monokai yellow)
      accent: Color.from_hex("#f8f8f2"),        # the highlight (monokai foreground)
      accent_bg: Color.from_hex("#4e4d3f"),     # selection band (focused pane)
      selection_dim: Color.from_hex("#333428"), # selection band (unfocused pane)
      text: Color.from_hex("#f8f8f2"),          # body text (monokai foreground)
      text_bright: Color.from_hex("#ffffff"),   # emphasis / active
      muted: Color.from_hex("#9f998d"),         # secondary (lifted comment tone, 5.3:1)
      green: Color.from_hex("#a6e22e"),         # 2xx (monokai lime)
      yellow: Color.from_hex("#e6db74"),        # 4xx
      red: Color.from_hex("#fa518e"),           # 5xx / error (lifted pink, 4.7:1)
      orange: Color.from_hex("#fd971f"),        # (monokai orange)
      syn_header: Color.from_hex("#66d9ef"),    # header/field names, JSON keys, tag names (cyan)
      syn_string: Color.from_hex("#e6db74"),    # quoted strings (yellow)
      syn_number: Color.from_hex("#fd971f"),    # numbers, tag attribute names (orange)
      syn_literal: Color.from_hex("#ae81ff"),   # true / false / null (purple)
      syn_comment: Color.from_hex("#8f8b76"),   # comments (lifted monokai comment)
      syn_keyword: Color.from_hex("#f76ea0"),   # language keywords / auth schemes (pink)
    )

    # A muted, forest-green-toned dark palette inspired by Everforest: a soft
    # blue-green canvas with warm cream text and low-saturation nature accents. The
    # signature red (#e67e80) is lifted a touch (#e78486) so it clears AA on the
    # canvas.
    EVERFOREST = Palette.new(
      bg: Color.from_hex("#2d353b"),            # everforest bg0 — soft blue-green canvas
      panel: Color.from_hex("#343f44"),         # top bar / status / overlays (bg1)
      elevated: Color.from_hex("#3d484d"),      # header band, active segment (bg2)
      border: Color.from_hex("#475258"),        # hairline dividers (resting, bg3)
      border_focus: Color.from_hex("#4f585e"),  # brighter hairline for an active modal card (bg4)
      focus_gold: Color.from_hex("#dbbc7f"),    # focused body pane outline (everforest yellow)
      accent: Color.from_hex("#e8e4cf"),        # the highlight (lightened everforest fg)
      accent_bg: Color.from_hex("#3f4a44"),     # selection band (focused pane)
      selection_dim: Color.from_hex("#343f3d"), # selection band (unfocused pane)
      text: Color.from_hex("#d3c6aa"),          # body text (everforest fg)
      text_bright: Color.from_hex("#e8e4cf"),   # emphasis / active
      muted: Color.from_hex("#8b968c"),         # secondary (everforest grey1, lifted; 4.1:1)
      green: Color.from_hex("#a7c080"),         # 2xx
      yellow: Color.from_hex("#dbbc7f"),        # 4xx
      red: Color.from_hex("#e78486"),           # 5xx / error (lifted, 4.8:1)
      orange: Color.from_hex("#e69875"),        # (everforest orange)
      syn_header: Color.from_hex("#7fbbb3"),    # header/field names, JSON keys, tag names (blue)
      syn_string: Color.from_hex("#a7c080"),    # quoted strings (green)
      syn_number: Color.from_hex("#e69875"),    # numbers, tag attribute names (orange)
      syn_literal: Color.from_hex("#d699b6"),   # true / false / null (purple)
      syn_comment: Color.from_hex("#87968b"),   # comments (everforest grey)
      syn_keyword: Color.from_hex("#e59aa0"),   # language keywords / auth schemes (soft red)
    )

    # The Atom/VS Code One Dark palette: a blue-grey canvas with the recognizable
    # soft red/green/purple accents. The signature red (#e06c75) is lifted a touch
    # (#e2757e) so it clears AA on the canvas, and the comment grey is lifted for
    # the muted tier — the same treatment other dark themes give dim upstream hues.
    ONEDARK = Palette.new(
      bg: Color.from_hex("#282c34"),            # one dark blue-grey canvas
      panel: Color.from_hex("#2f343e"),         # top bar / status / overlays (lifted)
      elevated: Color.from_hex("#3a3f4b"),      # header band, active segment
      border: Color.from_hex("#4b5263"),        # hairline dividers (resting, gutter grey)
      border_focus: Color.from_hex("#5c6370"),  # brighter hairline for an active modal card
      focus_gold: Color.from_hex("#e5c07b"),    # focused body pane outline (one dark yellow, 8.1:1)
      accent: Color.from_hex("#d7dae0"),        # the highlight (bright foreground)
      accent_bg: Color.from_hex("#3e4451"),     # selection band (focused pane, one dark selection)
      selection_dim: Color.from_hex("#31353f"), # selection band (unfocused pane)
      text: Color.from_hex("#abb2bf"),          # body text (one dark foreground)
      text_bright: Color.from_hex("#dcdfe4"),   # emphasis / active
      muted: Color.from_hex("#87909e"),         # secondary (lifted comment grey, 4.3:1)
      green: Color.from_hex("#98c379"),         # 2xx
      yellow: Color.from_hex("#e5c07b"),        # 4xx
      red: Color.from_hex("#e2757e"),           # 5xx / error (lifted, 4.7:1)
      orange: Color.from_hex("#d19a66"),
      syn_header: Color.from_hex("#61afef"),  # header/field names, JSON keys, tag names (blue)
      syn_string: Color.from_hex("#98c379"),  # quoted strings (green)
      syn_number: Color.from_hex("#d19a66"),  # numbers, tag attribute names (orange)
      syn_literal: Color.from_hex("#c678dd"), # true / false / null (purple)
      syn_comment: Color.from_hex("#848e81"), # comments (lifted comment grey)
      syn_keyword: Color.from_hex("#e08b93"), # language keywords / auth schemes (rose)
    )

    # The Kanagawa (Wave) palette, after Hokusai's Great Wave: a sumi-ink canvas
    # with warm fuji-white text and calm traditional-Japanese accents. The fuji
    # grey is lifted for the muted tier so it clears the secondary contrast bar.
    KANAGAWA = Palette.new(
      bg: Color.from_hex("#1f1f28"),            # sumiInk3 — ink-dark canvas
      panel: Color.from_hex("#2a2a37"),         # top bar / status / overlays (sumiInk4)
      elevated: Color.from_hex("#363646"),      # header band, active segment (sumiInk5)
      border: Color.from_hex("#45455f"),        # hairline dividers (resting)
      border_focus: Color.from_hex("#54546d"),  # brighter hairline for an active modal card (sumiInk6)
      focus_gold: Color.from_hex("#e6c384"),    # focused body pane outline (carp yellow, 9.7:1)
      accent: Color.from_hex("#dcd7ba"),        # the highlight (fuji white)
      accent_bg: Color.from_hex("#2d4f67"),     # selection band (focused pane, wave blue)
      selection_dim: Color.from_hex("#252535"), # selection band (unfocused pane)
      text: Color.from_hex("#dcd7ba"),          # body text (fuji white)
      text_bright: Color.from_hex("#f2ecdc"),   # emphasis / active
      muted: Color.from_hex("#9a998c"),         # secondary (lifted fuji grey, 5.7:1)
      green: Color.from_hex("#98bb6c"),         # 2xx (spring green)
      yellow: Color.from_hex("#e6c384"),        # 4xx (carp yellow)
      red: Color.from_hex("#ff5d62"),           # 5xx / error (peach red)
      orange: Color.from_hex("#ffa066"),        # surimi orange
      syn_header: Color.from_hex("#7e9cd8"),    # header/field names, JSON keys, tag names (crystal blue)
      syn_string: Color.from_hex("#98bb6c"),    # quoted strings (spring green)
      syn_number: Color.from_hex("#d27e99"),    # numbers, tag attribute names (sakura pink)
      syn_literal: Color.from_hex("#957fb8"),   # true / false / null (oni violet, 4.7:1)
      syn_comment: Color.from_hex("#847f74"),   # comments (lifted fuji grey)
      syn_keyword: Color.from_hex("#e0899a"),   # language keywords / auth schemes (wave red)
    )

    # The GitHub (Primer) dark palette: the near-black canvas of github.com's dark
    # mode with its bright blue/green/red accents and the light-blue string colour
    # of GitHub's own syntax highlighting. The bright hues clear AA as-is.
    GITHUB_DARK = Palette.new(
      bg: Color.from_hex("#0d1117"),            # primer canvas
      panel: Color.from_hex("#161b22"),         # top bar / status / overlays (canvas subtle)
      elevated: Color.from_hex("#21262d"),      # header band, active segment
      border: Color.from_hex("#30363d"),        # hairline dividers (resting, primer border)
      border_focus: Color.from_hex("#444c56"),  # brighter hairline for an active modal card
      focus_gold: Color.from_hex("#d29922"),    # focused body pane outline (primer yellow, 7.5:1)
      accent: Color.from_hex("#e6edf3"),        # the highlight (primer bright foreground)
      accent_bg: Color.from_hex("#2d3644"),     # selection band (focused pane)
      selection_dim: Color.from_hex("#1c2128"), # selection band (unfocused pane)
      text: Color.from_hex("#c9d1d9"),          # body text
      text_bright: Color.from_hex("#f0f6fc"),   # emphasis / active
      muted: Color.from_hex("#8b949e"),         # secondary (primer fg muted, 6.2:1)
      green: Color.from_hex("#3fb950"),         # 2xx
      yellow: Color.from_hex("#d29922"),        # 4xx
      red: Color.from_hex("#f85149"),           # 5xx / error
      orange: Color.from_hex("#ffa657"),
      syn_header: Color.from_hex("#79c0ff"),  # header/field names, JSON keys, tag names (constant blue)
      syn_string: Color.from_hex("#a5d6ff"),  # quoted strings (GitHub's light-blue strings)
      syn_number: Color.from_hex("#ffa657"),  # numbers, tag attribute names (orange)
      syn_literal: Color.from_hex("#d2a8ff"), # true / false / null (purple)
      syn_comment: Color.from_hex("#7d8590"), # comments (primer fg muted)
      syn_keyword: Color.from_hex("#ff7b72"), # language keywords / auth schemes (coral)
    )

    # The classic Zenburn palette: the famously easy-on-the-eyes mid-grey canvas
    # with soft pastel accents. A mid-grey canvas makes 4.5:1 demanding, so the
    # dimmer upstream hues step up one Zenburn tone (green+2, red+1) to clear AA.
    ZENBURN = Palette.new(
      bg: Color.from_hex("#3f3f3f"),            # zenburn mid-grey canvas
      panel: Color.from_hex("#494949"),         # top bar / status / overlays (lifted)
      elevated: Color.from_hex("#4f4f4f"),      # header band, active segment
      border: Color.from_hex("#5f5f5f"),        # hairline dividers (resting)
      border_focus: Color.from_hex("#6f6f6f"),  # brighter hairline for an active modal card
      focus_gold: Color.from_hex("#f0dfaf"),    # focused body pane outline (zenburn yellow, 8.0:1)
      accent: Color.from_hex("#ffffef"),        # the highlight (zenburn bright foreground)
      accent_bg: Color.from_hex("#55554d"),     # selection band (focused pane, 1.40:1)
      selection_dim: Color.from_hex("#494942"), # selection band (unfocused pane)
      text: Color.from_hex("#dcdccc"),          # body text (zenburn foreground)
      text_bright: Color.from_hex("#ffffef"),   # emphasis / active
      muted: Color.from_hex("#a5a595"),         # secondary (4.2:1)
      green: Color.from_hex("#9fc59f"),         # 2xx (green+2 — the base green sits below AA)
      yellow: Color.from_hex("#f0dfaf"),        # 4xx
      red: Color.from_hex("#dca3a3"),           # 5xx / error (red+1, 4.9:1 — the base rose is 4.1)
      orange: Color.from_hex("#dfaf8f"),
      syn_header: Color.from_hex("#93e0e3"),  # header/field names, JSON keys, tag names (function cyan)
      syn_string: Color.from_hex("#dca3a3"),  # quoted strings (zenburn's rose strings)
      syn_number: Color.from_hex("#dfaf8f"),  # numbers, tag attribute names (variable orange)
      syn_literal: Color.from_hex("#e39ccd"), # true / false / null (lifted magenta, 5.0:1)
      syn_comment: Color.from_hex("#8faf8f"), # comments (zenburn green-grey)
      syn_keyword: Color.from_hex("#efb3b3"), # language keywords / auth schemes (rose)
    )

    # The neon retro-futurist Synthwave '84 palette (after Robb Owen's famous VS
    # Code theme): a deep retro-purple canvas with hot-pink, cyan, and sunset
    # accents. The upstream neons are bright enough to clear AA as-is on the
    # purple canvas; only the red/hot-pink sit near the bar (4.7–4.8:1).
    SYNTHWAVE84 = Palette.new(
      bg: Color.from_hex("#241b2f"),            # deep retro-purple canvas
      panel: Color.from_hex("#2a2139"),         # top bar / status / overlays (lifted)
      elevated: Color.from_hex("#34294f"),      # header band, active segment
      border: Color.from_hex("#45356e"),        # hairline dividers (resting, violet)
      border_focus: Color.from_hex("#574685"),  # brighter hairline for an active modal card
      focus_gold: Color.from_hex("#fede5d"),    # focused body pane outline (neon sun yellow, 12.4:1)
      accent: Color.from_hex("#ff7edb"),        # the highlight (signature hot pink)
      accent_bg: Color.from_hex("#3d2d5e"),     # selection band (focused pane, 1.36:1)
      selection_dim: Color.from_hex("#2c2342"), # selection band (unfocused pane)
      text: Color.from_hex("#d8d0ea"),          # body text (pale lavender)
      text_bright: Color.from_hex("#f8f4ff"),   # emphasis / active
      muted: Color.from_hex("#8a8fc0"),         # secondary (lifted comment blue, 5.3:1)
      green: Color.from_hex("#72f1b8"),         # 2xx (the "pro tip" mint)
      yellow: Color.from_hex("#fede5d"),        # 4xx (neon sun yellow)
      red: Color.from_hex("#fe4450"),           # 5xx / error (neon red, 4.8:1)
      orange: Color.from_hex("#ff8b39"),        # (sunset orange)
      syn_header: Color.from_hex("#36f9f6"),    # header/field names, JSON keys, tag names (neon cyan)
      syn_string: Color.from_hex("#ff8b39"),    # quoted strings (synthwave's orange strings)
      syn_number: Color.from_hex("#f97e72"),    # numbers, tag attribute names (salmon)
      syn_literal: Color.from_hex("#f92aad"),   # true / false / null (hot magenta, 4.7:1)
      syn_comment: Color.from_hex("#848bbd"),   # comments (synthwave comment blue)
      syn_keyword: Color.from_hex("#ff7edb"),   # language keywords / auth schemes (hot pink)
    )

    # A neon cyberpunk palette: yellow/cyan/red neons on a near-black night-city
    # canvas — the unapologetic high-contrast look of the genre. The signature red
    # is lifted a touch (#ff1a4f) so it clears AA on the dark canvas.
    CYBERPUNK = Palette.new(
      bg: Color.from_hex("#0c0d16"),            # near-black night canvas
      panel: Color.from_hex("#12141f"),         # top bar / status / overlays (lifted)
      elevated: Color.from_hex("#191c2b"),      # header band, active segment
      border: Color.from_hex("#2b2f4a"),        # hairline dividers (resting)
      border_focus: Color.from_hex("#3c4166"),  # brighter hairline for an active modal card
      focus_gold: Color.from_hex("#fcee0a"),    # focused body pane outline (cyber yellow, 16:1)
      accent: Color.from_hex("#00f0ff"),        # the highlight (neon cyan)
      accent_bg: Color.from_hex("#212847"),     # selection band (focused pane, 1.35:1)
      selection_dim: Color.from_hex("#14172a"), # selection band (unfocused pane)
      text: Color.from_hex("#c6d2e2"),          # body text (cool grey-blue)
      text_bright: Color.from_hex("#eefcff"),   # emphasis / active (cyan-white)
      muted: Color.from_hex("#6f7896"),         # secondary (4.4:1)
      green: Color.from_hex("#00ff9f"),         # 2xx (neon spring green)
      yellow: Color.from_hex("#fcee0a"),        # 4xx (cyber yellow)
      red: Color.from_hex("#ff1a4f"),           # 5xx / error (lifted neon red, 5.1:1)
      orange: Color.from_hex("#ff6c11"),        # (neon orange)
      syn_header: Color.from_hex("#00f0ff"),    # header/field names, JSON keys, tag names (neon cyan)
      syn_string: Color.from_hex("#00ff9f"),    # quoted strings (spring green)
      syn_number: Color.from_hex("#ff9f1c"),    # numbers, tag attribute names (amber)
      syn_literal: Color.from_hex("#c777ff"),   # true / false / null (neon purple)
      syn_comment: Color.from_hex("#636e8c"),   # comments (dim steel blue, 3.8:1)
      syn_keyword: Color.from_hex("#ff2e97"),   # language keywords / auth schemes (hot pink)
    )

    # A green phosphor-on-black palette in the spirit of the classic CRT terminal:
    # pure-black canvas, tiers of phosphor green, and a near-monochrome syntax
    # family that stays within the green range. Like GORIDARK, only HTTP status
    # keeps functional colour (red/amber break the monochrome on purpose).
    MATRIX = Palette.new(
      bg: Color.from_hex("#000000"),            # pure black canvas
      panel: Color.from_hex("#071207"),         # top bar / status / overlays (faint green lift)
      elevated: Color.from_hex("#0d1f0d"),      # header band, active segment
      border: Color.from_hex("#1c3f1c"),        # hairline dividers (resting, dim phosphor)
      border_focus: Color.from_hex("#2a5c2a"),  # brighter hairline for an active modal card
      focus_gold: Color.from_hex("#00ff41"),    # focused body pane outline (THE matrix green, 15.4:1)
      accent: Color.from_hex("#ccffcc"),        # the highlight (phosphor flash white-green)
      accent_bg: Color.from_hex("#123312"),     # selection band (focused pane, 1.51:1)
      selection_dim: Color.from_hex("#0a1f0a"), # selection band (unfocused pane)
      text: Color.from_hex("#35e065"),          # body text (phosphor green, 12:1)
      text_bright: Color.from_hex("#b4ffc8"),   # emphasis / active (bright phosphor)
      muted: Color.from_hex("#23a94c"),         # secondary (dimmer phosphor tier, 6.9:1)
      green: Color.from_hex("#00ff41"),         # 2xx (matrix green)
      yellow: Color.from_hex("#eaff4d"),        # 4xx (phosphor amber-green)
      red: Color.from_hex("#ff4444"),           # 5xx / error (the one true break from green, 6.2:1)
      orange: Color.from_hex("#ffa030"),        # (amber)
      syn_header: Color.from_hex("#45ffd5"),    # header/field names, JSON keys, tag names (green-cyan)
      syn_string: Color.from_hex("#8aff8a"),    # quoted strings (light phosphor)
      syn_number: Color.from_hex("#d0ff4a"),    # numbers, tag attribute names (yellow-green)
      syn_literal: Color.from_hex("#baffd9"),   # true / false / null (pale mint)
      syn_comment: Color.from_hex("#1e8f42"),   # comments (dim phosphor, 5.1:1)
      syn_keyword: Color.from_hex("#00d967"),   # language keywords / auth schemes (spring green)
    )

    # Wes Bos's Cobalt2 palette: the vivid cobalt-blue canvas with the signature
    # bright-yellow accent, green strings, and blue comments. The upstream
    # pink-red (#ff628c) sits just under AA on the blue canvas, so it's lifted a
    # touch; the iconic #0088ff comments clear the dimmer secondary tier as-is.
    COBALT2 = Palette.new(
      bg: Color.from_hex("#193549"),            # cobalt blue canvas
      panel: Color.from_hex("#1d3c52"),         # top bar / status / overlays (lifted)
      elevated: Color.from_hex("#24475f"),      # header band, active segment
      border: Color.from_hex("#33607e"),        # hairline dividers (resting)
      border_focus: Color.from_hex("#40759a"),  # brighter hairline for an active modal card
      focus_gold: Color.from_hex("#ffc600"),    # focused body pane outline (THE cobalt2 yellow, 8.1:1)
      accent: Color.from_hex("#ffffff"),        # the highlight (cobalt2 white)
      accent_bg: Color.from_hex("#254e6a"),     # selection band (focused pane, 1.44:1)
      selection_dim: Color.from_hex("#1e3e55"), # selection band (unfocused pane)
      text: Color.from_hex("#dce9f5"),          # body text (soft blue-white)
      text_bright: Color.from_hex("#ffffff"),   # emphasis / active
      muted: Color.from_hex("#87a9c0"),         # secondary (steel blue, 5.1:1)
      green: Color.from_hex("#3ad900"),         # 2xx (cobalt2 mint)
      yellow: Color.from_hex("#ffc600"),        # 4xx (signature yellow)
      red: Color.from_hex("#ff6f9a"),           # 5xx / error (lifted pink-red, 4.9:1)
      orange: Color.from_hex("#ff9d00"),        # (cobalt2 orange)
      syn_header: Color.from_hex("#9effff"),    # header/field names, JSON keys, tag names (light cyan)
      syn_string: Color.from_hex("#3ad900"),    # quoted strings (cobalt2's green strings)
      syn_number: Color.from_hex("#ff6d97"),    # numbers, tag attribute names (lifted cobalt2 pink, 4.8:1)
      syn_literal: Color.from_hex("#fb94ff"),   # true / false / null (cobalt2 pink-purple)
      syn_comment: Color.from_hex("#0088ff"),   # comments (cobalt2's iconic blue comments, 3.6:1)
      syn_keyword: Color.from_hex("#ff9d00"),   # language keywords / auth schemes (cobalt2 orange keywords)
    )

    # A maximum-contrast accessibility palette after VS Code's High Contrast dark:
    # pure black + pure white (21:1 body text) with vivid unmistakable accents,
    # cyan hairlines everywhere (HC's contrastBorder), and its orange focus ring.
    HIGH_CONTRAST = Palette.new(
      bg: Color.from_hex("#000000"),            # pure black canvas
      panel: Color.from_hex("#0d0d0d"),         # top bar / status / overlays (barely lifted)
      elevated: Color.from_hex("#1a1a1a"),      # header band, active segment
      border: Color.from_hex("#4e91ab"),        # hairline dividers (resting) — HC keeps EVERY border visible
      border_focus: Color.from_hex("#6fc3df"),  # active modal card (VS Code HC contrastBorder cyan)
      focus_gold: Color.from_hex("#f38518"),    # focused body pane outline (VS Code HC focus orange, 8.2:1)
      accent: Color.from_hex("#ffffff"),        # the highlight (pure white)
      accent_bg: Color.from_hex("#2a2a2a"),     # selection band (focused pane, 1.46:1)
      selection_dim: Color.from_hex("#161616"), # selection band (unfocused pane)
      text: Color.from_hex("#ffffff"),          # body text (pure white, 21:1)
      text_bright: Color.from_hex("#ffffff"),   # emphasis / active
      muted: Color.from_hex("#a6a6a6"),         # secondary (still 8.6:1 — nothing here is faint)
      green: Color.from_hex("#3cff3c"),         # 2xx (vivid green)
      yellow: Color.from_hex("#ffd700"),        # 4xx (gold)
      red: Color.from_hex("#ff3b3b"),           # 5xx / error (vivid red, 5.9:1)
      orange: Color.from_hex("#ff9e2e"),        # (vivid orange)
      syn_header: Color.from_hex("#66d9ff"),    # header/field names, JSON keys, tag names (bright cyan)
      syn_string: Color.from_hex("#8aff8a"),    # quoted strings (light green)
      syn_number: Color.from_hex("#ffb84d"),    # numbers, tag attribute names (amber)
      syn_literal: Color.from_hex("#cf9bff"),   # true / false / null (bright purple)
      syn_comment: Color.from_hex("#8c8c8c"),   # comments (grey, still 6.3:1)
      syn_keyword: Color.from_hex("#ff70b8"),   # language keywords / auth schemes (bright pink)
    )

    # The GitHub (Primer) light palette: github.com's light mode on a pure-white
    # canvas with its blue/green/red accents and dark-ink text. Primer's functional
    # foregrounds already target AA on white, so they're used as-is.
    GITHUB_LIGHT = Palette.new(
      bg: Color.from_hex("#ffffff"),            # pure white canvas
      panel: Color.from_hex("#f6f8fa"),         # top bar / status / overlays (canvas subtle)
      elevated: Color.from_hex("#eaeef2"),      # header band, active segment
      border: Color.from_hex("#9ea7b3"),        # hairline dividers (resting) — visible-but-subtle on white
      border_focus: Color.from_hex("#848d97"),  # brighter hairline for an active modal card (~3:1)
      focus_gold: Color.from_hex("#9a6700"),    # focused body pane outline (primer attention fg, 4.9:1)
      accent: Color.from_hex("#24292f"),        # the highlight ink (primer fg default)
      accent_bg: Color.from_hex("#d8dee4"),     # selection band (focused pane, 1.36:1)
      selection_dim: Color.from_hex("#eff2f5"), # selection band (unfocused pane)
      text: Color.from_hex("#24292f"),          # body text (ink)
      text_bright: Color.from_hex("#1f2328"),   # emphasis / active
      muted: Color.from_hex("#57606a"),         # secondary (primer fg muted, 6.4:1)
      green: Color.from_hex("#1a7f37"),         # 2xx (5.1:1)
      yellow: Color.from_hex("#9a6700"),        # 4xx (4.9:1)
      red: Color.from_hex("#cf222e"),           # 5xx / error (5.4:1)
      orange: Color.from_hex("#bc4c00"),        # (5.0:1)
      syn_header: Color.from_hex("#0969da"),    # header/field names, JSON keys, tag names (accent blue, 5.2:1)
      syn_string: Color.from_hex("#116329"),    # quoted strings (markup green)
      syn_number: Color.from_hex("#953800"),    # numbers, tag attribute names (severe orange)
      syn_literal: Color.from_hex("#8250df"),   # true / false / null (done purple, 5.1:1)
      syn_comment: Color.from_hex("#5f6a52"),   # comments (green-grey, 5.7:1)
      syn_keyword: Color.from_hex("#99286e"),   # language keywords / auth schemes (deep pink, 7.3:1)
    )

    # The Gruvbox light palette — GRUVBOX's warm cream counterpart: bg0 paper with
    # the retro earthy accents. The faded green/yellow target Gruvbox's own tone,
    # not AA on cream, so they're darkened to clear it — the same treatment the
    # other light themes give upstream hues (GORIDAY/LATTE/SOLARIZED_LIGHT).
    GRUVBOX_LIGHT = Palette.new(
      bg: Color.from_hex("#fbf1c7"),            # gruvbox bg0 — warm cream canvas
      panel: Color.from_hex("#f2e5bc"),         # top bar / status / overlays (bg0_soft)
      elevated: Color.from_hex("#ebdbb2"),      # header band, active segment (bg1)
      border: Color.from_hex("#a89984"),        # hairline dividers (resting, bg4)
      border_focus: Color.from_hex("#928374"),  # brighter hairline for an active modal card (gray)
      focus_gold: Color.from_hex("#9c6a0a"),    # focused body pane outline (deepened faded yellow, 4.1:1)
      accent: Color.from_hex("#3c3836"),        # the highlight ink (gruvbox fg1)
      accent_bg: Color.from_hex("#d5c4a1"),     # selection band (focused pane, bg2 — 1.51:1)
      selection_dim: Color.from_hex("#f0e4bb"), # selection band (unfocused pane)
      text: Color.from_hex("#3c3836"),          # body text (fg1, 10.2:1)
      text_bright: Color.from_hex("#282828"),   # emphasis / active (fg0)
      muted: Color.from_hex("#776b60"),         # secondary (fg4, darkened; 4.6:1)
      green: Color.from_hex("#6d680c"),         # 2xx (darkened faded green, 5.1:1)
      yellow: Color.from_hex("#8a5c0a"),        # 4xx (darkened faded yellow, 5.1:1)
      red: Color.from_hex("#9d0006"),           # 5xx / error (faded red, 7.6:1)
      orange: Color.from_hex("#af3a03"),        # (faded orange, 5.4:1)
      syn_header: Color.from_hex("#076678"),    # header/field names, JSON keys, tag names (faded blue)
      syn_string: Color.from_hex("#6d680c"),    # quoted strings (green)
      syn_number: Color.from_hex("#af3a03"),    # numbers, tag attribute names (orange)
      syn_literal: Color.from_hex("#8f3f71"),   # true / false / null (faded purple, 5.9:1)
      syn_comment: Color.from_hex("#6f6a4a"),   # comments (olive, 4.8:1)
      syn_keyword: Color.from_hex("#9d0658"),   # language keywords / auth schemes (berry, 7.1:1)
    )

    # The Atom One Light palette: a soft grey-white canvas with ONEDARK's accent
    # family. The upstream accents target a fixed pastel tone, not AA on the light
    # canvas, so they're darkened to clear it — the usual light-theme treatment.
    ONE_LIGHT = Palette.new(
      bg: Color.from_hex("#fafafa"),            # one light grey-white canvas
      panel: Color.from_hex("#f0f0f1"),         # top bar / status / overlays
      elevated: Color.from_hex("#e5e5e6"),      # header band, active segment
      border: Color.from_hex("#a0a1a7"),        # hairline dividers (resting, gutter grey)
      border_focus: Color.from_hex("#8e8f96"),  # brighter hairline for an active modal card
      focus_gold: Color.from_hex("#986801"),    # focused body pane outline (one light number gold, 4.7:1)
      accent: Color.from_hex("#383a42"),        # the highlight ink (one light foreground)
      accent_bg: Color.from_hex("#d9dadd"),     # selection band (focused pane, 1.34:1)
      selection_dim: Color.from_hex("#ececed"), # selection band (unfocused pane)
      text: Color.from_hex("#383a42"),          # body text (10.9:1)
      text_bright: Color.from_hex("#24262d"),   # emphasis / active
      muted: Color.from_hex("#696c77"),         # secondary (5.0:1)
      green: Color.from_hex("#3f7d3e"),         # 2xx (darkened one light green, 4.8:1)
      yellow: Color.from_hex("#8a6000"),        # 4xx (darkened amber, 5.4:1)
      red: Color.from_hex("#c93c30"),           # 5xx / error (darkened, 4.8:1)
      orange: Color.from_hex("#a24b04"),        # (5.7:1)
      syn_header: Color.from_hex("#2f62d8"),    # header/field names, JSON keys, tag names (darkened blue, 5.2:1)
      syn_string: Color.from_hex("#3f7d3e"),    # quoted strings (green)
      syn_number: Color.from_hex("#986801"),    # numbers, tag attribute names (gold)
      syn_literal: Color.from_hex("#a626a4"),   # true / false / null (magenta, 5.9:1)
      syn_comment: Color.from_hex("#5f6a4f"),   # comments (green-grey, 5.5:1)
      syn_keyword: Color.from_hex("#b02a6e"),   # language keywords / auth schemes (rose, 5.9:1)
    )

    # The Ayu Light palette: a bright near-white canvas with Ayu's signature warm
    # orange accent. Ayu Light is deliberately low-contrast upstream, so the accent
    # hues are darkened substantially to clear AA while keeping the orange identity.
    AYU_LIGHT = Palette.new(
      bg: Color.from_hex("#fcfcfc"),            # ayu light near-white canvas
      panel: Color.from_hex("#f3f4f5"),         # top bar / status / overlays
      elevated: Color.from_hex("#eceef0"),      # header band, active segment
      border: Color.from_hex("#9da5ad"),        # hairline dividers (resting)
      border_focus: Color.from_hex("#8a9199"),  # brighter hairline for an active modal card (ayu line grey)
      focus_gold: Color.from_hex("#a85406"),    # focused body pane outline (deepened ayu orange, 5.2:1)
      accent: Color.from_hex("#5c6166"),        # the highlight ink (ayu foreground)
      accent_bg: Color.from_hex("#d5dce3"),     # selection band (focused pane, 1.35:1)
      selection_dim: Color.from_hex("#eef1f3"), # selection band (unfocused pane)
      text: Color.from_hex("#5c6166"),          # body text (ayu foreground, 6.1:1)
      text_bright: Color.from_hex("#33383d"),   # emphasis / active (darker ink)
      muted: Color.from_hex("#767d84"),         # secondary (darkened line grey, 4.1:1)
      green: Color.from_hex("#547a00"),         # 2xx (darkened ayu lime, 4.9:1)
      yellow: Color.from_hex("#97690c"),        # 4xx (darkened func gold, 4.7:1)
      red: Color.from_hex("#cc4040"),           # 5xx / error (darkened, 4.7:1)
      orange: Color.from_hex("#ab5510"),        # (darkened ayu orange, 5.1:1)
      syn_header: Color.from_hex("#1a72be"),    # header/field names, JSON keys, tag names (darkened entity blue, 4.9:1)
      syn_string: Color.from_hex("#547a00"),    # quoted strings (lime)
      syn_number: Color.from_hex("#ab5510"),    # numbers, tag attribute names (orange)
      syn_literal: Color.from_hex("#8054b8"),   # true / false / null (darkened constant purple, 5.3:1)
      syn_comment: Color.from_hex("#6a7250"),   # comments (green-grey, 5.0:1)
      syn_keyword: Color.from_hex("#9c3a86"),   # language keywords / auth schemes (magenta, 6.1:1)
    )

    # The Rosé Pine base palette — the dark original ROSEPINE_DAWN inverts: a deep
    # indigo canvas with rose/gold/iris accents. The upstream hues already clear AA
    # on the dark base and are used as-is, with two exceptions: Rosé Pine ships no
    # green (its `pine` is a teal that sits at 3.3:1), so 2xx/strings get a sage tone
    # in the palette's spirit, and the `muted` comment tone is lifted a step so
    # secondary text clears our readability guard (same treatment as TOKYONIGHT).
    ROSEPINE = Palette.new(
      bg: Color.from_hex("#191724"),            # rosé pine base — deep indigo canvas
      panel: Color.from_hex("#1f1d2e"),         # top bar / status / overlays (surface)
      elevated: Color.from_hex("#26233a"),      # header band, active segment (overlay)
      border: Color.from_hex("#403d52"),        # hairline dividers (resting) — highlight med
      border_focus: Color.from_hex("#524f67"),  # brighter hairline for an active modal card — highlight high
      focus_gold: Color.from_hex("#f6c177"),    # focused body pane outline (rosé pine gold, 10.8:1)
      accent: Color.from_hex("#e0def4"),        # the highlight (rosé pine text)
      accent_bg: Color.from_hex("#403d52"),     # selection band (focused pane, 1.69:1)
      selection_dim: Color.from_hex("#21202e"), # selection band (unfocused pane) — highlight low
      text: Color.from_hex("#cdc9e3"),          # body text (a step under the highlight, 11.0:1)
      text_bright: Color.from_hex("#e0def4"),   # emphasis / active
      muted: Color.from_hex("#908caa"),         # secondary (rosé pine subtle, 5.5:1)
      green: Color.from_hex("#8fc7a0"),         # 2xx (sage — upstream `pine` is a 3.3:1 teal)
      yellow: Color.from_hex("#f6c177"),        # 4xx (gold)
      red: Color.from_hex("#eb6f92"),           # 5xx / error (love, 6.1:1)
      orange: Color.from_hex("#ebbcba"),        # (rose)
      syn_header: Color.from_hex("#9ccfd8"),    # header/field names, JSON keys, tag names (foam)
      syn_string: Color.from_hex("#8fc7a0"),    # quoted strings (sage)
      syn_number: Color.from_hex("#f6c177"),    # numbers, tag attribute names (gold)
      syn_literal: Color.from_hex("#c4a7e7"),   # true / false / null (iris)
      syn_comment: Color.from_hex("#7d7898"),   # comments (lifted muted, 4.2:1)
      syn_keyword: Color.from_hex("#eb6f92"),   # language keywords / auth schemes (love)
    )

    # Tokyo Night Day — TOKYONIGHT's official light counterpart: a cool blue-grey
    # canvas with the same blue ink. Tokyo Night Day is tuned for a lighter base than
    # ours, so every functional hue is darkened along its own hue line until it clears
    # WCAG AA (the upstream red sits at 3.0:1, the magenta at 3.3:1) — the same
    # treatment GORIDAY / LATTE / AYU_LIGHT received.
    TOKYONIGHT_DAY = Palette.new(
      bg: Color.from_hex("#e1e2e7"),            # tokyo night day base — cool blue-grey canvas
      panel: Color.from_hex("#d9dae1"),         # top bar / status / overlays
      elevated: Color.from_hex("#d0d5e3"),      # header band, active segment (bg_dark)
      border: Color.from_hex("#8990b3"),        # hairline dividers (resting) — 2.4:1, visible-but-subtle
      border_focus: Color.from_hex("#767da0"),  # brighter hairline for an active modal card (3.1:1)
      focus_gold: Color.from_hex("#2666bf"),    # focused body pane outline (darkened day blue, 4.4:1)
      accent: Color.from_hex("#355cb7"),        # the highlight ink (darkened day foreground)
      accent_bg: Color.from_hex("#bcc4da"),     # selection band (focused pane) — deepened for a visible focus band on light (1.35:1)
      selection_dim: Color.from_hex("#d8dae2"), # selection band (unfocused pane)
      text: Color.from_hex("#355cb7"),          # body text (blue ink, 4.8:1)
      text_bright: Color.from_hex("#2a4a94"),   # emphasis / active (deeper blue, 6.5:1)
      muted: Color.from_hex("#5a6289"),         # secondary — AA on canvas (4.6:1) and legible on the selection band (3.4:1)
      green: Color.from_hex("#4e6833"),         # 2xx (darkened day green, 4.8:1)
      yellow: Color.from_hex("#785c35"),        # 4xx (darkened day yellow, 4.8:1)
      red: Color.from_hex("#b9204c"),           # 5xx / error (darkened day red — upstream #f52a65 is 3.0:1; 4.8:1)
      orange: Color.from_hex("#954d00"),        # (darkened day orange, 4.9:1)
      syn_header: Color.from_hex("#235fb1"),    # header/field names, JSON keys, tag names (darkened day blue, 4.9:1)
      syn_string: Color.from_hex("#4e6833"),    # quoted strings (green)
      syn_number: Color.from_hex("#954d00"),    # numbers, tag attribute names (orange)
      syn_literal: Color.from_hex("#7746bb"),   # true / false / null (day purple, 4.8:1)
      syn_comment: Color.from_hex("#676d8d"),   # comments (darkened day comment, 3.9:1)
      syn_keyword: Color.from_hex("#7943c0"),   # language keywords / auth schemes (darkened day magenta, 4.8:1)
    )

    # Dancheong (단청) — the painted ornament of Korean temple beams: a dark
    # 뇌록(noerok) green-black lacquer canvas carrying the vivid obangsaek pigments
    # (석간주 red oxide, 장단 minium orange, 치자 gardenia gold, 삼청 blue, 하엽
    # lotus green) with 호분 whitewash as the highlight. HANJI is its light pair.
    DANCHEONG = Palette.new(
      bg: Color.from_hex("#0c110e"),            # 옻칠 lacquer night — green-black beam undercoat
      panel: Color.from_hex("#141b16"),         # top bar / status / overlays
      elevated: Color.from_hex("#1b241e"),      # header band, active segment
      border: Color.from_hex("#2c3a30"),        # hairline dividers (resting)
      border_focus: Color.from_hex("#3d5041"),  # brighter hairline for an active modal card
      focus_gold: Color.from_hex("#d9b23f"),    # 금박 gilt — focus outline (9.4:1)
      accent: Color.from_hex("#f3eee0"),        # 호분 whitewash highlight
      accent_bg: Color.from_hex("#25332a"),     # selection band (focused pane) — 1.44:1
      selection_dim: Color.from_hex("#161f19"), # selection band (unfocused pane)
      text: Color.from_hex("#c4ccc2"),          # body text (11.6:1)
      text_bright: Color.from_hex("#f3f5ee"),   # emphasis / active
      muted: Color.from_hex("#78877b"),         # secondary (5.0:1)
      green: Color.from_hex("#5cc282"),         # 2xx — 양록 emerald (8.6:1)
      yellow: Color.from_hex("#ddb44a"),        # 4xx — 치자 gardenia (9.7:1)
      red: Color.from_hex("#e2685e"),           # 5xx / error — 석간주 red oxide (5.8:1)
      orange: Color.from_hex("#e0854a"),        # 장단 minium orange (6.9:1)
      syn_header: Color.from_hex("#7cb0de"),    # 삼청 blue — header/field names, JSON keys (8.3:1)
      syn_string: Color.from_hex("#8fbf7a"),    # 하엽 lotus-leaf green — quoted strings (9.0:1)
      syn_number: Color.from_hex("#d1a35c"),    # 치자 tan — numbers, tag attribute names (8.3:1)
      syn_literal: Color.from_hex("#b294d6"),   # 포도 grape purple — true / false / null (7.4:1)
      syn_comment: Color.from_hex("#6e8878"),   # 뇌록 muted green — comments (5.0:1)
      syn_keyword: Color.from_hex("#de8b96"),   # 연지 rouge pink — keywords / auth schemes (7.5:1)
    )

    # Hanji (한지) — Korean mulberry paper: a warm ivory canvas written in 먹 (ink)
    # with natural-dye accents — 쪽 indigo, 꼭두서니 madder red, 치자 gardenia gold,
    # 황토 ochre, 쑥 mugwort green, 자주 purple. DANCHEONG's light counterpart.
    HANJI = Palette.new(
      bg: Color.from_hex("#f4ecdb"),            # 한지 mulberry paper — warm ivory canvas
      panel: Color.from_hex("#ece2cc"),         # top bar / status / overlays
      elevated: Color.from_hex("#e4d8bd"),      # header band, active segment
      border: Color.from_hex("#b3a58a"),        # hairline dividers (resting)
      border_focus: Color.from_hex("#97876a"),  # brighter hairline for an active modal card
      focus_gold: Color.from_hex("#2f4d7e"),    # 쪽빛 indigo — focus outline on light (7.2:1)
      accent: Color.from_hex("#35342e"),        # 먹 ink highlight
      accent_bg: Color.from_hex("#dbcca6"),     # selection band (focused pane) — 1.35:1
      selection_dim: Color.from_hex("#ece4d0"), # selection band (unfocused pane)
      text: Color.from_hex("#43423a"),          # body text — diluted ink (8.6:1)
      text_bright: Color.from_hex("#26251f"),   # emphasis / active — full-strength 먹
      muted: Color.from_hex("#77705d"),         # secondary (4.2:1)
      green: Color.from_hex("#566f38"),         # 2xx — 쑥 mugwort (4.8:1)
      yellow: Color.from_hex("#816116"),        # 4xx — 치자 gardenia dye, darkened for AA (4.9:1)
      red: Color.from_hex("#a83a32"),           # 5xx / error — 꼭두서니 madder (5.4:1)
      orange: Color.from_hex("#96540f"),        # 황토 ochre (5.0:1)
      syn_header: Color.from_hex("#33527d"),    # 쪽 indigo — header/field names, JSON keys (6.8:1)
      syn_string: Color.from_hex("#566f38"),    # quoted strings (green)
      syn_number: Color.from_hex("#96540f"),    # numbers, tag attribute names (orange)
      syn_literal: Color.from_hex("#6d4a8e"),   # 자주 purple — true / false / null (5.9:1)
      syn_comment: Color.from_hex("#837b66"),   # comments — faded ink (3.6:1)
      syn_keyword: Color.from_hex("#9c3a55"),   # 연지 crimson — keywords / auth schemes (5.7:1)
    )

    # Solarized Dark — SOLARIZED_LIGHT's pair on the deep teal base03 canvas, with
    # base0 body text. Solarized fixes its accents' lightness rather than targeting AA,
    # and on base03 red/orange/blue/violet/magenta sit at 3.3–4.1:1, so each is lifted
    # along its own hue until it clears AA; green, yellow and cyan are upstream as-is.
    SOLARIZED_DARK = Palette.new(
      bg: Color.from_hex("#002b36"),            # base03 — deep teal canvas
      panel: Color.from_hex("#073642"),         # top bar / status / overlays (base02)
      elevated: Color.from_hex("#083a46"),      # header band, active segment (one notch more)
      border: Color.from_hex("#1c4d58"),        # hairline dividers (resting)
      border_focus: Color.from_hex("#2b5d68"),  # brighter hairline for an active modal card
      focus_gold: Color.from_hex("#b58900"),    # focused body pane outline (solarized yellow, 4.7:1)
      accent: Color.from_hex("#eee8d5"),        # the highlight (base2)
      accent_bg: Color.from_hex("#0a3f4c"),     # selection band (focused pane, 1.31:1)
      selection_dim: Color.from_hex("#05313d"), # selection band (unfocused pane)
      text: Color.from_hex("#839496"),          # body text (base0, 4.8:1)
      text_bright: Color.from_hex("#eee8d5"),   # emphasis / active (base2)
      muted: Color.from_hex("#6f8a91"),         # secondary (lifted base01 — upstream is 2.8:1; 4.1:1)
      green: Color.from_hex("#859900"),         # 2xx (4.7:1)
      yellow: Color.from_hex("#b58900"),        # 4xx (4.7:1)
      red: Color.from_hex("#e66a68"),           # 5xx / error (lifted red — upstream #dc322f is 3.3:1; 4.7:1)
      orange: Color.from_hex("#e96a35"),        # (lifted orange, 4.7:1)
      syn_header: Color.from_hex("#3797db"),    # header/field names, JSON keys, tag names (lifted blue, 4.7:1)
      syn_string: Color.from_hex("#859900"),    # quoted strings (green)
      syn_number: Color.from_hex("#2aa198"),    # numbers, tag attribute names (cyan, 4.8:1)
      syn_literal: Color.from_hex("#878bcf"),   # true / false / null (lifted violet, 4.7:1)
      syn_comment: Color.from_hex("#68838b"),   # comments (lifted base01, 3.7:1)
      syn_keyword: Color.from_hex("#de68a1"),   # language keywords / auth schemes (lifted magenta, 4.7:1)
    )

    # Everforest Light (medium) — EVERFOREST's official light variant: warm paper
    # (bg0) with the blue-grey fg ink. Its accents are tuned for a softer look than
    # AA on bg0 (the yellow sits at 2.1:1, the green at 2.7:1), so each is darkened
    # along its own hue until it clears AA — the treatment SOLARIZED_LIGHT received.
    EVERFOREST_LIGHT = Palette.new(
      bg: Color.from_hex("#fdf6e3"),            # everforest light bg0 — warm paper canvas
      panel: Color.from_hex("#f4f0d9"),         # top bar / status / overlays (bg1)
      elevated: Color.from_hex("#efebd4"),      # header band, active segment (bg2)
      border: Color.from_hex("#939f91"),        # hairline dividers (resting, grey1) — 2.6:1
      border_focus: Color.from_hex("#7f8c7e"),  # brighter hairline for an active modal card (3.3:1)
      focus_gold: Color.from_hex("#906700"),    # focused body pane outline (darkened everforest yellow, 4.7:1)
      accent: Color.from_hex("#5c6a72"),        # the highlight ink (everforest fg)
      accent_bg: Color.from_hex("#ddd8b9"),     # selection band (focused pane) — deepened for a visible focus band on light (1.33:1)
      selection_dim: Color.from_hex("#f1ecd6"), # selection band (unfocused pane)
      text: Color.from_hex("#5c6a72"),          # body text (everforest fg, 5.2:1)
      text_bright: Color.from_hex("#3f4b52"),   # emphasis / active (deeper ink)
      muted: Color.from_hex("#667465"),         # secondary — AA on canvas (4.6:1) + legible on the selection band (3.4:1)
      green: Color.from_hex("#657301"),         # 2xx (darkened everforest green, 4.9:1)
      yellow: Color.from_hex("#906700"),        # 4xx (darkened everforest yellow, 4.7:1)
      red: Color.from_hex("#ca3734"),           # 5xx / error (darkened everforest red, 4.7:1)
      orange: Color.from_hex("#a7581a"),        # (darkened everforest orange, 4.8:1)
      syn_header: Color.from_hex("#2e759c"),    # header/field names, JSON keys, tag names (darkened blue, 4.7:1)
      syn_string: Color.from_hex("#657301"),    # quoted strings (green)
      syn_number: Color.from_hex("#a7581a"),    # numbers, tag attribute names (orange)
      syn_literal: Color.from_hex("#a94c89"),   # true / false / null (darkened purple, 4.8:1)
      syn_comment: Color.from_hex("#758372"),   # comments (darkened grey2, 3.7:1)
      syn_keyword: Color.from_hex("#bc454f"),   # language keywords / auth schemes (soft red, 4.8:1)
    )

    # Korean celadon (cheongja). A pale jade glaze with deep teal outlines.
    CHEONGJA = Palette.new(
      bg: Color.from_hex("#ecf7f2"),
      panel: Color.from_hex("#dceee7"),
      elevated: Color.from_hex("#cfe4df"),
      border: Color.from_hex("#8caea5"),
      border_focus: Color.from_hex("#61948b"),
      focus_gold: Color.from_hex("#00695e"),
      accent: Color.from_hex("#004c47"),
      accent_bg: Color.from_hex("#b8ded1"),
      selection_dim: Color.from_hex("#d3eae2"),
      text: Color.from_hex("#233d39"),
      text_bright: Color.from_hex("#0a2c29"),
      muted: Color.from_hex("#506860"),
      green: Color.from_hex("#146036"),
      yellow: Color.from_hex("#805000"),
      red: Color.from_hex("#a92d42"),
      orange: Color.from_hex("#964515"),
      syn_header: Color.from_hex("#12618a"),
      syn_string: Color.from_hex("#366529"),
      syn_number: Color.from_hex("#994b1e"),
      syn_literal: Color.from_hex("#684596"),
      syn_comment: Color.from_hex("#566f65"),
      syn_keyword: Color.from_hex("#943465"),
    )

    # Korean mother-of-pearl inlay (najeon). Mint, blue and lilac on midnight lacquer.
    NAJEON = Palette.new(
      bg: Color.from_hex("#09161f"),
      panel: Color.from_hex("#102430"),
      elevated: Color.from_hex("#19323f"),
      border: Color.from_hex("#2c4856"),
      border_focus: Color.from_hex("#477181"),
      focus_gold: Color.from_hex("#65e5d0"),
      accent: Color.from_hex("#b6fff1"),
      accent_bg: Color.from_hex("#193e50"),
      selection_dim: Color.from_hex("#112c38"),
      text: Color.from_hex("#c6dae1"),
      text_bright: Color.from_hex("#ecffff"),
      muted: Color.from_hex("#90adba"),
      green: Color.from_hex("#81e5a0"),
      yellow: Color.from_hex("#f9ca72"),
      red: Color.from_hex("#ff8691"),
      orange: Color.from_hex("#ffaa75"),
      syn_header: Color.from_hex("#84caff"),
      syn_string: Color.from_hex("#6ce2ce"),
      syn_number: Color.from_hex("#ffb695"),
      syn_literal: Color.from_hex("#c2a3ff"),
      syn_comment: Color.from_hex("#87a2ac"),
      syn_keyword: Color.from_hex("#f29ee0"),
    )

    BUILTIN_THEMES = {"goridark" => GORIDARK, "goriday" => GORIDAY, "dancheong" => DANCHEONG, "hanji" => HANJI, "latte" => LATTE, "espresso" => ESPRESSO, "tokyonight" => TOKYONIGHT, "gruvbox" => GRUVBOX, "nord" => NORD, "dracula" => DRACULA, "solarized_light" => SOLARIZED_LIGHT, "rosepine_dawn" => ROSEPINE_DAWN, "catppuccin_mocha" => CATPPUCCIN_MOCHA, "monokai" => MONOKAI, "everforest" => EVERFOREST, "onedark" => ONEDARK, "kanagawa" => KANAGAWA, "github_dark" => GITHUB_DARK, "zenburn" => ZENBURN, "synthwave84" => SYNTHWAVE84, "cyberpunk" => CYBERPUNK, "matrix" => MATRIX, "cobalt2" => COBALT2, "high_contrast" => HIGH_CONTRAST, "github_light" => GITHUB_LIGHT, "gruvbox_light" => GRUVBOX_LIGHT, "one_light" => ONE_LIGHT, "ayu_light" => AYU_LIGHT, "rosepine" => ROSEPINE, "tokyonight_day" => TOKYONIGHT_DAY, "solarized_dark" => SOLARIZED_DARK, "everforest_light" => EVERFOREST_LIGHT, "cheongja" => CHEONGJA, "najeon" => NAJEON}
    DEFAULT_THEME  = "goridark"

    # User themes loaded from <GORI_HOME>/themes/*.json (filename stem = name), merged
    # AFTER the built-ins. Empty until load_custom runs (startup + on opening
    # settings:theme). Built-in names always win — a custom file that shadows one is
    # ignored — so the canonical palettes (and the contrast spec) can't be redefined.
    @@custom : Hash(String, Palette) = {} of String => Palette
    @@custom_order : Array(String) = [] of String

    @@active : Palette = GORIDARK
    @@active_name : String = DEFAULT_THEME
    @@revision : UInt32 = 0_u32

    # User-defined Colormarker colours: name (lowercase) → its absolute hue. Populated from
    # `Settings.colormarker_color_map` by the Tui layer (see `set_custom_marks`), so the render
    # path resolves a custom colour with a Hash lookup rather than parsing a hex per row. Unlike
    # a theme swatch these do NOT track the active palette — a custom colour is an absolute hex.
    @@custom_marks : Hash(String, Color) = {} of String => Color

    # The names of the available themes (selectable in settings:theme), in display
    # order: the built-ins first, then user themes in filename order.
    def self.available : Array(String)
      names = Array(String).new(BUILTIN_THEMES.size + @@custom_order.size)
      BUILTIN_THEMES.each_key { |name| names << name }
      names.concat(@@custom_order)
    end

    def self.active_name : String
      @@active_name
    end

    # The palette for `name` (built-in or custom), or nil when unknown — lets the
    # settings list draw each theme's own swatch without making it active.
    def self.palette(name : String) : Palette?
      @@custom[name]? || BUILTIN_THEMES[name]?
    end

    # Resolve a (possibly unknown) name to a valid theme name: a real theme (built-in
    # OR custom) wins as-is; anything else falls back to the default.
    def self.canonical(name : String) : String
      (@@custom.has_key?(name) || BUILTIN_THEMES.has_key?(name)) ? name : DEFAULT_THEME
    end

    # Bumped whenever the active palette changes; colour-baking render caches compare
    # it to know when to rebuild (see the module doc).
    def self.revision : UInt32
      @@revision
    end

    # Switch the active palette by name (legacy/unknown names are normalised via
    # `canonical`). Returns true when the palette actually changed (so the caller can
    # force a repaint only when needed). Compares palette CONTENT, not just the name:
    # a custom theme's colours can change under a stable name (its file was edited +
    # reloaded), and re-applying it must still refresh the live palette + revision.
    def self.apply(name : String) : Bool
      key = name
      unless pal = palette(name)
        key = DEFAULT_THEME
        pal = GORIDARK
      end
      return false if key == @@active_name && pal == @@active
      @@active = pal
      @@active_name = key
      @@revision &+= 1
      true
    end

    # (Re)load user themes from <GORI_HOME>/themes/*.json. Each file is a JSON object
    # of `"field": "#rrggbb"` colours; an optional `"base"` (a built-in theme name)
    # supplies any colour the file omits, so a theme can override just an accent. A
    # bad colour falls back to the base and a broken file is skipped — loading must
    # never crash the TUI. Files whose stem collides with a built-in (or another
    # already-loaded custom theme) are ignored. If the ACTIVE theme is a custom one,
    # its live palette is reconciled to the rebuilt registry (so an edited file shows
    # at once, and a removed one falls back to the default) with a revision bump.
    def self.load_custom : Nil
      custom = {} of String => Palette
      order = [] of String
      dir = Paths.themes_dir
      if Dir.exists?(dir)
        # Not `Dir.glob`: its pattern takes `/` only, and a Windows `dir` is spelled with `\`.
        files = [] of String
        Dir.each_child(dir) do |entry|
          files << entry if entry.ends_with?(".json") && !entry.starts_with?(".")
        end
        files.sort!.each do |entry|
          name = sanitize_name(entry.rchop(".json"))
          next if name.empty? || BUILTIN_THEMES.has_key?(name) || custom.has_key?(name)
          if pal = parse_theme_file(File.join(dir, entry))
            custom[name] = pal
            order << name
          end
        end
      end
      @@custom = custom
      @@custom_order = order
      # Re-seat the live palette against the rebuilt registry: re-applying the active
      # name refreshes an edited custom theme (apply compares content → bumps revision)
      # and falls a vanished one back to the default (canonical → DEFAULT_THEME). A
      # built-in active, or an unchanged custom one, is a no-op (apply returns false).
      apply(@@active_name)
    rescue
      # broken themes dir (permissions, etc.) — keep whatever was loaded before
    end

    # Theme names are used as JSON keys, display labels, and the persisted setting, so
    # constrain them to a safe slug (lower-case alnum + - _); other characters are dropped.
    private def self.sanitize_name(raw : String) : String
      return raw if raw.to_slice.all? { |byte| byte.chr.ascii_lowercase? || byte.chr.ascii_number? || byte == 45 || byte == 95 }
      raw.downcase.gsub(/[^a-z0-9_-]/, "")
    end

    # Build a Palette from a theme file, or nil if it can't be read/parsed.
    private def self.parse_theme_file(file : String) : Palette?
      # Windows PowerShell 5.1 writes `-Encoding UTF8` with a BOM, which JSON.parse rejects.
      root = JSON.parse(File.read(file).lchop('\u{FEFF}'))
      return nil unless root.as_h?
      base = BUILTIN_THEMES[canonical_builtin(root["base"]?.try(&.as_s?) || DEFAULT_THEME)]
      merge_palette(base, root)
    rescue
      nil
    end

    # A theme's `base` must be a BUILT-IN (custom themes can't chain off each other —
    # load order would matter); unknown → the default.
    private def self.canonical_builtin(name : String) : String
      BUILTIN_THEMES.has_key?(name) ? name : DEFAULT_THEME
    end

    # Overlay the hex colours in `root` onto `base`, field by field. The {% begin %}
    # wrapper forces the {% for %} to expand before the call args are parsed (a bare
    # loop inside a call's parens doesn't compose).
    private def self.merge_palette(base : Palette, root : JSON::Any) : Palette
      {% begin %}
        Palette.new(
          {% for f in %w[bg panel elevated border border_focus focus_gold accent accent_bg selection_dim text text_bright muted green yellow red orange syn_header syn_string syn_number syn_literal syn_comment syn_keyword] %}
            {{ f.id }}: color_field(root, {{ f }}, base.{{ f.id }}),
          {% end %}
        )
      {% end %}
    end

    # The hex colour at root[key], or `base` when the key is absent, not a string, or
    # not a valid hex (a single typo'd colour inherits rather than sinking the theme).
    private def self.color_field(root : JSON::Any, key : String, base : Color) : Color
      if hex = root[key]?.try(&.as_s?)
        Color.from_hex(hex)
      else
        base
      end
    rescue
      base
    end

    # Colour accessors generated from the Palette fields. Each reads the active
    # palette, so call sites (`Theme.bg`, `Theme.accent`, …) re-theme automatically.
    {% for name in %w[bg panel elevated border border_focus focus_gold accent accent_bg selection_dim text text_bright muted green yellow red orange syn_header syn_string syn_number syn_literal syn_comment syn_keyword] %}
      def self.{{ name.id }} : Color
        @@active.{{ name.id }}
      end
    {% end %}

    def self.env_known : Color
      syn_string
    end

    def self.env_unknown : Color
      muted
    end

    # ── Per-marker tints (Fuzzer §…§ regions + the config Sets→marker chips) ──────
    # Derived at runtime from the ACTIVE palette so they re-theme for free (and need no
    # new Palette fields). `marker_bg` is a subtle background band; `marker_hue` is the
    # saturated source used for crisp 1-cell swatches.

    MARKER_TINT = 0.22 # blend ratio toward the canvas: subtle band, still distinguishable

    # 6 maximally-separated hues that exist in every palette (built-in + custom, which
    # inherit a base). Cycles past 6, mirroring the generator's set_for() wrap.
    def self.marker_hue(index : Int32) : Color
      hues = {syn_header, syn_string, orange, syn_literal, yellow, red}
      hues[index.abs % hues.size]
    end

    # Subtle background tint for marker `index` — blended toward the canvas so it stays
    # legible on both dark and light themes (and never reads as the neutral selection band).
    def self.marker_bg(index : Int32) : Color
      blend(marker_hue(index), bg, MARKER_TINT)
    end

    # Foreground for tinted marker text — near-max contrast on the subtle band across themes.
    def self.marker_fg : Color
      text_bright
    end

    # Foreground for the closing § of a marker that hides a ¦chain — a "chain attached"
    # signal set apart from the plain marker_fg. Uses focus_gold (NOT accent): in the
    # monochrome palettes accent == text_bright == marker_fg, so an accent § would be
    # invisible against the rest of the marker. focus_gold is a distinct, contrast-guarded
    # gold in every palette, and reads as actionable (matches the ^Q edit affordance).
    def self.marker_accent : Color
      focus_gold
    end

    # ── Colormarker row marks ────────────────────────────────────────────────────

    # Replace the custom-colour map (name → hex, from `Settings.colormarker_color_map`). Parses
    # each hex ONCE here, dropping any that will not parse, so `mark_color(String)` stays a pure
    # Hash lookup on the render path. Idempotent — the Tui layer calls it whenever the registry
    # may have changed (startup, an edit, a peer-process reload).
    def self.set_custom_marks(map : Hash(String, String)) : Nil
      marks = {} of String => Color
      map.each do |name, hex|
        marks[name.downcase] = Color.from_hex(hex)
      rescue
        # A hex the parser rejects is simply absent, resolving to the fallback below — the
        # registry's own `normalize_hex` should have caught it, this is belt and braces.

      end
      @@custom_marks = marks
    end

    # Resolve a Colormarker rule's colour LABEL to a hue — the ONE resolver, and the only place
    # the marker vocabulary is spelled out.
    #
    # A custom colour is matched first, so an operator's own name wins. A built-in word resolves
    # through the ACTIVE palette, so a rule reads the same on GORIDARK and GORIDAY (and on any
    # custom theme, which inherits a base); those six are what `marker_hue` above already vets as
    # "maximally separated and present in every palette", with `blue` and `purple` borrowing the
    # two syntax hues, which is where the palette keeps them. Anything else — a dangling
    # reference to a custom colour that has since been deleted, or a typo in a hand-edited file —
    # falls back to a VISIBLE `yellow`, not `muted`: the rule is still enabled, so its row must
    # not read as unmarked chrome.
    #
    # `cyan`/`magenta`/`violet` are accepted as spellings of the nearest member so the words an
    # operator reaches for parse, even though the palette has no field for them. This list used
    # to be a copy of `Store::MarkerColor.from_label`'s, kept in step by hand; that enum is now
    # the built-in VOCABULARY only (the words the pickers offer and the CLI/MCP validate
    # against) and parses nothing, so the aliases live here alone and cannot drift.
    #
    # Takes a String rather than a Store type so Theme stays decoupled from Store, exactly as
    # `status_color` takes a plain Int.
    def self.mark_color(label : String) : Color
      key = label.downcase
      if c = @@custom_marks[key]?
        return c
      end
      case key
      when "red"                         then red
      when "orange"                      then orange
      when "yellow"                      then yellow
      when "green"                       then green
      when "blue", "cyan"                then syn_header
      when "purple", "magenta", "violet" then syn_literal
      else                                    yellow
      end
    end

    ROW_TINT      = 0.22 # same ratio, and the same reason, as MARKER_TINT above
    ROW_TINT_LUMA = 0.10 # hard cap on how far the band's perceived brightness may move

    # A History row's Colormarker band: the rule's hue MIXED INTO whatever band the row would
    # already have (canvas, the marked dim band, or the focused accent band), never replacing
    # it. The band is a lightness step and the rule is a hue, so the two compose — a selected
    # coloured row keeps the accent band's brightness AND gains the hue. Replacing it would
    # make "this is the cursor row" invisible on every coloured row, and a display feature may
    # never make the cursor harder to find.
    #
    # NOT `paper`/`soot`. Those exist for SHADING, which is a direction — a shadow drawn with
    # `blend(x, bg, t)` darkens on a dark palette and lightens on a light one, so it inverts on
    # half the built-ins. A tint is not a direction: it interpolates between two endpoints that
    # are BOTH already tuned for the pole in question (the hue comes from the active palette,
    # the base from the active theme's own bands). `marker_bg` is this construction at this
    # ratio and ships on all built-ins.
    #
    # The luma clamp is what makes the contrast guarantee provable rather than eyeballed.
    # Rec. 601 luma is a LINEAR combination of r,g,b and `blend` is a per-channel lerp, so
    #   luma(blend(h, b, t)) == luma(b) + t * (luma(h) - luma(b))
    # holds exactly. Scaling t down until that delta is within ROW_TINT_LUMA is therefore an
    # identity, for every hue, every band and both polarities. That matters because the row's
    # foregrounds are NOT re-picked: `muted` (TIME/TYPE/SIZE/DUR), `method_color` (METHOD) and
    # `FlowStatus.cell` (STA) each carry a meaning the renderer cannot re-choose for contrast
    # without destroying it. So the guarantee runs the other way — bound how far the band moves
    # and the existing semantic foregrounds stay valid on it.
    def self.row_tint(hue : Color, base : Color) : Color
      t = ROW_TINT
      d = (luma(hue) - luma(base)).abs
      t = ROW_TINT_LUMA / d if d * t > ROW_TINT_LUMA
      blend(hue, base, t)
    end

    # Linear RGB blend of `hue` toward `base` by ratio t (0 = base, 1 = hue).
    # Public: marker tints here plus the picker's banner entrance (colour fades
    # and the glint sweep) derive their in-between shades from the live palette.
    def self.blend(hue : Color, base : Color, t : Float64) : Color
      hr, hg, hb = hue.to_rgb_components
      lr, lg, lb = base.to_rgb_components
      Color.rgb(
        (lr.to_i + (hr.to_i - lr.to_i) * t).round.to_i.clamp(0, 255),
        (lg.to_i + (hg.to_i - lg.to_i) * t).round.to_i.clamp(0, 255),
        (lb.to_i + (hb.to_i - lb.to_i) * t).round.to_i.clamp(0, 255),
      )
    end

    # A readable ink for text drawn directly ON a saturated fill — e.g. the focused
    # sub-tab's focus_gold pill. Picks near-black or near-white by the fill's perceived
    # luminance (Rec. 601 luma, cheap + good enough for a fg/bg pick) so the label stays
    # legible whether the fill is a light gold (GORIDARK/ESPRESSO) or a darker one
    # (GORIDAY/LATTE) — and across custom palettes, which can set any focus_gold.
    private DARK_INK  = Color.from_hex("#111111")
    private LIGHT_INK = Color.from_hex("#fafafa")

    def self.ink_on(fill : Color) : Color
      luma(fill) > 0.6 ? DARK_INK : LIGHT_INK
    end

    # Rec. 601 perceived luminance, 0..1. Shared by ink_on and the paper/soot poles
    # below so "how bright is this colour" is answered one way across the app.
    def self.luma(c : Color) : Float64
      r, g, b = c.to_rgb_components
      (0.299 * r + 0.587 * g + 0.114 * b) / 255.0
    end

    # The palette's LIGHT pole and DARK pole.
    #
    # These exist because `blend(x, bg, t)` is not a direction: it darkens on a dark
    # palette and LIGHTENS on a light one. Anything shaded that way — a drop shadow, a
    # specular highlight — inverts on some built-ins (and on any custom theme).
    # Shade toward `soot` and light toward `paper` instead and the same code reads
    # correctly on GORIDARK and GORIDAY alike.
    def self.paper : Color
      luma(text_bright) > luma(bg) ? text_bright : bg
    end

    def self.soot : Color
      luma(text_bright) > luma(bg) ? bg : text_bright
    end

    # Called once per History row per frame. The captured spelling is upper-case in all but
    # a hostile request, so the common case is matched as written and `upcase` (an
    # allocation per row per frame) is paid only by a method that missed.
    def self.method_color(method : String) : Color
      case method
      when "GET", "HEAD", "QUERY" then return green # QUERY is safe + idempotent like GET (RFC 10008)
      when "POST", "PUT", "PATCH", "DELETE" then return yellow
      end
      case method.upcase
      when "GET", "HEAD", "QUERY"           then green
      when "POST", "PUT", "PATCH", "DELETE" then yellow
      else                                       muted
      end
    end

    def self.status_color(status : Int32?) : Color
      return muted if status.nil? || status == 0
      case status
      when 100..199 then accent # informational (a 101 upgrade is how every WebSocket opens)
      when 200..299 then green
      when 300..399 then accent
      when 400..499 then yellow
      else               red
      end
    end

    # Colour for a Store::Severity value (0=Info … 4=Critical). Takes a plain Int so
    # Theme stays decoupled from Store (like status_color/method_color). The issue
    # and Probe triage views keep their own private copies of this mapping.
    def self.severity_color(value : Int32) : Color
      case value
      when 4 then red    # Critical
      when 3 then orange # High
      when 2 then yellow # Medium
      when 1 then accent # Low
      else        muted  # Info / unknown
      end
    end
  end
end
