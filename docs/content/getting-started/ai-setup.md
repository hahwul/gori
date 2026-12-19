+++
title = "gori MCP and AI Agent Setup"
description = "Connect an AI agent to gori over MCP: install the server into your client, pin the project, and drive your first request."
weight = 30
+++

gori has three entry points over one project and one engine: `gori` (the TUI, for you), `gori run` (the headless CLI, for [scripts](/guide/scripting/)), and `gori mcp` (the [MCP server](/guide/mcp/), for AI agents). This page is the AI path. It gets an agent connected to a gori project and running its first request.

There is no chat window inside the TUI. You bring your own model and client. gori exposes the project as tools, and the agent reads your traffic and drives the same tools you do. For the full tool catalog and deeper topics (live intercept, the design rationale), see the [MCP Server guide](/guide/mcp/).

> **Before you begin.** [Install gori](/getting-started/installation/) and have an MCP-capable client ready (Claude Code, Claude Desktop, OpenAI Codex, Antigravity, Grok, Hermes, and others). Claude Desktop can skip the install and use the bundle below.

## 1. Install the server into your client

`gori mcp` speaks JSON-RPC 2.0 over stdio. An AI client spawns it, sends requests on STDIN, and reads results on STDOUT. STDERR carries logs.

### Claude Desktop, from a bundle

Download the `.mcpb` for your machine and open it. Claude installs the bundled binary; gori does not need to be on `PATH`.

