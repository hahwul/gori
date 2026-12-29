# Documentation design

This document records the design contract for the gori documentation site. It complements the product architecture in `.github/DESIGN.md`; it does not redefine gori's runtime behavior.

## Direction

The site should feel like gori before a reader reaches the first command. Its visual language comes from the TUI: compact labels, precise dividers, keyboard cues, status-like metadata, and restrained terminal framing. The result must still read as editorial documentation rather than a terminal replica.

The gori logo and the existing gold, indigo, cream, and near-black palette remain the brand anchors. Layout, type scale, rhythm, navigation, and illustration may be more experimental, provided that body text, code, tables, focus states, and headings remain immediately readable.

The implementation stays native to Hwaro: Crinja templates, the existing Markdown processor, and local CSS and JavaScript. It adds no frontend framework or runtime dependency.

## Information architecture

The current build contains 100 pages across English and Korean. Each language has 18 Guide articles and 14 Playbook chapters, plus their section covers. Both languages must expose the same page set and ordering.

General documentation uses a compact manual navigation:

- Getting Started contains four ordered pages and expands when active.
- Guide exposes its overview and four topic groups. Only the group containing the current page expands.
- Reference contains eight ordered pages and expands when active.
- Playbooks appears as a prominent link to a separate field guide, without placing its 14 chapters in the general sidebar.

Themes opens a standalone playground from the header or compact menu. The English and Korean pages share one editor and one set of sample terminal views. The TUI remains the source of built-in colors. After changing a palette, run `crystal run scripts/export_themes.cr` from the repository root and commit `docs/static/data/themes.json`. The theme spec checks every field against Crystal. Hwaro can build the site from the checked-in JSON without installing gori.

After a TUI layout change, run `just docs-samples` and commit `docs/static/data/theme-samples.json`. The exporter in `scripts/export_theme_samples.cr` draws History, Detail and Settings at three terminal widths using a temporary project with fixed local data. It needs Crystal and the project shards. It opens no proxy or terminal and uses no external traffic. To change the example, edit `seed` for the flows or `draw` for the selected view. Each line contains runs of text indexed into a table of foreground, background and bold styles. Palette field names let the editor recolor the result live.

The wallpaper editor lives in the English and Korean guides. Both read the plain text samples from `static/samples/wallpapers/`. Each download row in the guide also supplies a sample to the editor. When changing a drawing, update both gallery tables and any matching code blocks. Rebuild the ZIP with `python3 docs/tools/check-wallpapers.py --pack`, then run `python3 docs/tools/check-wallpapers.py` against the local server. The three preview sizes follow `ProjectPicker.card_metrics` with Miss Ring enabled.

Playbooks has its own book context. The section index acts as a cover, shows all chapters grouped into four parts, and explains how to work through them. Chapter pages use a numbered table of contents, open the current part, and provide a route back to the general Guide.

Existing public paths remain unchanged, including every `/guide/`, `/playbooks/`, `/reference/`, and `/ko/` URL. English and Korean remain first-class variants rather than one language falling back to the other.

## Content metadata

Front matter is the single source of truth for both catalogs and navigation:

- `weight` defines page and chapter order.
- `extra.card_description` optionally shortens the catalog text while preserving the full page description.
- `extra.group` defines the Guide topic or Playbook part.
- The group value is localized (`Core` / `핵심`, for example), while matching weights keep the language variants aligned.

This metadata is the most fragile part of the design. A missing group can create a blank navigation part, and duplicate or drifting weights can reorder translations differently. Guide and Playbook archetypes therefore include an explicit weight and a valid default group. Every new EN/KO pair must use corresponding weights and a valid localized group name.

Section landing pages must not maintain a second hand-written page list. Hwaro templates build those catalogs from the same metadata, preventing the landing page, sidebar, and book contents from drifting apart.

## Readability and motion

Body copy and code remain the visual priority. Experimental treatments belong in navigation, covers, dividers, figures, and metadata rather than behind long-form text. Line length, contrast, heading hierarchy, table overflow, and code wrapping must work before decorative effects are added.

Motion should be short, low-amplitude, and informative: revealing a section, acknowledging a state change, or orienting the reader. The site must honor `prefers-reduced-motion`, must not hide content without JavaScript, and must not require animation to understand state.

