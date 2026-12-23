+++
title = "HTTP Proxy and Web Security Guides"
description = "In-depth gori guides for HTTP interception, Repeater, fuzzing, scanning, and MCP workflows."
weight = 20
+++

## The Interface at a Glance

Use `[` and `]` to move between tabs, or press the number shown next to a tab to open it directly.

Press `Space` to browse common commands for the current pane or `Ctrl-P` to search by name. See [Space Menu & Palette](/guide/space-menu-and-palette/) for details and [Quick Start](/getting-started/quick-start/) for essential shortcuts.

| Tab | Purpose |
|-----|---------|
| **Project** | Home: scope, host overrides, env vars, description and tags, network |
| **Activity** | Project events and agent actions |
| **Target** | Sitemap (host → path endpoint tree) + Discover (spider & directory brute-force) + Diff (retest: two projects at endpoint scale) + Params (parameter inventory per endpoint) |
| **History** | Captured (and imported) flows with full request/response detail |
| **Intercept** | Hold requests/responses for a manual decision |
| **Repeater** | Request workbench (incl. WebSocket & gRPC modes) |
| **Fuzzer** | Intruder-style fuzzer with four attack modes |
| **Steps** | A flow of several requests, sent again with a step skipped, repeated, moved or sent as another user |
| **Miner** | Hidden-parameter discovery |
| **OAST** | Out-of-band callback listener for blind vulnerabilities |
| **Sequencer** | Token randomness / predictability analysis |
| **Decoder** | Encode / decode / hash pipeline |
| **JWT** | Decode, re-sign, and attack JSON Web Tokens |
| **Cookie** | Decode, verify, crack, and re-sign Flask / Rack / Django session cookies |
| **Comparer** | Side-by-side diff of two flows |
| **Rewriter** | Match & Replace rules that rewrite traffic in flight |
| **Colormarker** | Row-colour rules for History, by query |
| **Probe** | Passive & light-touch active security scanner |
| **DOM** | What pages write to dangerous sinks in the browser, and their `message` listeners |
| **Authorize** | Replay a request under several identities to find broken access control |
| **Issues** | Triage results by severity and status |
| **Evidence** | Request and response snapshots saved in the project |
| **Notes** | Per-project Markdown notes |
| **Help** | Keyboard shortcuts and links |

The tab bar shows these nine tabs by default.

```text
1:Project  2:Target  3:History  4:Intercept  5:Repeater  6:Fuzzer  7:Probe  8:Issues  9:Notes   0:Tabs
```

Press `1` through `9` to open a numbered tab, and the same number again to enter it. Press `0` for the full list, including tabs outside the bar. Type a name to narrow the list. **Evidence** appears after you save the first snapshot in the project. Press `?` in any tab to see keyboard shortcuts.

To rearrange tabs, open Settings (`Ctrl-,`) → **Appearance** → **Tabs** or choose `settings:tabs` in the command palette. Tabs above the divider are numbered in the order they appear.

- Use `⇧K` and `⇧J` to move the selected tab up or down. When all nine slots are full, moving a tab above the divider moves the last tab below it.
- Press `Space` to move the selected tab across the divider. If the bar is full, use `⇧K` to swap tabs.
- Turn off **Display → Tab bar slots** to remove the limit. `0` still opens the full list.

You can toggle **capture** (`c`), **intercept** (`i`), and the **scope filter** (`s`) from any tab.
