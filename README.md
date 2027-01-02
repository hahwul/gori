<div align="center">
  <br>
  <img src="docs/static/images/gori-wallpaper.webp" alt="gori — the gold mark and wordmark above five peaks, flanked by the moon and sun">
  <p>A fast, keyboard-driven HTTP intercepting proxy and pentesting toolkit for the terminal,<br>built for humans and AI agents.</p>
</div>
<p align="center">
<a href="https://github.com/hahwul/gori/blob/main/.github/CONTRIBUTING.md">
<img src="https://img.shields.io/badge/CONTRIBUTIONS-WELCOME-000000?style=for-the-badge&labelColor=black"></a>
<a href="https://github.com/hahwul/gori/releases">
<img src="https://img.shields.io/github/v/release/hahwul/gori?style=for-the-badge&color=black&labelColor=black&logo=web"></a>
<a href="https://crystal-lang.org">
<img src="https://img.shields.io/badge/Crystal-000000?style=for-the-badge&logo=crystal&logoColor=white"></a>
</p>

<p align="center">
  <a href="#installation">Installation</a> •
  <a href="#usage">Usage</a> •
  <a href="docs/">Documentation</a> •
  <a href=".github/CONTRIBUTING.md">Contributing</a>
</p>

---

**gori** (고리, Korean for *ring, link, loop*) sits in the loop between your client and its target.
It captures every request and response as a *flow* you can replay, fuzz, and scan across HTTP/1.1,
HTTP/2, HTTP/3, WebSocket, gRPC, and SSE, and holds HTTP/1.1, HTTP/2 and HTTP/3 traffic for editing
in flight.
The TUI, `gori run`, and MCP share one engine and one project, so scripts and AI agents can drive
the same engagement. The [capability matrix](https://gori.hahwul.com/reference/capabilities/)
lists what each protocol and surface supports.

![gori History showing HTTP, WebSocket, gRPC and SSE traffic with keyboard shortcuts along the bottom](docs/static/images/tui/readme.svg)

<details>
<summary><strong>Features</strong></summary>

### Capture & Intercept
- Capturing proxy for HTTP/1.1, HTTP/2, WebSocket, gRPC, and SSE, plus HTTP/3 on a transparent or reverse listener
- Intercept on HTTP/1.1, HTTP/2 and HTTP/3, gRPC included: hold, edit, forward, or drop in flight. WebSocket messages too, with `proto:ws`
- Searchable History with a query language
- Scope rules, hostname overrides, and match & replace

### Replay, Fuzz & Decode
- Repeater for crafting and re-sending requests, including WebSocket and gRPC
- Fuzzer with four attack modes
- Decoder for chained encode / decode / hash, including signed session cookies
- Comparer for diffing two flows
- Inline JWT / SAML / GraphQL / protobuf / MessagePack / CBOR decoding, hex view, and pretty-printing
- Copy a request as cURL, Python, `fetch`, Go, httpie, or a CSRF PoC

### Discover & Scan
- Probe: a passive and light-touch active vulnerability scanner
- Param Miner for hidden parameters
- Authorize: replay one request under several identities to find broken access control
- Sequencer for grading the randomness of session, CSRF, and reset tokens
- Cookie workbench to verify, crack, and re-sign Flask / Rack / Django session cookies
- OAST collector for blind SSRF, XXE, and injection
- Findings triage with Markdown / JSON / SARIF export

### Keyboard-first Workflow
- Command palette (`Ctrl-P`) and space menu (`Space`) reach every action
- Rebindable hotkeys and colour themes
- Mouse support, multi-line editing, and go-to-line

### Headless & Scriptable
- `gori run` for scripts and CI
- `gori mcp`, an MCP server for AI agents (it does not start a capture proxy)

</details>

## Installation

### Quick install (macOS / Linux)

```bash
curl -fsSL https://gori.hahwul.com/install.sh | bash
```

Update with `gori update`. On a Chocolatey, Homebrew, Snap, or AUR install it prints the package manager's command.

On Windows, use [Chocolatey](#chocolatey), or download `gori-windows-x86_64.exe` from [Releases](https://github.com/hahwul/gori/releases/latest), rename it to `gori.exe`, and put it on your `PATH`.

### Linux packages

Download the `.deb` or `.rpm` for x86_64 or ARM64 from [Releases](https://github.com/hahwul/gori/releases/latest).
Follow the [package installation guide](https://gori.hahwul.com/getting-started/installation/#linux-packages) to verify the checksum and install or upgrade with `apt` or `dnf`.

### Chocolatey

The [Chocolatey package](https://community.chocolatey.org/packages/gori) installs the Windows x86_64 binary:

```powershell
choco install gori
```

### Homebrew

```bash
brew tap hahwul/gori
brew trust hahwul/gori
brew install gori
```

### Nix

```bash
nix run github:hahwul/gori               # run without installing
nix profile install github:hahwul/gori   # install
```

### From source

The default build needs [Crystal](https://crystal-lang.org/) `>= 1.21.0`, `pkg-config`, SQLite, Brotli, Zstd and OpenSSL 3.5+. For a debug build, [run `ruto build`](#development). For a release build, the script below uses CMake to build the pinned HTTP/3 libraries locally. Install CMake first (`brew install cmake` on macOS, `apt install cmake curl xz-utils` on Debian or Ubuntu). Skip the script and the export if your system already provides ngtcp2 with its OpenSSL adapter and nghttp3.

```bash
git clone https://github.com/hahwul/gori.git
cd gori
scripts/build-quic-deps.sh
export PKG_CONFIG_PATH="$PWD/.quic-deps/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
shards build --release   # writes bin/gori
```

> System libraries (Brotli / Zstd, ngtcp2 / nghttp3), offline builds, and other options are in the
> [Installation guide](https://gori.hahwul.com/getting-started/installation/).

## Usage

One engine and one project, three entry points.

![One engine, three ways in: you through the TUI, your AI agent through gori mcp, your scripts through gori run](docs/static/images/gori-in-the-loop.webp)

### For humans: `gori` (TUI)

```bash
gori
```

The proxy listens on `127.0.0.1:8070`. A short first-run wizard picks the theme, and a new
**global default** bind if that port is taken (projects can pin their own later). To intercept
HTTPS, trust gori's root CA: **Open browser** in the palette (`Ctrl-P`) launches a browser that
already trusts it and is proxied. Captured traffic lands in **History**. `Ctrl-P` opens the
command palette and `Space` the context actions.

Before sharing your screen, use `Ctrl-P` → **Privacy Mode: Toggle** and check for **PRIVACY ON**.
History keeps its table layout and colors in read-only mode. By default you see timestamps,
standard HTTP methods, protocols, host aliases, status codes, source labels, media types,
response sizes and durations. Dots mask hidden values. The TYPE column shows a short label
for known media types and `other` for unrecognized ones. It omits header parameters.
The filter, custom columns, preview and other views stay hidden. Press `H` to see History
and use the arrow keys to move. Aliases stay stable for the session. After 5,000 distinct
hosts, additional hosts appear as a dash to keep memory use bounded.

Use `Ctrl-P` → **Privacy Mode: Configure** to toggle fields individually with `Space`, then press
`Enter` to apply. If you decline additions, fields you removed stay hidden. The checklist is saved
in `settings.json`. Each sharing session asks again before showing real hosts, paths,
query strings or the project name.
The optional Headers summary shows only a known MIME type, bodies only their stored size and
notifications only an unread count. **Privacy Mode: Reset** restores the current defaults.

Stop sharing before you toggle the mode off and confirm. Protection covers the current
gori screen and any window title gori controls. Check shell-managed titles, existing terminal
scrollback and other windows separately. Stored data and exports are unchanged.

```bash
gori --listen 0.0.0.0 --port 8080   # global bind for this run only (not persisted)
```

### For AI agents: `gori mcp` (MCP server)

`gori mcp` is a [Model Context Protocol](https://modelcontextprotocol.io) server. An AI client
spawns it over stdio, reads your traffic, and uses the tools you do. Write the config for your
agent, then restart the client:

```bash
gori mcp --install-claude-code   # Claude Code   (~/.claude.json)
gori mcp --install-claude        # Claude Desktop
gori mcp --install-codex         # OpenAI Codex
gori mcp --install-agy           # Antigravity   (~/.gemini/config/mcp_config.json)
gori mcp --install-grok          # Grok
gori mcp --install-hermes        # Hermes        (~/.hermes/config.yaml)
gori mcp --install-pi            # Pi            (~/.pi/agent/mcp.json)
```

Pi needs an MCP adapter, such as [pi-mcp-adapter](https://github.com/nicobailon/pi-mcp-adapter)
(`pi install npm:pi-mcp-adapter`). The installer honors `PI_CODING_AGENT_DIR` when set.

Claude Desktop can install gori without a separate binary. Download the `.mcpb` for your
machine from the [latest release](https://github.com/hahwul/gori/releases/latest)
(`gori-osx-arm64.mcpb`, `gori-osx-x86_64.mcpb`, `gori-windows-x86_64.mcpb`, or a Linux bundle)
and open it. Claude starts the bundled `gori mcp` server unbound, on the `@recon` profile.
The [AI setup guide](https://gori.hahwul.com/getting-started/ai-setup/) has the links.

An installed entry serves the `@recon` tool profile (read and map the capture, replay a request,
record issues and notes); add `--tools='*'` for every tool. Add `--read-only` for an untrusted
agent: read tools only, no live requests. The
[AI Setup guide](https://gori.hahwul.com/getting-started/ai-setup/) covers connecting an agent and
running a first request.

### For scripts: `gori run` (headless CLI)

`gori run` runs the same engines without the UI, for scripts, CI, or an agent's shell:

```bash
gori run history --format json      # dump captured flows as JSON
gori run sitemap                    # endpoints seen so far
gori run --help                     # every subcommand
```

All three share one project database. The full guide is in the
[documentation](https://gori.hahwul.com) and in the app's **Help** tab.

## Development

With [Ruto](https://github.com/hahwul/ruto/) 0.1.0+, one command builds the debug binary. If `pkg-config` cannot find all three HTTP/3 libraries, `ruto build` downloads the pinned sources, verifies their checksums and builds them in `.quic-deps` for reuse. That step needs CMake, curl, and tar with xz support. Install CMake with `brew install cmake` on macOS, or `apt install cmake curl xz-utils` on Debian or Ubuntu.

```bash
ruto build            # debug binary at bin/gori
ruto build -- light      # lower compiler memory, without debug info
./bin/gori            # run without installing
```

On x86-64 Debian or Ubuntu with Crystal 1.22.3, install `llvm-19` and
`libjemalloc2` to [reduce build and test memory](.github/CONTRIBUTING.md#build-memory).
The first `ruto build -- light` prepares a compiler that subsequent builds and tests reuse.

If `shards build` fails with `ld: library 'nghttp3' not found`, repeat the [export above](#from-source) in your current shell or run `ruto build`. To omit HTTP/3, run `shards build -Dwithout_http3`.

If linking fails with undefined `BrotliDecoder*` symbols, `libbrotlidec` is missing or
`pkg-config` cannot find it. The
[Installation guide](https://gori.hahwul.com/getting-started/installation/) covers the system
libraries, the `-Dwithout_native_codecs` offline build and the `-Dwithout_http3` build.

Note JSON exports use Crystal's UTF-8 validator by default. For large exports,
`shards build -Dwith_simdutf` selects [simdutf](https://github.com/simdutf/simdutf)'s
experimental C API for note bodies. Install the full shared library with
`simdutf_validate_utf8` available to the linker and runtime loader (tested with
simdutf 9.6.0). Both builds use Crystal to replace invalid bytes.

For a small local test run, try `ruto test-light -- spec/local_time_spec.cr`. The
[test guide](.github/CONTRIBUTING.md#choosing-a-task) covers testing changed files,
running isolated specs and splitting larger suites into batches.

## Contributors

[![The people who built gori, with what each of them contributed](docs/static/CONTRIBUTORS.svg)](https://github.com/hahwul/gori/graphs/contributors)

Contributions are welcome. See [CONTRIBUTING.md](.github/CONTRIBUTING.md) to get set up. The line
under each name says what the contribution was, because bug reports and reproductions count too.
To credit someone, edit [`.github/contributor-mural.yml`](.github/contributor-mural.yml).

## Why "gori"?

gori (고리) is Korean for **ring, link, or loop**, which is where the tool sits: in the loop
between your client and its target. *Sit in the loop.*