The landing is the one place where art comes before documentation. It is eight screens of one viewport each on native `scroll-snap`, so the wheel turns a page rather than scrolling one, with one fixed canvas behind them (`static/js/home-art.js`) that paints every scene as an ordered-dither field in four inks (`--art-0..3` on `body.is-home`, swapped per theme). The scenes are the ring knot approaching, the loop with packets on it, a History table raining past five figures, the TUI captures as a film strip, the MCP seam, the name set as pixel Hangul, and the wallpaper's five peaks under the install line. Chapters crossfade in luminance under the dither, which makes one screen dissolve into dots and re-form as the next. The DOM holds only the words, so a no-script visit reads as eight plain screens, and under `prefers-reduced-motion` the field is still drawn but without the ambient drift, the eased dissolve or the glyph decode. The labels use a self-hosted Latin subset of DotGothic16 (`static/fonts`, OFL) over the mono stack; Hangul labels fall through to the system face. Elsewhere the knot appears as a still `<pre>` (`templates/partials/glyph-knot.html`, generated from `static/images/gori.png` at 22 rows) on the 404 page.

The static illustrations share a 240 × 144 grid, two dither patterns and a star in `templates/partials/section-orbit.html`. Use each drawing once per page so SVG IDs remain unique. Both languages use the same artwork.

- `section.html` pairs Getting Started, Guide and Reference with Horizon, Binary and Saturn.
- `partials/document.html` maps the four Getting Started articles to Liftoff, Comet, Relay and Compass. Keep the illustration beside the heading so the article retains its full text width. Other articles have plain headings.
- `themes.html` puts Meridian next to the playground title. Scope icon sizing to buttons so the planet keeps its proportions.
- `partials/book-cover.html` places Moonrise between the title and footer on the Playbooks cover.

Only Guide numbers its topic groups. Articles use a single breadcrumb above the title. Keep product names in commands such as `gori run` and omit redundant brand prefixes in titles.

Keyboard and screen-reader behavior is part of the design. Native links, buttons, `details`/`summary`, visible focus, `aria-current`, a skip link, and a logical heading order take precedence over custom interaction.

Search loads the current language’s index on demand. Results show the parent page for section links and use the heading IDs that Hwaro generates. In outlines with at least 12 headings, the active section expands automatically and a separate button toggles each group without moving the reader.

Use keycaps for recognizable shortcuts and keep settings and code examples in code styling. Terminal screenshots and gallery images open in a native dialog. Use the zoom controls or the plus and minus keys, then pan with touch or the arrow keys on the focused image area. Escape returns focus to the original screenshot.

## Validation

Run `python3 docs/tools/check-reading.py` against a running `hwaro serve -i docs` to check Guide links, keyboard jumps, keycaps, section search, outline controls, screenshot zoom, Korean emphasis and mobile tables in both languages. This optional browser check uses Python Playwright and Chromium. Set `CHROMIUM` to use a system browser and pass the local site URL as the first argument for a custom port.

Before merging documentation design changes:

1. Run `hwaro build -i docs` and confirm all 100 content pages render without template or front-matter errors.
2. Run `hwaro serve -i docs` and inspect the generated site in a browser at narrow mobile, tablet, laptop, and wide desktop viewports.
3. Check light and dark themes, English and Korean, long titles, code blocks, tables, and pages with deep heading trees. At 320px, check that the English Reference title fits. At 390px, check that the Statusline field names and descriptions fit together without horizontal scrolling.
4. Verify the compact manual navigation, active Guide group, Playbook cover, chapter numbering, current Playbook part, mobile navigation toggle, previous/next paths, and the return to Guide. Confirm the four Guide groups appear in the page contents and that the active entry stays visible near the end of Hotkeys.
5. Follow internal links and retained anchors, especially section index anchors such as `#topics`, `#contents`, and `#next-steps`.
6. Confirm search finds pages in both languages and opens the correct localized URL. Check the empty state and retry after an index load failure.
7. Navigate header, search, sidebar, theme control, language control, and page contents using only the keyboard; verify visible focus and current-page state. Tab and Shift+Tab stay in search until it closes, then focus returns to the opener.
8. Test with JavaScript disabled and with reduced motion enabled. Core content and navigation must remain usable.

For changes to Themes, run `node --test docs/tools/palette.test.mjs` with Node 22.12 or newer. With Hwaro running, use `python3 docs/tools/check-themes.py` with Playwright and Chromium to check navigation, editing, files and shared links in both languages.

If page counts or the Guide and Playbook chapter counts change, update this document and verify that both languages changed together.
