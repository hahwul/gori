<div align="center">
  <br>
  <img src="docs/static/images/gori-wallpaper.webp" alt="gori — the gold mark and wordmark above five peaks, flanked by the moon and sun">
  <p>A keyboard-driven HTTP intercepting proxy and pentesting toolkit for the terminal.</p>
</div>
<p align="center">
<a href=".github/CONTRIBUTING.md">
<img src="https://img.shields.io/badge/CONTRIBUTIONS-WELCOME-000000?style=for-the-badge&labelColor=black"></a>
<a href="https://github.com/hahwul/gori/releases">
<img src="https://img.shields.io/github/v/release/hahwul/gori?style=for-the-badge&color=black&labelColor=black&logo=web"></a>
<a href="https://crystal-lang.org">
<img src="https://img.shields.io/badge/Crystal-000000?style=for-the-badge&logo=crystal&logoColor=white"></a>
</p>

<p align="center">
  <a href="#installation">Installation</a> •
  <a href="#usage">Usage</a> •
  <a href="https://gori.hahwul.com/">Documentation</a> •
  <a href=".github/CONTRIBUTING.md">Contributing</a>
</p>

---

**gori** (고리, Korean for *ring*, *link*, or *loop*) records each request and response
as a *flow* you can inspect, edit, and replay. The terminal UI, CLI, and MCP server share
the same project database.

[Built-in tools](https://gori.hahwul.com/guide/) include **Repeater**, **Fuzzer**, **Decoder**, and **Comparer**.

![gori History showing HTTP, WebSocket, gRPC and SSE traffic with keyboard shortcuts along the bottom](docs/static/images/tui/readme.svg)

gori supports HTTP/1.1, HTTP/2, HTTP/3, WebSocket, gRPC, and SSE.
[HTTP/3 capture](https://gori.hahwul.com/reference/capabilities/#protocols-and-operations)
requires a transparent or reverse listener with HTTP/3 enabled.

## Installation

**macOS and Linux**

```bash
curl -fsSL https://gori.hahwul.com/install.sh | bash
```

**Windows** (Chocolatey)

```powershell
choco install gori
```

`gori update` installs the latest version or prints the command for your package manager.

[Homebrew](https://gori.hahwul.com/getting-started/installation/#homebrew) ·
[Linux packages](https://gori.hahwul.com/getting-started/installation/#linux-packages) ·
[Nix](https://gori.hahwul.com/getting-started/installation/#nix) ·
[Downloads](https://github.com/hahwul/gori/releases/latest) ·
[Build from source](https://gori.hahwul.com/getting-started/installation/#build-from-source)

## Usage

![The gori TUI, gori mcp, and gori run share a project with HTTP/1.1, HTTP/2, HTTP/3, WebSocket, gRPC, and SSE traffic.](docs/static/images/gori-in-the-loop.webp)

### Terminal UI

Run `gori` and open or create a project. The proxy listens on `127.0.0.1:8070` by default.

Press `Ctrl-P` and choose **Open browser** to launch a browser that uses the proxy and trusts
gori's CA. Visit your app, then open **History** to see the captured flows. Press `Space` for
actions on the selected flow.

[Quick start](https://gori.hahwul.com/getting-started/quick-start/) ·
[Privacy Mode for screen sharing](https://gori.hahwul.com/guide/proxy/#privacy-mode)

### AI agents

[Configure your MCP client](https://gori.hahwul.com/getting-started/ai-setup/) to launch
`gori mcp` over stdio. The MCP server doesn't start a capture proxy. Use `--read-only` to
prevent the agent from changing project data or sending live requests through MCP.

### Scripts and CI

```bash
gori run history --format json   # export captured flows as JSON
gori run --help                  # list available commands
```

[CLI reference](https://gori.hahwul.com/reference/cli/)

## Development

Install [Ruto](https://github.com/hahwul/ruto/) 0.1.0+ and the
[build dependencies](.github/CONTRIBUTING.md#getting-set-up).

```bash
ruto build
./bin/gori
```

See [CONTRIBUTING.md](.github/CONTRIBUTING.md) for testing and pull requests.

## Contributors

[![gori contributors and their contributions](docs/static/CONTRIBUTORS.svg)](https://github.com/hahwul/gori/graphs/contributors)

[Add a contributor](.github/contributor-mural.yml) for a patch, bug report, or reproduction.