| Platform | Bundle |
|----------|--------|
| macOS Apple Silicon | [`gori-osx-arm64.mcpb`](https://github.com/hahwul/gori/releases/latest/download/gori-osx-arm64.mcpb) |
| macOS Intel | [`gori-osx-x86_64.mcpb`](https://github.com/hahwul/gori/releases/latest/download/gori-osx-x86_64.mcpb) |
| Windows x86_64 | [`gori-windows-x86_64.mcpb`](https://github.com/hahwul/gori/releases/latest/download/gori-windows-x86_64.mcpb) |
| Linux x86_64 | [`gori-linux-x86_64.mcpb`](https://github.com/hahwul/gori/releases/latest/download/gori-linux-x86_64.mcpb) |
| Linux arm64 | [`gori-linux-arm64.mcpb`](https://github.com/hahwul/gori/releases/latest/download/gori-linux-arm64.mcpb) |

You can also double-click the file, or choose Settings → Extensions → Advanced settings → Install Extension. The server starts unbound on the `@recon` profile. Ask it to list or create a project. The bundle does not install the TUI. [Claude Desktop extension](/getting-started/installation/#claude-desktop-extension) has the details, including why not to enable this and `gori mcp --install-claude` together.

When gori is already installed, it can write each client's config for you:

```bash
gori mcp --install-claude-code   # Claude Code
gori mcp --install-claude        # Claude Desktop
gori mcp --install-codex         # OpenAI Codex
gori mcp --install-agy           # Antigravity (CLI, App, IDE)
gori mcp --install-grok          # Grok
gori mcp --install-hermes        # Hermes
gori mcp --install-pi            # Pi
```

| Flag | Client | Config written |
|------|--------|----------------|
| `--install-claude` | Claude Desktop | `claude_desktop_config.json` in the platform's app-config directory (see below) |
| `--install-claude-code` | Claude Code | `~/.claude.json` (`mcpServers.gori`), or `$CLAUDE_CONFIG_DIR` |
| `--install-codex` | OpenAI Codex | `~/.codex/config.toml` (`[mcp_servers.gori]`), or `$CODEX_HOME` |
| `--install-agy` | Antigravity (CLI, App, IDE) | `~/.gemini/config/mcp_config.json` (`mcpServers.gori`) |
| `--install-grok` | Grok | `~/.grok/config.toml` (`[mcp_servers.gori]`) |
| `--install-hermes` | Hermes | `~/.hermes/config.yaml` (`mcp_servers.gori`), or `$HERMES_HOME` |
| `--install-pi` | Pi | `~/.pi/agent/mcp.json` (`mcpServers.gori`), or `$PI_CODING_AGENT_DIR` |

Pi requires an MCP adapter such as [pi-mcp-adapter](https://github.com/nicobailon/pi-mcp-adapter). Install it with `pi install npm:pi-mcp-adapter`, then restart Pi. `--install-pi` writes the MCP server configuration.

Each command prints the file it wrote and the launch command it recorded. Codex and Grok use a TOML `[mcp_servers.gori]` table and Hermes a YAML `mcp_servers:` entry. The other clients use JSON. Restart the client (or reopen the session) afterward so it reloads its MCP servers.

Only Claude Desktop and Hermes vary per platform. Hermes reads `$HERMES_HOME` when it is set, and otherwise `~/.hermes` (`%LOCALAPPDATA%\hermes` on Windows). Claude Desktop's location follows Electron's app-data directory: `~/Library/Application Support/Claude/` on macOS, `%APPDATA%\Claude\` on Windows, and `$XDG_CONFIG_HOME/Claude/` (default `~/.config/Claude/`) on Linux. gori reads that variable, so a Nix or home-manager session that moves it is followed too. A Flatpak build reads that variable inside its own sandbox, so copy the printed file into `~/.var/app/<app-id>/config/Claude/` yourself.

To wire it up by hand, point any MCP client at the `gori mcp` command over stdio, with no extra arguments.

**Checkpoint.** Your client lists gori's tools (`list_history`, `send_request`, `project_info`, and the rest). If they do not appear, confirm the client was restarted and that `gori` is on the `PATH` the client uses.

## 2. Bind a project (or let the agent pick one)

Each gori project is its own database. After install, `gori mcp` always connects:

| How the client starts MCP | What happens |
|---------------------------|--------------|
| Inside a Git repository | Path-binds that workspace to its own gori project |
| Outside a Git repository (common for Desktop / global agents) | Starts **unbound**. Handshake succeeds, and the agent calls `list_projects` / `create_project` / `switch_project` before traffic tools |
| Installed with `--project` / `--db` | Serves that project from the first tool call |

Have the agent call `project_info` first. When `bound` is false, it should list or create a project (create auto-binds when unbound), then switch if needed. When bound, confirm the name, database path, and selection source before mutating data.

To fix the project at install time (add `--pin-project` as well if the agent must not switch away from it):

```bash
gori mcp --project my-engagement --install-codex     # a named project's database
gori mcp --db /path/to/project.db --install-claude-code   # a specific database file
```

The full selection rules live in [Choosing a Project](/guide/mcp/#choosing-a-project).

## 3. Hand off safely with read-only

By default the server also exposes action tools that send live requests and write issues. To give an agent (or a teammate you do not fully trust with the target) only the read tools, install it read-only:

```bash
gori mcp --read-only --install-claude-code
```

Read-only keeps `list_history`, `get_flow`, `list_sitemap`, and the other inspection tools while disabling `send_request`, issue writes, and the intercept mutators. Pure-compute helpers like `decode` and `jwt_decode` stay available because they never touch the network or your data. To set this from gori itself, **Settings → AI → MCP permissions** turns each group of tools (sending traffic, intercept control, editing project data, scope, projects) **on**, **ask** or **off** for the next `gori mcp` start. **ask** puts each call in front of you as an approval card ([Permissions from Preferences](/guide/mcp/#permissions-from-preferences)).

The installed entry serves the `@recon` profile (read and map the capture, replay a request, record issues and notes) unless you pass `--tools`, because the full catalogue costs context: a client loads every tool's schema before the first question and keeps it for the session. Install with `--tools='*'` for every tool, including the workbench and intercept control, or `--tools=@minimal` (read History and flows, talk to you) for less. Either combines with `--read-only`. [Choosing Which Tools Are Exposed](/guide/mcp/#choosing-which-tools-are-exposed) compares their sizes.

## 4. Drive your first request

With the tools live, prompt the agent in plain language. It maps your intent onto the read and action tools:

> "List the last 20 POSTs to `/login`, resend the newest one with a different password, and open an issue if the status code changes."

A capable agent turns that into a short tool sequence:

```text
→ list_history   method:POST path~/login   (newest 20)
→ get_flow       <the newest flow>
→ send_request   POST /login  (edited body)
→ create_issue   "Auth bypass on /login" severity:high
```

Each agent action lands in gori's notification center tagged as agent-driven and rendered differently from your own actions, so you can see what an agent did to the project while you were on another tab.

## Next Steps

- [MCP Server](/guide/mcp/): the full tool catalog, live intercept, and why gori uses an MCP seam
- [CLI Reference](/reference/cli/): every `gori mcp` flag
- [Query Language](/reference/query-language/): the filter syntax agents use with `list_history`
