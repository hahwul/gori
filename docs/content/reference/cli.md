+++
title = "CLI Reference"
description = "Every gori subcommand and command-line flag: the TUI, the headless gori run suite for scripts and CI, the MCP server, CA and settings."
weight = 10
+++

Reference for the `gori` command line. Running `gori` with no subcommand starts the TUI.

```text
gori [command] [options]
```

| Command | Description |
| --------- | ------------- |
| `tui` | Start the proxy and terminal UI (default) |
| `run` | Non-interactive suite over a project |
| `mcp` | Model Context Protocol stdio server |
| `ca` | Print the root CA path / PEM, or regenerate / import the CA |
| `settings` | Show or edit `settings.json` |
| `wizard` | Interactive first-run setup |
| `tutorial` | Guided TUI tour (navigation, space menu, palette, edit mode, proxy & CA, capture, intercept) |
| [`doctor`](#gori-doctor) | Print a local environment summary or a Markdown bug report draft |
| `update` | Channel-aware self-update (binary / Chocolatey / Homebrew / Snap / AUR / Nix) |

Global flags: `-v` / `-V` / `--version`, `-h` / `--help`, and `--config PATH` (a settings file for one run; see [`--config PATH`](#config-path) below).

## gori tui

Start the intercepting proxy and TUI. This is the default when no subcommand is given.

```bash
gori
gori tui --listen 0.0.0.0 --port 8080
```

| Option | Description |
| -------- | ------------- |
| `-l`, `--listen=HOST` | Global bind address for this process (defaults to `settings.json`, else `127.0.0.1`). Not persisted. A project's own bind still wins when set. |
| `-p`, `--port=PORT` | Global bind port for this process, `0`-`65535` (defaults to `settings.json`, else `8070`). Not persisted. Project `net.bind_port` still wins when set. |
| `--project=NAME` | Open this project (name or dir slug), skipping the project picker |
| `--db=PATH` | SQLite database path; opens it directly, skipping the project picker. Not with `--project` |
| `--ca-dir=PATH` | Directory for the root CA |
| `--insecure-upstream` | Do not verify upstream TLS certificates |

> `GORI_HOME` is an environment variable, not a flag. Without `--project` or `--db`, the TUI opens on the project picker. Bind flags only set the global layer for this run. See [Configuration](/getting-started/configuration/#network). For the root CA path, use [`gori ca`](#gori-ca).

## gori run

The non-interactive suite. Each subcommand operates over a project. With neither `--project` nor `--db` it uses, in order: the project `GORI_PROJECT` names, the one pinned with [`project switch`](#project-switch), or the most-recently-active project. It says which once on stderr (`gori run: using project demo (from GORI_PROJECT)`), because the last of the three moves whenever another project is written to. A `GORI_PROJECT` or pin that names no project is refused, never skipped. `--project` and `--db` are alternatives. Passing both is a usage error. See the [Scripting guide](/guide/scripting/) for the working patterns.

```bash
gori run <subcommand> [verb] [options]
```

| Subcommand | Description |
| ------------ | ------------- |
| `capture` | Run the proxy and stream captured flows to STDOUT |
| `shell` · `shell --print` | Open `$SHELL` (or run `-- CMD`) proxied through a live gori and trusting its CA, or print the export lines |
| `browser` | Open a browser through a live gori proxy with its CA configured |
| `android devices` · `setup` · `undo` | Route an Android emulator or rooted device through a live gori over adb and trust its CA, or undo it |
| `history` (`ls`) | List / query captured flows |
| `history delete <id>…` · `delete -q QL` · `clear` | Hard-delete flows by id (every id must exist, or nothing is deleted), every flow a query matches (`--yes`), or wipe the project's History (`--yes`) |
| `show <flow-id>` | Print one flow's request and response |
| `compare <id-a> <id-b>` | Diff two flows' request or response |
| `diff --from A --to B` | Retest report: diff two projects at endpoint scale (added / gone / changed / unchanged / removed) |
| `intercept` | Inspect and drive a capturing TUI's live intercept queue |
| `send [URL]` | Send one request built from a URL (curl-shaped) or a raw request, without creating a Repeater session |
| `repeater <flow-id>` · `list` · `show` · `create` · `update` · `send` | Re-send a captured flow, or list / print / create / edit / execute Repeater sessions (incl. WebSocket) |
| `repeater ws <id>` | Open a persistent WebSocket session on a saved repeater; stream frames from stdin to stdout |
| `repeater race <id> <id>…` | Fire several saved sessions as one synchronized race (HTTP/1.1 last-byte sync, HTTP/2 or HTTP/3 single-packet) |
| `repeater timing <id> <id>` | Differential timing analysis of two saved sessions: which one is consistently slower, by response order and quartiles |
| `repeater minimize <id>` | Strip a saved request to the smallest form that keeps the response |
| `repeater h2` | Send a field-native HTTP/2 request from an ordered HPACK field list |
| `repeater move <id>` · `delete <id>…` | Reorder the workbench strip by tab number, or close one or more saved sessions |
| `fuzz [<flow-id>]` | Intruder-style fuzzer |
| `fuzz save` · `list` · `show` · `delete` | Store a sweep's every result permanently, then page and prune the archive |
| `mine [<flow-id>]` | Hidden-parameter discovery |
| `sequence` (`seq`) `[<flow-id>]` | Grade token randomness (live replay, or `--tokens` for a pasted list) |
| `authorize [<flow-id>…]` | Replay captured flows under several identities and judge each response against a baseline (broken access control) |
| `cache-deception [<flow-id>…]` | Check flows for web cache deception: prime authenticated, re-request anonymously, then compare with a cache-busted anonymous control |
| `cache-poisoning [<flow-id>…]` | Check flows for web cache poisoning through the unkeyed headers and query params you name |
| `probe [QL]` | Passive security scan (no requests) |
| `probe issues` · `show` · `dismiss` · `promote` · `delete` | Triage persisted Probe findings |
| `probe rules` · `mode` | List / arm scan rules; get or set the scan mode |
| `dom` · `listeners` · `show` · `delete` · `clear` | What hooked pages wrote to DOM sinks, and their `message` listeners |
| `discover` | Spider and brute-force endpoints into the Sitemap |
| `wordlist` (`list`) · `show` · `save` · `rename` · `delete` | The global wordlist catalog: named lists any `--wordlist` / `-w` takes by name (`delete` needs `--yes`) |
| `import` | Bulk-import flows into History from a HAR / URL list / OpenAPI / Postman / Insomnia / Burp / WSDL / GraphQL introspection file, or a curl command |
| `sitemap [QL]` | Host → path endpoint tree |
| `sitemap tag` | Pin, clear, or list a free-text memo on a sitemap path |
| `sitemap params [QL]` | Per-endpoint parameter inventory: names by location, counts, sample values, reflected values |
| `sitemap js` | Endpoints captured JavaScript references and nobody requested (`--scan` reads new bundles; sends nothing) |
| `sitemap export [QL]` | The captured API as an OpenAPI 3.0.3 document (JSON or YAML) |
| `oast listen` · `presets` | Out-of-band callback listener (interactsh & friends) |
| `oast list` · `resume` · `release` | List, resume, or release the project's saved OAST listening sessions |
| `oast providers` | List / add / update / enable / disable / delete saved OAST providers |
| `jwt [<token>]` | Decode, re-sign, or generate attack payloads for a JWT |
| `saml [<response>]` | Generate signature-bypass variants of a SAML response |
| `cookie [<cookie>]` | Decode, verify, brute-force, or forge a Flask / Rack / Django session cookie |
| `decoder <chain> [input]` | Run a Decoder encode / decode / hash chain |
| `notes [<n>]` · `create` · `update` · `append` · `delete` | Read, write, edit, or delete project notes (`delete` needs `--yes`) |
| `notify <summary>` | Show the operator one line in the gori TUI (the ring and Miss Ring), from a script |
| `issues` · `show` · `create` · `update` · `delete` | List / filter / export issues, show one, or write and remove issues (`delete` needs `--yes`) |
| `links` · `add` · `delete` | Evidence pointers from an issue or note to a flow, Repeater session, or job |
| `evidence` | Freeze, list, show, link, unlink, or delete frozen request+response copies |
| `retest` · `add` · `update` · `remove` · `move` · `clear` · `run` · `runs` · `show` · `forget` | An issue's retest steps: list, add, edit, reorder and remove them, run the retest (exit `1` unless it passes), and list its run history |
| `steps` · `create` · `show` · `update` · `vary` · `run` · `runs` · `issue` · `delete` | Multi-request flows: build one, add variants of it, run them, and file what changed |
| `redact` | Manage safe-export redaction profiles (`profiles`, `use`, `default`, `set`, `rm`) |
| `rewriter` · `add` · `update` · `rm` · `enable` · `disable` · `preview` | Manage Match & Replace rules |
| `rewriter preset list` · `add` | List the response-modification presets, and install one as ordinary Match & Replace rules |
| `rewriter extract` · `update` · `bindings` | Manage session-binding extract rules, and list the `$BIND.NAME`s they declare |
| `colormarker` · `add` · `update` · `rm` · `enable` · `disable` · `move` · `preview` · `color` | Manage History row-colour rules |
| `views` · `add` · `set` · `rename` · `scope` · `rm` | Manage saved History views: named QL queries the list is narrowed by, as a lens |
| `session` · `add` · `from-flow` · `edit` · `rm` · `baseline` · `show` · `refresh` · `from-request` | Session slots: the named identities a send or an Authorize run goes out as, and the Repeater steps that re-authenticate one |
| `grpc [schema]` · `reflect` · `forget` | The gRPC `.proto` lens: show what is loaded, fetch descriptors by server reflection, drop a cached target |
| `graphql schema <flow-id>` | A GraphQL schema as compact SDL, read from a flow whose response is an introspection result, or with `--send` by re-sending the flow's request as the introspection query (scope-gated); `--filter`, `--max-bytes`, `--legacy`, `--format json` (MCP `graphql_schema`'s object) |
| `project [list]` | List projects holding captured traffic (`--all` for every one) |
| `project create <name>` | Create (or reopen) a project by name |
| `project rename <name> <new-name>` | Change a project's display name |
| `project describe <name> <text>` · `--clear` | Set or clear a project's description |
| `project tag <name> <tag>...` · `--clear` | Replace or clear a project's tags |
| `project switch <name>` (`use`) · `--clear` | Pin the project every `--project`-less command reads |
| `project export <name>` | Save a compact, WAL-safe `.gori` project archive |
| `project import <archive>` | Add a project archive as a new project |
| `project delete <name>` | Delete a project and everything captured in it (`--yes` to confirm) |
| `project prune` | Delete the empty projects whose bound workspace directory is gone (`--yes` to confirm) |
| `project scope` | List / add / update / delete / enable / disable scope rules |
| `project sandbox` | Get / set the hard-containment sandbox gate (`status`, `on`, `off`) |
| `project env` | List / set / delete project env vars (`$ENV.KEY` substitution) |
| `project host-override` | List / add / update / delete project host to IP dial overrides |
| `project network` | List / get / set / unset the project's own network settings (`net.*`: upstream proxy and credentials, destination host, timeouts, capture cap, bind) |

Common flags across read subcommands: `--project=NAME`, `--db=PATH`, `--format=FMT` (usually `text` or `json`), and `--json`, which is `--format=json` on every command whose `--format` offers it. An unknown option or subcommand prints one line naming the nearest real one (`did you mean --format?`) and where `--help` is, on stderr. A subcommand typed as an MCP tool name is answered with the command it means (`gori run list_history` names `gori run history`). Under `--json`, a command that is refused prints `{"ok":false,"error":…,"error_kind":…,"error_code":…,"retryable":false}` on stdout, the object `send` prints for a refused send, and still exits 1 with the plain line on stderr. A command that already printed its answer adds nothing. `error_code` is `INVALID_ARGUMENT` for a bad option, value or subcommand, `NOT_FOUND` for an id, name or `--db` path that does not exist, `CONFIRM_REQUIRED` for a call that needs a flag such as `--yes` to go ahead, `SCOPE_BLOCKED` for a target the project scope or the Sandbox refuses, `NETWORK_ERROR` (with `"retryable":true`) for a server that did not answer, and `INTERNAL` for work that failed once it had started. A write refused as a duplicate (`project scope add`/`update`, `project host-override add`/`update`) prints the same shape with `"error_kind":"duplicate"`, MCP's `"error_code":"INVALID_ARGUMENT"` and the row already there as `existing_id`. A write that did not commit, because another gori holds the project or the file is not writable, prints it with `"error_kind":"busy"`, MCP's `"error_code":"PROJECT_BUSY"` and `"retryable":true`. A project that will not open is `PROJECT_BUSY` when a peer holds it and `NO_PROJECT` otherwise, and a `--project` or `--db` that names nothing is `NOT_FOUND`. A single-row delete that takes `--json` answers `{"ok":true,"deleted":true,"id":…}` (`name`, `key` or `target` for a row addressed by one), and one that empties a table (`probe delete --all`, `grpc forget --all`) answers `{"ok":true,"deleted":true,"count":N}`. A delete's `--help` says whether it takes `--json`. Global flags go **after** the verb: `gori run rewriter rm 1 --project=x`. `gori run rewriter --project=x rm 1` is a usage error.

A flag that two commands named differently answers to both names: `--request-file` and `--request` (the raw request), `--insecure-upstream` and `--insecure`, `--unsafe-methods` and `--unsafe`, `--show-values` and `--include-sensitive` (on `session` and `project env`), and `--url` and `--target` on `send`. `--help` lists the second name as `(alias: …)`.

`cache-deception` and `cache-poisoning` check all named flow ids before sending; a missing id ends the run with the `NOT_FOUND` object under `--json`. An unreadable `send --request-file` and command usage refusals return `INVALID_ARGUMENT` objects under `--json`.

Read subcommands open the store read-only and never take the capture lock, so they are safe to run against a project a live TUI is capturing into. `history` with a `body:` query opens it for writing, to index flows that are still waiting for the search index. A `--db` file that is not a gori project (another tool's SQLite database, or an empty file) is refused before anything touches it. Commands that create their database (`import --db`, `capture --db`) still initialise an empty file, but refuse one that holds another tool's tables.

Write subcommands share that project's WAL database with the TUI and MCP. They serialize through
the Store writer and can run while the TUI is open, but a capture commit can temporarily own the
SQLite writer slot. A short-lived subcommand gives its SQLite open/writer waits a one-second budget. If the
slot is still busy, the required write exits non-zero and says the project is locked by another gori, with the workaround (retry, or read it with a read-only subcommand).
A subcommand that keeps the project open for a whole run (`discover`, `fuzz`, `import`, `mine` with a `--macro`, `probe`, `retest run`,
`oast listen`/`resume`, `intercept`, `sitemap js --scan`) keeps the standard five-second wait instead. A
repeater send also fails when its network response could not be saved,
so a script can tell a completed write from a response that needs attention.

#### Output contract

STDOUT carries data. Warnings, counts, and export confirmations go to STDERR, so a pipe stays clean. A reader that closes the pipe early (`… | head`) exits `0` quietly.

Captured text in `text` output shows control and invisible characters by name (`⟨ESC⟩`, `⟨NBSP⟩`, `⟨ZWSP⟩`, `⟨RLO⟩`), whether or not STDOUT is a terminal, so an escape sequence in a request cannot drive your terminal and a hidden character is visible. The `show` and `repeater` text views keep their line breaks, CRLF included. `--format json` carries those characters as they are, replacing only invalid UTF-8, and `--format raw` is the exact bytes.

`--format json` is one JSON document and `--format jsonl` is one object per line, on every command:

| Subcommand | `--format json` | `--format jsonl` |
|------------|-----------------|------------------|
| `history` | One array, streamed row by row | One object per line |
| `capture` | One array, opened at start and closed when the capture stops (`--for`, `--max`, a signal) | One object per completed flow, as it completes |
| `fuzz`, `mine`, `discover`, `authorize`, `cache-deception`, `cache-poisoning` | One JSON array; `fuzz`'s is in index order, not completion order | One object per line, as each result lands |
| `sequence` | The single report | Each sample as it lands, then the report |

| Exit code | Meaning |
| ----------- | --------- |
| `0` | Success |
| `1` | Error: a failed send, an unreadable project, a mutation that could not be applied, or a `fuzz` / `mine` / `discover` / `sequence` / `authorize` / `cache-deception` / `cache-poisoning` / `probe --active` run in which no request got an answer (a dead or refusing target is not a clean "nothing found") |
| `3` | A verdict gate tripped: `run fuzz --fail-if-no-matches` completed but nothing matched (and no `--stop-on` / `--stop-after-matches` condition was met), or `run probe --fail-on=LEVEL` reported an issue at or above LEVEL |
| `126` / `127` | `run shell -- CMD` could not run CMD (`126`) or did not find it (`127`). Once CMD runs, the exit status is its own |
| `4` | `capture` stopped because the program that started it is gone: the `--parent-pid` process exited, or STDIN closed under `--exit-on-stdin-close`. It shuts down as it does on SIGTERM |
| `129` | `capture` stopped by SIGHUP. It shuts down as it does on SIGTERM (status and `--ready-file` removed) and keeps the status dying by HUP gave |
| `130` | Interrupted by SIGINT/SIGTERM. `capture` (which exits `0` when `--for` or `--max` ends it), `fuzz`, `mine`, `discover`, `sequence`, `authorize`, `probe`, `cache-deception`, `cache-poisoning` and `repeater minimize` flush what they collected first, then exit `130` so a scripted `&& next-step` does not treat a truncated run as a finished one |
| `141` | `capture` stopped because the reader of its STDOUT went away (a broken pipe on the next flow). It shuts down as it does on SIGTERM and keeps the status dying by SIGPIPE gave |

A fuzz run that matched nothing *and* errored on every send exits `1`, with or without `--fail-if-no-matches`, so "no findings" stays distinguishable from "never reached the target". A run whose stop condition was met is exempt from both rules. A send that timed out can meet `--stop-on 'time:>=5000'` while it stays an unmatched error row.

A create takes `--format json` and answers with the new row. `repeater create`, `issues create`, `notes create`, `views add`, `colormarker add`, `rewriter add`, `rewriter extract add`, `probe rules add`, `oast providers add`, `links add`, `project scope add` and `project host-override add` print one object on STDOUT, read back after the write committed, in the shape that family's listing prints for the same row, so a script takes the id with `jq .id`. The id is the one the rest of that family takes: a number for most, the rule name (`custom_p_7`) for a probe rule and the provider key (`p_3`) for an OAST provider. A view is addressed by name, so its object carries `name` and `key` in place of an id. `notes create` adds `index`, the position the text line names, and `links add` adds `created`, which is `false` for a pair that was already linked (with that link's id). Text output is unchanged.

```bash
issue=$(gori run issues create --title "IDOR on /v1/users/{id}" --severity high --format json | jq .id)
gori run links add --owner=issue --id="$issue" --ref=flow --ref-id=42 --format json
```

### run capture

```bash
gori run capture --port 8070 --format json --for 5m
```

| Option | Description |
| -------- | ------------- |
| `-l`, `--listen`; `-p`, `--port` | Global bind for this process (settings default; project override still wins) |
| `--project=NAME` | Project to write to (default: the `GORI_PROJECT` or `project switch` project, else `default`) |
| `--db=PATH` | Database path |
| `-k`, `--insecure-upstream` | Skip upstream TLS verification |
| `--ca-dir=DIR` | Directory for the root CA, as `gori --ca-dir` takes it |
| `--format=FMT` | `text`, `jsonl` (one object per flow, streamed), or `json` (one array, closed when the capture stops) |
| `--for=DURATION` | Stop after e.g. `30s`, `5m`, `1h` |
| `--max=N` | Stop after N completed flows; upgraded tunnels count after they close |
| `--ready-file=PATH` | Once listening, write `{"host","port","listening","ca","pid","db","applied_generation"}` to PATH atomically, and remove it on exit. A symlink at PATH is replaced, not followed. For a program that starts the capture: wait for the file instead of reading the banner. `-p 0` picks a free port, and the file names it |
| `--parent-pid=PID` | Stop once process PID exits, checked every second, and exit `4`. A PID that is not running is refused at start |
| `--dom-hooks` | Add gori's script to HTML pages in scope and record what they write to dangerous sinks, as the DOM tab does ([what it changes](/guide/scanning/#dom-hooks)). Refused with exit `1` when the project has no scope include rule |
| `--exit-on-stdin-close` | Stop when STDIN reaches end of file, as it does at once when the program holding its other end exits, and exit `4`. Without the flag STDIN is not read, so a capture started with `< /dev/null` keeps running |

A capture stops cleanly on SIGINT, SIGTERM and SIGHUP: held requests are released, pending flows are closed, and the project's capture status and the `--ready-file` are removed. It stops the same way when the reader of its STDOUT goes away (exit `141`, on the next flow it would print) and, with `--parent-pid` or `--exit-on-stdin-close`, when the program that started it is gone (exit `4`), saying why in one STDERR line. After SIGKILL both files stay behind, but the capture lock goes with the process, so the next capture starts normally and overwrites them. Check `pid` before trusting an old ready file.

### run shell

Open a terminal whose tools go through a live gori and trust its CA, without touching OS settings. It is the terminal counterpart of the palette's **Open browser**.

```bash
gori run shell                            # interactive $SHELL; `exit` to leave
gori run shell -- curl https://target/    # one command, exits with its status
eval "$(gori run shell --print)"          # export lines for the shell you are already in
gori run shell --print --shell fish | source
```

The address comes from the gori capturing the project (its live port, even after a port fallback), and the CA from the one that gori signs with. When nothing is capturing the project, the command refuses unless `--proxy` names an address. It also refuses, and says so, when the project's capture files belong to another user, because they name the proxy and the CA the shell would trust. When capture is paused, it warns and continues. It also warns when the root CA lacks the subjectKeyIdentifier or keyUsage extension that strict clients such as Python 3.13+ require, and names `gori ca regenerate`.

| Option | Description |
| -------- | ------------- |
| `--project=NAME`; `--db=PATH` | Which live gori to point at (default: the `GORI_PROJECT` or `project switch` project, else the most recently active one) |
| `--proxy=HOST:PORT` | Use this proxy address instead of looking up a live capture |
| `--ca-dir=DIR` | CA directory (default: the capturing gori's, else `~/.gori/ca`) |
| `--print` | Print `export` lines instead of starting a shell |
| `--shell=SYNTAX` | Syntax for `--print`: `sh` (default off Windows; also `bash`, `zsh`), `fish`, or `powershell` (also `pwsh`; default on Windows) |
| `--keep-no-proxy` | Keep the inherited `NO_PROXY` instead of unsetting it |
| `--client=TAG` | Put `TAG` in the proxy variables as the login's username (`http://TAG:x@127.0.0.1:8070`), so everything this shell sends is tagged [`client:TAG`](/guide/proxy/#client-tags). 1 to 64 of `A-Z a-z 0-9 . _ -` |
| `--format=FMT` | With `--print`: `text` (the export lines, default) or `json` |

`--print --format json` prints the same environment as one object, for a program that starts the client itself:

```json
{"proxy": "http://agent-1:x@127.0.0.1:8070", "proxy_address": "127.0.0.1:8070", "client_tag": "agent-1",
 "ca_cert": "/home/me/.gori/ca/root.crt.pem", "ca_bundle": "/home/me/.gori/shell/ca-bundle-….pem",
 "set": {"GORI_SHELL": "1", "HTTPS_PROXY": "http://agent-1:x@127.0.0.1:8070", "SSL_CERT_FILE": "…", …},
 "unset": ["NO_PROXY", "no_proxy"], "notes": [], "not_covered": ["Go on macOS built with …", …],
 "capture": "acme on localhost:8070"}
```

`set` is in the order the export lines apply it, and `unset` names what they remove. `set` leaves out the `GORI_SHELL_ORIG_*` records (below), which copy the terminal's own variables verbatim, an inherited proxy password included: they are for an interactive gori shell, not for a child environment a program builds. `notes` are the warnings the text form prints on STDERR, and `not_covered` is the "Not covered" list below.

What gets set: `http_proxy`, `https_proxy`, `HTTP_PROXY` and `HTTPS_PROXY` point at gori, and `NO_PROXY`/`no_proxy` are unset so local targets are captured too. `SSL_CERT_FILE`, `CURL_CA_BUNDLE`, `REQUESTS_CA_BUNDLE`, `GIT_SSL_CAINFO`, `AWS_CA_BUNDLE`, `PIP_CERT`, `CARGO_HTTP_CAINFO`, `DENO_CERT` and `NIX_SSL_CERT_FILE` point at a bundle under `~/.gori/shell/`. That bundle holds the store the terminal already trusted (your own `SSL_CERT_FILE`, else the system roots) plus gori's root, because most of these variables replace a tool's trust store rather than add to it. A CA variable you had set for one tool (say `REQUESTS_CA_BUNDLE`) gets its own file with gori's root added, rather than the shared one. `NODE_EXTRA_CA_CERTS` adds gori's root, `NODE_USE_ENV_PROXY=1` turns on Node's proxy support, and `GODEBUG=x509sslcertoverrideplatform=1` makes Go on macOS read `SSL_CERT_FILE`. `GORI_SHELL=1` and `GORI_PROXY=HOST:PORT` mark the shell for your prompt:

```bash
# ~/.zshrc or ~/.bashrc
[ -n "$GORI_SHELL" ] && PS1="(gori) $PS1"
```

Every variable the shell replaces or unsets is recorded as `GORI_SHELL_ORIG_<NAME>` (for example `GORI_SHELL_ORIG_HTTPS_PROXY`). A gori started inside the shell (`gori run send`, a second capture) does not use the shell's proxy variables as its own upstream, so its traffic is not captured twice. It uses the recorded proxy and `NO_PROXY` instead, and an upstream you configure explicitly still applies. A shell started inside a gori shell also starts from the recorded values, so it does not keep trusting the outer gori's CA.

Not covered: Go programs built with a toolchain older than 1.27 on macOS verify through the keychain. Go never proxies `localhost` or loopback addresses. Node uses the proxy only in releases that support `NODE_USE_ENV_PROXY` (stable in v22.21 and v24.10). Java needs a truststore via `JAVA_TOOL_OPTIONS`. Tools that pin their own trust store are not covered.

### run browser

Open a browser through a running gori proxy with its CA configured. This command and the TUI's **Open browser** share a profile under `~/.gori/browser/` for the same browser, proxy host and port, and CA. The command stays in the foreground until the browser exits, and Ctrl-C closes the browser.

```bash
gori run browser                                   # the first detected browser
gori run browser --browser brave
gori run browser --remote-debugging-port 9222      # for a browser-automation MCP server
```

It finds the proxy the way [run shell](#run-shell) does, and refuses with the same message when nothing is capturing the project.

| Option | Description |
| -------- | ------------- |
| `--project=NAME`; `--db=PATH` | Which live gori to point at (default: the `GORI_PROJECT` or `project switch` project, else the most recently active one) |
| `--proxy=HOST:PORT` | Use this proxy address instead of looking up a live capture |
| `--ca-dir=DIR` | CA directory (default: the capturing gori's, else `~/.gori/ca`) |
| `--browser=ID` | `chrome`, `chromium`, `brave`, `edge`, `vivaldi` or `firefox` (default: the first detected; with `--remote-debugging-port`, the first Chromium-based one) |
| `--remote-debugging-port=N` | Open a Chrome DevTools Protocol port on loopback; `0` lets the browser pick one. Chromium-based browsers only |

With `--remote-debugging-port`, the command prints the endpoint the browser reports (`http://127.0.0.1:N`). Point a browser-automation MCP server at it, and the pages it drives are captured in gori:

```bash
npx @playwright/mcp@latest --cdp-endpoint http://127.0.0.1:9222
npx chrome-devtools-mcp@latest --browserUrl http://127.0.0.1:9222
```

If that profile is already open in a running browser, the launch is refused, since the running browser takes it as a new window and opens no port.

{% alert(type="warning") %}
A DevTools port gives any local process full control of the browser without authentication. It can read cookies and run script on every site, including the sessions you are logged into in that profile. gori opens it only when you ask, only on loopback, and closes it with the command. An agent driving the browser is not gated by the project scope the way MCP `send_request` is. Its traffic is captured like any other browser's.
{% end %}

### run android

Point an Android emulator or rooted test device at a live gori over `adb`. It is the palette's **Set up Android device** for scripts. gori keeps its loopback bind. `adb reverse` maps the device's `127.0.0.1:PORT` to it, and the device's global HTTP proxy is set to that address.

```bash
gori run android devices                 # serial, state, model, api=N,emulator,root (adbd as root; listing never asks su)
gori run android setup --dry-run         # print the adb commands, change nothing
gori run android setup --system          # trust the CA in the system store, as root
gori run android undo
```

`setup` finds the gori the way [run shell](#run-shell) does. `--user` (the default) pushes the CA to `/sdcard/Download/gori-ca.crt` and opens Security settings. Install it there as a CA certificate. Apps targeting API 24+ trust a user CA only if their network security config opts in. `--system` mounts a tmpfs over `/system/etc/security/cacerts` holding the existing certificates plus gori's root as `<subject_hash_old>.0`. It runs as root (adbd as root, or `su`), shows every command first under `--dry-run`, and is gone when the device reboots. Without root it is refused rather than downgraded to `--user`, and Android 14+ (API 34), which reads system CAs from the Conscrypt APEX, is refused for now.

`undo` sets `http_proxy` to `:0`, removes the reverse mapping (the port is read back from the device's proxy, or `--device-port`), deletes the pushed file and, with root, unmounts the tmpfs. It is safe to run twice. A user CA you installed stays in Settings until you remove it.

| Option | Description |
| -------- | ------------- |
| `--serial=S` | The device (default: the only one connected) |
| `--user`; `--system` | `setup`: how the CA is trusted (default `--user`) |
| `--device-port=N` | The port the device dials on its loopback (default: gori's port; `undo`: read from the device) |
| `--project=NAME`; `--db=PATH`; `--proxy=HOST:PORT` | `setup`: which live gori to point at, as for [run shell](#run-shell). The address must be on this machine's loopback |
| `--ca-dir=DIR` | `setup`: CA directory (default: the capturing gori's, else `~/.gori/ca`) |
| `--dry-run` | Print the plan without changing anything. The device is still read (API level, root) |

Not covered: certificate pinning, and traffic that ignores the global proxy.

### run history / ls

```bash
gori run history -q 'status:5xx' --limit 100 --format json
```

| Option | Description |
| -------- | ------------- |
| `-q`, `--query=QL` | Query-language filter (also accepted positionally) |
| `-n`, `--limit=N` | Max rows (default 50) |
| `--count` | Print how many flows match instead of listing them: a bare number, or `{"count": N}` under `--format json`/`jsonl`. Same filters as the listing (`-q`, `--view`, `--in-scope`, `--hide-static`), so the number and the rows agree. `--column`, `--no-columns`, `--format har` and `--redact` are refused beside it, and `-n` does not apply |
| `--sort=RANK` | List the top `-n` matches by `slowest` (duration), `ttfb` (time to first byte), or `largest` (request + response bytes, the size the row prints) instead of newest first, ties newest first. A ranking, not a page. Refused beside `--count` and `--format har` |
| `--since=ID` | Only flows with an id above `ID`, **oldest first** (`--since 0` starts at the first flow), as MCP `list_history` `since` reads them. Pass the last row's id back for the next page, starting from `last=0` (an empty page keeps the previous id): `last=$(gori run history --since "$last" --json \| jq ".[-1].id // $last")`. An id this project never issued is refused. Not with `--before-id`, `--sort` or `--count` |
| `--before-id=ID` | Only flows with an id below `ID`, newest first: page older by passing the last row's id back. Not with `--since`, `--sort` or `--count` |
| `--view=NAME` | Apply a saved [view](#run-views). Its query is ANDed with `-q`, as the TUI's `v` picker layers over the filter bar. An unknown name is refused, and the error names the ones that exist. Listing and `--count` only |
| `--in-scope` | Only flows in the project's configured scope: the TUI's `s` lens, opt-in and independent of whether that lens is enabled. Capture still records everything; empty when no scope rules exist |
| `--hide-static` | Leave out images, fonts and audio/video: the TUI's [hide-static lens](/guide/proxy/#hide-static), the same as `-q -static:true`, and independent of whether that lens is on |
| `--lenient` | Don't refuse a query naming an unknown field; search that token as text |
| `--strict` | Refuse a query with a term QL would drop (an invalid value) instead of warning, as MCP `strict:true` does |
| `--column=SPEC` | Show an extracted value per row (repeatable). `[LABEL=][req\|res:]kind:selector`, e.g. `header:x-request-id`, `RID=req:header:authorization`, `jsonpath:data.id`, `regex:token=(\w+)`, `position:0:32`. Any `--column` **replaces** this project's configured [History columns](/guide/proxy/#columns) |
| `--no-columns` | Don't draw this project's configured History columns |
| `--format=FMT` | `text`, `json` (one array), `jsonl` (one object per line), or `har` |
| `--include-sensitive` | Emit `Authorization` / `Cookie` / `Set-Cookie` / `Proxy-Authorization` / API-key values instead of `[REDACTED]`, in `json`'s per-row `headers` and in a `header:`/`cookie:` column. Inert in the other formats, which say so on STDERR |
| `--redact [PROFILE]` | Sanitize request/response **bodies** before writing them, using a [redaction profile](#run-redact). `--format har` carries a body; on the other formats only a `regex:`, `jsonpath:` or `position:` column reads one, so it applies there when such a column is shown and is refused otherwise. Those columns read through the project's default profile too, as `show` does; `--no-redact` reads the captured body |
| `--no-redact` | Write the captured bodies even where redaction is the configured default |
| `--redact-preview` | List what `--redact` would replace, one row per value, and write no HAR |

Subcommands: `history show <id>` (same as `run show`), `history delete <id>…` (one id or several, in one transaction; an unknown id refuses the whole call), `history delete -q QL --yes`, `history clear --yes`. Under `--json` a delete answers `{"ok":true,"deleted":true,"ids":[…]}` (also for one id; `-q` lists the flows it matched) and `clear` answers `{"ok":true,"deleted":true,"count":N}`.

This project's [History columns](/guide/proxy/#columns) are drawn by default, so a headless listing shows what the TUI's History tab shows. `--no-columns` gives the plain listing. In `text` they print as `label=value` after the row, every column, empty ones included. In `json` they arrive as a `columns` object, absent when no column is defined. A `=` separates the label only when it comes *before* the first `:`, so `regex:token=(\w+)` is the pattern and not a column named `regex:token`. Each column costs one extra read per printed row, and up to 512 KiB of body for the three body-scoped kinds.

Each `json`/`jsonl` row carries the flow's absolute `url` and a compact `headers` object for the request (a repeated header name becomes an array), and `error`, the reason an errored flow failed (`null` on other rows; `capture`'s JSON lines carry it too). Bodies are not inlined. Use `run show` for them.

Sensitive header values are masked in that object by default, as `[REDACTED:3f1c9ab4]`. Equal values share a [tag](#run-redact), so two users' cookies can be told apart without showing either. The row is marked `sensitive_headers_redacted: true` when anything was withheld. `--include-sensitive` returns the captured bytes. A `Set-Cookie` (in a `header:set-cookie` column, `show`, an evidence export or SARIF) keeps its cookie name and attributes and withholds only the value: `sid=[REDACTED:3f1c9ab4]; Path=/; Secure; HttpOnly`. Names, wire order and the repeat count survive either way. An [obs-fold](https://www.rfc-editor.org/rfc/rfc9110#section-5.2) continuation is folded into the field it continues and redacted with it.

The same redaction covers a `header:` column whose selector names a sensitive header, and every `cookie:` column, since a named cookie's value is part of the `Cookie` header the row is already withholding. It does not cover `regex:`, `jsonpath:` and `position:` columns, which can lift a credential out of any byte of the message. It also does not cover a credential in the query string, which is part of `url` and `target`, or the `text` listing. `--format har` carries the captured message in full so the document stays replayable.

Every row also carries `source`, where the flow came from (`proxy`, `repeater`, `fuzzer`, `discover`, `import`, …; `null` on a flow captured before gori recorded provenance), plus `source_surface` (`tui` / `cli` / `mcp`) and `source_ref` when there is one. The text format prints a `[repeater]`-style chip on anything that is not ordinary captured traffic. Filter on it with [`src:`](/reference/query-language/#src-provenance). A flow whose client named itself with a proxy login also carries `client_tag` (a `[client NAME]` chip in text; [client tags](/guide/proxy/#client-tags), QL `client:`). The same keys are on MCP `list_history` and `get_flow`.

`history delete -q QL` deletes every flow the query matches and needs `--yes`. Without it, it prints how many would go and refuses. A query naming a field QL does not know (`methd:`) is refused too. With neither an id nor `-q` it refuses. To wipe the project, use `history clear --yes`.

`--format har` writes the result set as one HAR 1.2 log on STDOUT, oldest entry first, so a query can be handed to a teammate or loaded into Burp, Charles, or a browser's network panel. See [HAR export](#har-export).

### run show

```bash
gori run show <flow-id> --format raw
```

`--headers-only` and `--max-body=BYTES` make the `text` and `json` views compact. `--headers-only` replaces each body with a line naming its size (`[body omitted by --headers-only: 149504 bytes]`; in JSON the body object keeps `encoding` and `size` and gains `omitted: true`). `--max-body` prints the first BYTES of each decoded body followed by `[… truncated by --max-body: showing 2048 of 149504 bytes]` (in JSON `text`/`base64` hold the prefix, `size` the total, `shown_size` the prefix, and `truncated` is true). Either one also leaves out the sections derived from the bodies: decoded views, gRPC messages, WebSocket frames and SSE events. A transcript is still named with its count (`=== SSE EVENTS (40) — not printed under --max-body ===`, or `{"count": 40, "omitted": true}`). They are refused with the other formats, which write the whole message, and with each other.

`--ws-match=QUERY` prints only the WebSocket messages that match, in every format that carries the transcript: `ws:needle` (case-insensitive), `ws~regex`, or a bare needle, matched as the [`ws:` query term](/reference/query-language/#websocket-messages) matches. A line on STDERR names how many of the socket's messages were kept.

`--find=REGEX` prints where REGEX (matched as QL `body~`) occurs in the response body, or the request with `--request-only`, as `offset`, `length` and a quoted snippet per line. `--format json` gives MCP `get_response_body_chunk{find}`'s object. It searches the bytes that tool pages, so each offset is a `get_response_body_chunk` offset for the same part: the decoded body unless `--find-raw`, and a request head or chunked trailers carrying a credential are skipped unless `--include-sensitive`. `--find-max=N` (default 20), `--find-context=BYTES` (default 40, max 200) and `--find-from=OFFSET` (the `next_offset` STDERR names when there are more) shape it. Text and json only. `--redact`, a redaction profile on by default (pass `--no-redact`), `--original`, `--headers-only`, `--max-body` and `--ws-match` are refused, since each would search other bytes than the pager's.

`--reflected` adds a section to the `text` and `json` views listing where the response repeats a value the request sent: the input's name, what it landed in (`header`, `text`, `attribute`, `script`…), whether its quotes and angle brackets came back unescaped, and a `get_response_body_chunk` offset. It never prints the value. It is the TUI's [Reflected values](/guide/proxy/#reflected-values) view, and does not combine with `--request-only` or `--find`.

`--original` prints a flow as it was before a [Match & Replace rule](/guide/proxy/#match-replace) or an Intercept edit changed it: the client's request and the origin's response, in any `--format`, with a side nothing changed shown as stored. A flow nothing changed is refused.

`--format` is `text`, `json`, `raw` (exact bytes), `har` (a one-entry HAR log), or one of the **request-as-code** serializers: `curl`, `python` (requests), `fetch` (JavaScript), `go` (net/http), `httpie`, and `csrf` (a self-submitting HTML CSRF PoC). Each emits byte-identical text to the TUI's `Space` → `Y` **Copy as…** row of the same name. `transcript` writes an LLM API call as Markdown for a report, each request message under its role and then the reply with its tool calls (the **LLM transcript** row), and is refused for a flow that is not one. `--request-only` / `--response-only` limit the output and do not apply to `har` or `transcript`. `--response-only` is refused for every request-as-code format. Three caveats go to STDERR, outside the snippet on STDOUT: a request body cut at the capture cap is carried short, a WebSocket flow serializes as the upgrade handshake with none of its frames, and a `curl` or `httpie` body no command line can carry (a NUL, or for httpie bytes that are not UTF-8) is left out, with `--request-only --format raw` named for its exact bytes. Decoded SAML/JWT/GraphQL/params, WebSocket messages, and SSE events are included where present.

#### Safe evidence export

`--redact [PROFILE]` writes the **sanitized derivative** of the flow instead of the captured bytes. Values a [redaction profile](#run-redact) names are replaced by a keyed placeholder, `[REDACTED:3f1c9ab4]`. Equal values get equal tags, so a reader can still see that the token in the request is the token in the response without seeing either. The tag is an HMAC under a secret minted once per install, not a digest of the value, so a short value such as a 4-digit PIN or a wordlist password cannot be recovered from it.

It applies to every `--format`, since the flow is sanitized once before anything renders it: `raw`, `text`, `json`, `har`, and all six request-as-code serializers. `--no-redact` writes the captured bytes even when redaction is this project's or this install's default. `--redact-preview` lists what would go (side, JSON Pointer or form key, the rule that fired, the placeholder) and prints no document.

What it covers and what it does not:

- **Bodies only.** Heads, URLs and query strings are untouched, and a line on STDERR says so. A credential in a `Cookie` header or a `?token=` query string (the `url` in a HAR, curl's argument, the row's `target`) is not part of a profile.
- **The stored bytes never change.** History, the Repeater, the Comparer and `get_response_body_chunk` keep reading the capture. Sanitizing happens on the way out. Replay after an export is byte-identical to replay before it.
- **A JSON body is re-serialized**, so a sanitized one carries gori's whitespace and key order rather than the origin's. When the exact framing is the evidence, use `--no-redact`.
- **The head is repaired to describe the sanitized body**: `Content-Length` is rewritten, and a body gori had to decompress or de-chunk to read loses its `Content-Encoding` / `Transfer-Encoding` (reported on STDERR).
- **A body gori cannot read is withheld whole**: anything that is not valid UTF-8, and any `multipart/*` (gori does not split its parts yet, so it cannot tell an uploaded file from a form field). The placeholder says how many bytes went and why.
- **A body that does not parse falls back to a conservative text pass**: the profile's own patterns, its field names re-expressed as `"name": "value"` / `name=value` text rules (truncation tolerated), and two built-in shapes that are unambiguous wherever they appear: a JWS/JWE compact serialization and a PEM `PRIVATE KEY` block.
- **A field name is not matched in other syntaxes.** An XML element (`<password>…</password>`), an HTML input's `value`, a GraphQL argument (`password:"…"`) and JSON inside a JSON string or a form value keep their value. Read such a body before you share it, or add a `--pattern` for it to the profile.

Every caveat, and the count, go to STDERR. STDOUT stays the document, so `gori run show 42 --format har --redact > evidence.har` is still a pure HAR.

#### HAR export

A HAR gori writes imports back into gori as the same flow (`gori run import --har`).

- **Bodies are the wire bytes**, de-chunked but not decompressed, base64-encoded when they are not valid UTF-8. The `Content-Encoding` header stays in `headers`, so body and head keep describing the same message.
- **A body capped at the capture limit is marked**: `bodySize` and `content.size` stay the true wire size while the text carries only the captured prefix, and a `comment` on `content`/`postData` says so. The command also reports the count on STDERR.
- **A WebSocket flow exports with its messages**: the real `101` handshake, plus the captured transcript beside it in Chrome DevTools' `_webSocketMessages` field, and `gori run import --har` restores it. Direction, opcode (control frames included), bytes (base64 when not valid UTF-8) and millisecond timestamps survive. The per-frame shape (`FIN`/`RSV`/mask key) has no field in the format, so use `--format json` or `raw` when you need it.
- **Flows with no captured response are skipped**, along with a socket whose transcript is empty. The count and reason go to STDERR, and STDOUT stays a pure HAR document.

### run compare

Line diff of two flows, the headless side of the [Comparer tab](/guide/scanning/).

```bash
gori run compare 41 42 --pane response --changes-only
```

| Option | Description |
| -------- | ------------- |
| `--pane=PANE` | What to diff: `request` or `response` (default) |
| `--changes-only` | Print only added / removed lines, omitting unchanged context |
| `--context=N` | Collapse unchanged runs to `@@ N unchanged lines @@` markers, keeping N lines around each change (mutually exclusive with `--changes-only`). Without the flag nothing is folded; `--context=` alone keeps 3, and a value past the diff's length folds nothing |
| `--raw-lines` | Compare JSON bodies line by line as they are, without the re-indent described below |
| `--format=FMT` | `text` (default) or `json` |
| `--redact [PROFILE]`, `--no-redact`, `--redact-preview` | As on [`show`](#run-show): diff the sanitized bodies. The line count and verdict still describe the captured bytes |

Both sides' `status · size · time` and the A→B delta print above the diff, so a status flip or a size shift is visible before the first line is read. `--format=json` carries the same under `meta`, and a collapsed run becomes `{"kind":"fold","hidden":N}`.

`--changes-only` drops positions, so a 400-line body with one edit comes back as two lines. `--context` keeps the change in place and states how much it skipped.

**One-line JSON bodies are re-indented before the diff**, so one changed field is one changed line and not the whole body:

```text
   "id": 7,
-  "role": "user",
+  "role": "admin",
   "active": true
```

It applies when both bodies are JSON objects or arrays and at least one of them sits on a single line. Only whitespace between tokens changes: duplicate keys, key order, `1` against `1.0` and escape spellings still show. A line on STDERR says it was done, and `--format=json` adds `json_layout` (`reindented`) with `json_layout_note`. The bodies keep their own lines in two more cases, which the same note names: they differ only in whitespace (`whitespace_only`), or the re-indented change would pass the 1500-line limit of a diff (`too_long`). A body too large (4 MiB re-indented) or too deeply nested is compared as it is. `--raw-lines` turns the re-indent off. The Comparer tab and the Repeater's diff do the same, without the switch.

### run diff

The retest report: diff two **projects** at endpoint scale, where [`run compare`](#run-compare) diffs two messages.

```bash
gori run diff --from q1-audit --to q3-retest --format md
```

| Option | Description |
| -------- | ------------- |
| `--from=NAME` | Baseline project, the earlier engagement (name, slug, or short id). Required |
| `--to=NAME` | Newer project (default: the `GORI_PROJECT` or `project switch` project, else the most-recently-active one) |
| `--from-db=PATH` / `--to-db=PATH` | Explicit SQLite files instead of registry projects |
| `-q`, `--query=QL` | Narrow **both** sides with a [QL query](/reference/query-language/) |
| `--lenient` | Don't refuse a query naming an unknown field; search that token as text |
| `--strict` | Refuse a query with a term QL would drop (an invalid value) instead of warning, as MCP `strict:true` does |
| `--in-scope` | Only hosts inside each project's own scope rules |
| `-n`, `--limit=N` | Max endpoint groups to read per side (default 40000) |
| `--verdict=LIST` | List only these verdicts (`added,gone,changed,unchanged,removed`) |
| `--unchanged` | Also list the unchanged endpoints (they are always *counted*) |
| `--no-issues` | Skip the issue retest |
| `--format=FMT` | `text` (default), `json`, or `md` (a section to paste into a retest deliverable) |

**It sends nothing.** This diffs captured traffic on both sides. To confirm that a finding still reproduces, send it from the Repeater.

#### Endpoint identity

Two engagements capture different identifiers, so a diff keyed on literal paths would report every row twice (once removed, once added). Endpoints are keyed by the same folded template the [Sitemap](#run-sitemap) draws: `/users/{uuid}`, `/items/{n}`, `/search` (query variants folded onto their path). The fold runs over the **union** of both sides, so a route that met the fold threshold on one side alone still matches itself on the other.

#### The five verdicts

| Verdict | Meaning |
| --------- | --------- |
| `added` | Captured in B, never captured in A |
| `gone` | Captured in both, and every answer B got was `404`/`410` where A was reachable. The only capture evidence that an endpoint is gone |
| `changed` | Captured in both; at least one of status class, auth, content type, or size moved beyond tolerance |
| `unchanged` | Captured in both, equivalent |
| `removed` | In A, and **B captured no request to it**: a coverage gap, *not* evidence of removal |

A thinner retest visits fewer endpoints, so `removed` is kept apart from `gone`. Every output leads with that caveat, and the counts cover all five verdicts even when `--verdict` narrows the listing.

`changed` is judged by a tolerance band (the same calibration `repeater minimize` and `mine` use) rather than byte equality, so a page whose length wanders between captures reads `unchanged`. Status is compared by **class**: a `200` that became a `201` is not a retest finding, but a `200` that became a `403` is (and is reported on its own `auth` axis).

#### Issue retest

By default the report closes with each of the baseline's still-open issues and what became of the endpoint it was filed against: "still answers the same way, the finding likely still stands", "answers 404/410 now", "was not requested in the newer capture, retest it before closing". No request is sent.

#### Coverage and scope

Both sides' flow count, endpoint count, host count and capture window print above the counts, so you can see when B's coverage is thinner than A's. When the two projects carry different scope rules the report says so, since an endpoint can be absent because that side's proxy was not recording it.

### run intercept

Drive the live intercept queue of a TUI holding the capture lock. Interception is TUI-only. A headless `gori run capture` never holds a message, and every subcommand except `list` refuses when no capturing instance is publishing state. `list` says so on STDERR, or prints `{"available": false, …}` under `--format json`, and exits `0`.

```bash
gori run intercept                              # held items + intercept state
gori run intercept get 3 --format json
gori run intercept forward 3
gori run intercept edit 3 --raw-file edited.txt
gori run intercept direction request
gori run intercept inject 42 --direction in --data '{"role":"admin"}'
```

| Subcommand | Description |
| ------------ | ------------- |
| `list` (default) | Held items plus catch state, direction, and filter |
| `get <item-id>` | Full detail for one held item |
| `forward <item-id>` | Release a held item byte-exact |
| `drop <item-id>` | Drop it. The client gets a canned 502 |
| `edit <item-id>` | Release with edited bytes: `--raw=RAW` or `--raw-file=PATH`. Forwarded verbatim (no `$ENV.KEY` / `$BIND.NAME` expansion), with header lines CRLF-terminated unless `--verbatim` keeps them as written, and `Content-Length` resynced unless `--no-update-content-length` keeps the one you declared (the CL-desync primitive; two `Content-Length` headers are always left as written) |
| `enable` / `disable` | Arm or disarm the live catch |
| `filter <query>` | Set the conditional-intercept query. Pass `""` to clear it |
| `direction <both\|request\|response>` | Which leg(s) the catch holds (default `request`) |
| `inject <flow-id>` | Push one frame into a WebSocket the TUI is still relaying (HTTP/1.1 only): `--direction out\|in` (default `out`, client → server), `--opcode text\|binary\|ping\|pong\|close` (default `text`), and `--data=TEXT` or `--file=PATH` for exact bytes. Sent verbatim, ahead of any held message. A data frame waits up to 5s for a fragmented message on that side to end. Scope-gated against the flow's host (`--allow-unscoped` waives it). See [Injecting a frame](/guide/proxy/#websocket-inject) |

`list` and `get` redact sensitive header values unless `--include-sensitive` is passed. Write subcommands round-trip through the project database and poll for the TUI's ack.

### run repeater

Re-send one captured flow, or manage the Repeater workbench sessions shared with the TUI.

```bash
gori run repeater <flow-id> --target https://staging.example.com --http2 --diff
```

| Option | Description |
| -------- | ------------- |
| `--target=URL` | Send to a different origin; path and query are kept (a path in the URL is not used, and STDERR says so) |
| `--path=TARGET` | Send to a different request-target (path and query, e.g. `/api/v1/items/42?lang=en`) on the same origin. Everything else on the request line, every header and the body are kept byte-exact; the value goes on the line as written |
| `--http2` / `--http3` / `--http1` (`--no-http2`) | Force a protocol; the default follows how the flow was captured, HTTP/3 included. Naming two is refused. `--http3` needs an `https://` target |
| `--sni=HOST` | TLS SNI override |
| `--tls-preset=NAME` | Shape the ClientHello like `chrome`, `firefox`, `safari` or `curl` for this send |
| `--slot=NAME` | Send as this [session slot](#run-session): its header overlay and `$BIND` table |
| `-k`, `--insecure-upstream` | Skip upstream TLS verification |
| `--timeout=SEC` | Per-operation connect + idle timeout |
| `--sse-events=N` · `--sse-time=SEC` | A `text/event-stream` response: stop reading after N events or SEC seconds of streaming (default 100 / 10; `0` turns one off). The events so far are the body, and `bounded` says which limit stopped it. See [Event Streams](/guide/repeater-and-fuzzer/#event-streams) |
| `-H`, `--header=HEADER` | Overwrite/add a request header (repeatable). Repeat the same name to send duplicate lines; an explicit `Content-Length` is honoured verbatim, for CL-mismatch testing |
| `--rm-header=NAME` | Delete every header with this name (repeatable). Removing `Content-Length` suppresses the auto-resync; removing `Host` suppresses the `--target` sync |
| `-X`, `--method=METHOD` | Replace the captured method; the rest of the request line is kept byte-exact |
| `-d`, `--data=DATA` (`--body`) | Request body override; the `Content-Length` is re-framed over it. Repeat to join with `&` |
| `-b`, `--cookie=NAME=VALUE` | Replace the captured `Cookie` header, as curl's `-b`; repeat to join into one. A value with no `=` (a cookie-jar file to curl) is refused, and so is `-b` beside a `-H 'Cookie: …'` |
| `--verbatim` | Send your overrides as typed: no token expansion in `-H`/`-d`/`-b`/`--path`/`-X`, and on HTTP/2 or HTTP/3 no field-name lowercasing. The captured bytes are never expanded either way |
| `--record-history` | Also write the replay to History as a new flow and print its id |
| `--save-as-repeater` | Also save the request and response as a new Repeater session and print its id (`saved_repeater_id` in JSON) |
| `--apply-rules` | Run the project's enabled Match & Replace rules (request side) over the request first, as the live proxy would. Off by default: a direct send is byte-exact. STDERR names each rule that did not apply and why |
| `--keep-request-line` | Send the stored request line as-is; do not rewrite an absolute-form line (`GET http://h/p`) to origin-form |
| `--grpc-field=PATH=VALUE` | gRPC: set or add a field on the flow's unary message for this send, or remove one with `-PATH`, before `-H` applies (repeatable; the spec `repeater send --grpc-field` takes) |
| `--diff` | Diff against the original response. One-line JSON bodies are re-indented first, as in [`compare`](#run-compare) |
| `--raw-lines` | With `--diff`: compare JSON bodies line by line as they are |
| `--allow-unscoped` | Send outside the project scope. Sandbox mode still refuses each send; an exclude rule stops a hand-authored send only with the Sandbox on, as on the proxy |
| `--headers-only` | Print the status line and headers only; the body is replaced by one line naming its size |
| `--max-body=BYTES` | Print at most BYTES of the decoded response body, then a marker naming the full size |
| `--format=FMT` | `text` (default) or `json` |

`--headers-only` and `--max-body` shape what is printed, not what is sent or stored. The body is replaced by `[body omitted by --headers-only: 149504 bytes]`, or cut and followed by `[… truncated by --max-body: showing 2048 of 149504 bytes]`. The size is the decoded body's (de-chunked, decompressed), the one an uncut dump prints. In `--format json` the `body` object keeps `size` as the full decoded size. `--max-body` holds the prefix in `text`/`base64` and adds `shown_size`, with `truncated: true`, and `--headers-only` drops the bytes and adds `omitted: true`. The two flags are refused together. `--headers-only --diff` compares the two heads alone. `--max-body` is refused with `--diff`, which compares the full messages. They take the same shape on `repeater send`, `repeater h2`, [`send`](#run-send) and [`show`](#run-show).

**`repeater list`**: list saved Repeater sessions (`--format text|json`). Each row carries the last send's outcome: the text line shows its status (a code, `error` or `unsent`) and the stored body's size, and the JSON adds `summary` (`GET /`), `last_status` and `last_size` (null when never answered; the stored body's bytes as received, before any decoding) beside `last_error` and `last_duration_us`.

**`repeater show <repeater-id>`**: print a saved session's stored request and its last stored response without sending, the read half of MCP `get_repeater_context{include_content}` for an HTTP session (a WebSocket session's stored frames are not printed). `--format json` prints the `repeater list` fields plus `request` and `response` (null when never answered) in `repeater send --format json`'s shape. `--headers-only` and `--max-body` cap the bodies as above, and `--redact` / `--no-redact` / `--redact-preview` work as on [`show`](#run-show). `Authorization`, `Cookie`, `Set-Cookie` and API-key header and chunked-trailer values read `[REDACTED]` on both sides unless `--include-sensitive` is passed, as `get_repeater_context` prints them (`sensitive_headers_redacted: true` in JSON). A request edited since that response is flagged on STDERR (`request_drifted: true` in JSON).

**`repeater create`**: create a Repeater session:

```bash
gori run repeater create --target https://api.example.com --request-file req.txt --name "login probe"
gori run repeater create --flow 42 --name "clone of 42"
generate-request | gori run repeater create --target https://api.example.com --request-stdin
pbpaste | gori run repeater create --curl - --name "from devtools"
```

The four request sources are mutually exclusive, and naming two is refused.
A request that arrives empty (an empty file, `--request-raw ''`,
or a pipe that produced nothing) is refused.
`--flow` is not one of the four. It doubles as provenance, so it pairs with any one of them.
`--curl` reads one curl command (see [Repeater → Paste cURL](/guide/repeater-and-fuzzer/#repeater))
and supplies `--target` and the protocol (curl's `--http2` or `--http3`) from it unless you pass them.
A target no send could reach (a scheme other than http/https/ws/wss, a port past 65535, a host
with spaces in it) is refused at create, as MCP `create_repeater` refuses it. `--tags` is stored
as MCP stores it (`#idor, x,,#IDOR` becomes `idor x`, and `#` stores nothing), and a blank
`--name` leaves the tab `Untitled`.

`--request-stdin` reads a pipe or a redirect (`--request-stdin < req.http`), and refuses a
terminal. A terminal echoes every byte back (the raw request, `Cookie` and
`Authorization` with it) into the scrollback and into any captured PTY transcript. `^D` also
flushes the pending line without ending the read, so a request with no trailing
newline needs two of them and a PTY-driven harness that sends one waits forever.

The same rule covers every stdin source named by a flag: `issues --notes-stdin`,
and the four that spell stdin `-` (`sequence --tokens -`, `authorize --identities=-`,
`rewriter --response-file=-`, and `-` on any of the `--…-file` flags), plus a *path* that
resolves to a terminal, such as `--request-file /dev/stdin` under a tty. A wordlist path is covered too: `fuzz -w`, `mine --wordlist`
and `discover --wordlist` each refuse `/dev/tty` (and `/dev/stdin` under one) with
`wordlist is a terminal, not a file: …`.

It does **not** cover the stdin sources gori falls back to when no flag was given (`fuzz`,
`mine`, `sequence`, `decoder`, `jwt`, `cookie`, `notes`). There a terminal means "no source was
given", and those commands print their own usage line instead. They report an
unreadable stdin (fd 0 closed by a cron or systemd unit) as a one-line error, not a
backtrace, as the flag sources do. When a pipe has not ended after a second, they say on
STDERR what they are waiting for.

| Option | Description |
| -------- | ------------- |
| `-t`, `--target=URL` | Target URL (required unless cloned from `--flow`) |
| `-f`, `--request-file=FILE` | Read the raw HTTP request from FILE (mutually exclusive with `--request-raw` / `--request-stdin`) |
| `-r`, `--request-raw=RAW` | Verbatim raw HTTP request string (mutually exclusive with `--request-file` / `--request-stdin`) |
| `--request-stdin` | Read the raw HTTP request from stdin, byte-for-byte as `--request-file` reads a file, keeping it out of the argument vector. Needs a pipe or a redirect; a terminal is refused (mutually exclusive with `--request-file` / `--request-raw`) |
| `--curl=PATH` | Build the request from the curl command in PATH (`-` reads stdin). Supplies the target and the protocol (HTTP/2 or HTTP/3) unless given; ignored transport flags are named on stderr |
| `--flow=ID` | Clone request / target / protocol (HTTP/2 or HTTP/3) from a captured flow |
| `--name=NAME`, `--tags=TAGS` | Custom tab name, and free-text tags that become the TUI sub-tab label |
| `--http2` / `--http3` / `--http1` (`--no-http2`) | Pick one protocol; each overrides what `--flow` or `--curl` says (`--http1` downgrades an h2- or h3-captured flow). `--http3` needs an `https://` target |
| `--no-auto-cl`, `--sni=HOST` | Skip auto `Content-Length`, SNI override |
| `--keep-request-line` | With `--flow`: store the request line as captured, absolute-form included |
| `--ws-keep-key` | WebSocket: send the request's own `Sec-WebSocket-Key` so an absent, short, duplicate, or non-base64 key can be tested |
| `--ws-http-only` | WebSocket: store this session as plain HTTP: the upgrade is sent as an ordinary request and the `101` read as a response |
| `--format=FMT` | `text` (default: `Repeater session #7 created successfully.`) or `json`: the new session as `repeater list --format json` prints it (`id`, `tui_index`, `position`, `name`, `target`, `http2`, `http3`, …) plus `websocket`, the stored `ws_messages` count, and `request_line_rewritten` when a `--flow` seed's line was rewritten |

```bash
id=$(gori run repeater create -t https://api.example.com -f req.http --format json | jq .id)
gori run repeater send "$id"
```

**`repeater update <repeater-id>`**: edit a saved session in place, the headless MCP `update_repeater`. The id stays, so the retest steps and links that point at it keep working. A flag left out keeps the stored value. It takes `--target` (refused as on `create`), `-f`/`--request-file`, `-r`/`--request-raw` or `--request-stdin` (one at most, as on `create`), `--name` and `--tags` (`''` clears either), `--http2` / `--http3` / `--http1`, `--sni` (`''` clears it) and `--no-auto-cl` / `--auto-cl`. `--format json` prints the session as `repeater list --format json` does.

```bash
gori run repeater update 7 --target https://staging.example.com --tags "idor auth"
generate-request | gori run repeater update 7 --request-stdin
```

**`repeater send <repeater-id>`**: execute a saved session, HTTP or WebSocket. It has no `--target`, `-X` or `-d`, and its `--diff` compares against the session's last stored response. To re-point or edit one captured flow in a single call and diff against the capture, use `repeater <flow-id> --target …`.

```bash
gori run repeater send 3 --diff
gori run repeater send 5 --message '{"op":"subscribe"}' --idle-ms 5000
```

| Option | Description |
| -------- | ------------- |
| `--diff` | Diff against the session's last stored response. One-line JSON bodies are re-indented first, as in [`compare`](#run-compare) |
| `--raw-lines` | With `--diff`: compare JSON bodies line by line as they are |
| `--verbatim` | Send the stored bytes unchanged: no token expansion (project env vars, session bindings **and** generators; a `$ENV.KEY`, `$BIND.NAME` or `$GEN.UUID` stays literal on the wire), no bare-LF promotion, no `Content-Length` resync, no HTTP/2→1.1 version fix, no h2 field-name lowercasing. Nothing interprets the sigil grammar, so the `$$ENV.KEY` escape is not consumed either. Write `$ENV.KEY`. A stored `§…§` marker also goes out as literal bytes instead of being refused. The active `--slot`'s header overlay still applies. Pass no `--slot` to send the stored headers |
| `--reframe-grpc` | HTTP/2 only: recompute the gRPC 5-byte length prefix over the body actually being sent, for a unary message an edit changed the length of. Off by default, so a prefix that disagrees with its payload (a standard parser test) ships as written |
| `--grpc-field=PATH=VALUE` | gRPC: set or add a field on the session's unary message for this send (repeatable, applied in order). `PATH` is declared names when a `.proto` resolves the rpc (`role=ROLE_ADMIN`, `profile.age=30`) or field numbers (`4.1=30`); an undeclared field the message lacks names its type (`7:varint=1`; `varint`, `i32`, `i64`, `string`, `bytes` as hex, or a `.proto` scalar). `-PATH` alone removes every occurrence of the field (`-profile.role`, `-7`) and refuses one the message lacks. A compressed message is re-compressed and the length prefix recomputed |
| `--message=TEXT` | WebSocket: outbound text message (repeatable; replaces the session's stored messages) |
| `--message-frame=SPEC` | WebSocket: one frame with an explicit shape. Comma-separated `key=value`: `opcode=text\|bin\|cont\|close\|ping\|pong\|<0-15>`, `fin`, `rsv`, `mask`, `mask_key`, `len`, and one of `hex=`/`b64=`/`text=` |
| `--idle-ms=N` | WebSocket: server-silence timeout after the first inbound frame (100-60000, default 3000) |
| `--ws-deflate` | Offer permessage-deflate without context takeover for this scripted send; decode replies for the transcript. Explicit frame shapes stay verbatim. Off by default; see [WebSocket compression](/guide/repeater-and-fuzzer/) |
| `--http` | WebSocket: send the handshake as an ordinary HTTP request for this send only. Selects the engine, not a rewrite |
| `--record-history` | Also write the outbound request + response to History as a captured flow, and print its flow id (on STDERR in text mode; `recorded_flow_id` in `--format json`) (HTTP only; a Repeater send leaves no flow by default) |
| `--path=TARGET` | Send this request-target (path and query) instead of the stored one, for this send only |
| `-H`, `--header=HEADER` · `-b`, `--cookie=NAME=VALUE` | Overwrite/add a header, or replace the `Cookie` header, for this send only (as on `repeater <flow-id>`). The session keeps its own. Expanded with the rest of the request, unless `--verbatim` |
| `--apply-rules` | As on `repeater <flow-id>` |
| `--slot=NAME`, `--tls-preset=NAME` | As on `repeater <flow-id>` |
| `--ws-keep-key`, `-k`, `--timeout`, `--sse-events`, `--sse-time`, `--allow-unscoped`, `--headers-only`, `--max-body`, `--format` | As above (`--headers-only` / `--max-body` are HTTP-only: a WebSocket exchange prints a transcript) |

`--path` sweeps one session's request across endpoints that differ only in path, without a session per path:

```bash
for n in $(seq 1 38); do
  gori run repeater send 1 --path "/api/v1/items/$n" --headers-only
done
```

It edits a copy of the stored request for this send, as `-H` and `-b` do. The session keeps its own request and its last response, so the TUI tab shows the response to the request it holds and the next `--diff` compares against the stored endpoint. `response_saved` is absent from `--format json`, a `path` field names the target that was sent, and the text status line ends with it (`→ 200 in 218.4ms · /api/v1/items/42`). `--record-history` still records the request as it went out, new path included, and `--diff` compares against the session's stored response.

A send that reached the origin exits `0` even when the writes after it fail, so a shell does not resend it. `--format json` says which: `response_saved` (present once a response was written to the session, `false` with `response_save_error` when the project refused the write or the session was deleted mid-send, in which case a later `--diff` would compare against the previous response) and, under `--record-history`, `history_saved` with `history_error` beside a `recorded_flow_id` that is then absent. Text mode prints the same sentence on STDERR.

**`repeater ws <repeater-id>`**: open a persistent HTTP/1.1 WebSocket session on a saved repeater (the `gori run` counterpart of the TUI's **Live session** and MCP's `ws_session_open` / `ws_session_send` / `get_job` / `stop_job`). Each line read from stdin is framed and sent as a TEXT message (or hex-decoded as a BINARY message under `--binary`), and every sent and received frame is printed to stdout as it arrives. EOF on stdin (without `--for`), `--for=DURATION`, or `Ctrl-C` sends a `CLOSE` frame and exits cleanly. On Windows a piped stdin blocks while reading, so server frames print when the next line arrives (a console stdin is fine).

```bash
printf '{"op":"ping"}\n' | gori run repeater ws 5 --engine-io --for 30s
gori run repeater ws 5 --for 30s --format json
```

| Option | Description |
| -------- | ------------- |
| `--auto-reply=MATCH=REPLY` | Auto-reply to an exact inbound TEXT payload with a TEXT frame (repeatable, e.g. `--auto-reply=PING=PONG`) |
| `--engine-io` | Answer Engine.IO / Socket.IO `'2'` heartbeat pings with `'3'` (shorthand for `--auto-reply=2=3`) |
| `--for=DURATION` | Close the session after `DURATION` (`30s`, `5m`, `1h`) even when stdin is still open |
| `--binary` | Read each stdin line as hex-encoded bytes (optional `0x` prefix) and send it as a BINARY (opcode 2) frame |
| `--verbatim`, `--slot=NAME`, `--ws-keep-key`, `--tls-preset=NAME`, `-k`, `--allow-unscoped`, `--format=text\|json` (`--json`) | As on `repeater send`. `--format json` streams one JSON object per frame in MCP `get_job`'s row shape (`seq`, `direction`, `opcode`, `origin`, `type`, `frame`, `payload` / `payload_base64`, `auto_reply`, `close_code`) |

**`repeater move <repeater-id>`**: reorder the workbench strip. `--to N` names the 1-based tab number `repeater list` prints, and `--up` / `--down` step one place. Pass one of the three. Passing both `--to` and a direction is refused, and a `--to` outside `1-<count>` is refused, not clamped. `--format json` reports `from_index` / `to_index` / `moved`.

```bash
gori run repeater move 5 --to 1        # make it the first tab
gori run repeater move 5 --down
```

**`repeater delete <repeater-id> [<repeater-id>…] --yes`**: close one or more saved sessions and renumber the strip. `--yes` is required, and every id is checked before the first delete, so one unknown id refuses the whole call. Each line names the tab number the session *had* (read once, before anything shifts). `--format json` returns `deleted` (with `was_tui_index`), `failed`, and `remaining`. A session that could not be removed leaves a non-zero exit.

**`repeater race <repeater-id> <repeater-id> [<repeater-id>…]`**: fire several saved sessions as one synchronized race, so N distinct requests reach the server in one narrow window (a TOCTOU across different endpoints). Over HTTP/1.1 each request goes on its own connection and the last byte of every one is released together. Over HTTP/2 they share one connection as a single-packet attack, and over HTTP/3 one QUIC connection (`single-packet h3`). Every session must resolve to one origin and share the transport, or the race is refused. `--http2` / `--http3` / `--http1` override the sessions' stored setting. `--max-requests=N` refuses a group larger than N rather than splitting it. `--verbatim`, `--slot=NAME`, `--reframe-grpc`, `--tls-preset=NAME`, `-k`, `--timeout`, `--allow-unscoped` and `--format text|json` behave as on `repeater send`. `--format json` is the object MCP `race_requests` returns: `responded` and `won_2xx` counts, and per member the session `id`, status, size, timing, response `head` and `body` in `repeater send`'s shape. A race is not stored, so this is the only copy of the bodies. `--max-body=BYTES` caps each one. For many copies of *one* request, use `fuzz --race=N`.

```bash
gori run repeater race 3 4 --http2
```

**`repeater timing <idA> <idB>`**: differential timing analysis of exactly two saved sessions, for a difference too small to see in one send. The pair is sent `--count=N` times (1-500, default 30) after `--warmup=N` pairs that are thrown away (default 3; `0` measures from the first pair). Each pair is released together as in `repeater race` (HTTP/2 or HTTP/3 single-packet, HTTP/1.1 last-byte sync), or sent one after the other in alternating order with `--interleaved`. The verdict is read from the response order, not from one latency. It counts how many pairs A arrived after B, under a two-sided sign test. It is `a_slower` or `b_slower` only below p = 0.01, `no_difference` otherwise, and `inconclusive` with fewer than 20 usable pairs (a pair where either side failed is dropped). Each variant's min, quartiles and max print beside it. Both sessions must share one origin and connection shape, and a pair that mixes protocols needs `--http1`, `--http2` or `--http3`. `--verbatim`, `--slot=NAME`, `--reframe-grpc`, `--tls-preset=NAME`, `-k`, `--timeout`, `--allow-unscoped` and `--format text|json` behave as on `repeater send`, and the JSON is the object MCP `timing_requests` returns, with `error` naming what the failed sends failed with. A run with no usable pair exits `1`.

```bash
gori run repeater timing 3 4 --count 100
```

**`repeater minimize <repeater-id>`**: shrink a request to the smallest form that still reproduces the response. `--apply` writes the result back into the session, unless the probes sent a `$BIND` nothing had bound as text: then nothing is saved and the exit code is `1`. `--verbatim` sends the stored bytes as-is, and body params are then not candidates. `--slot=NAME` sends as that [session slot](#run-session). `-k`/`--insecure`, `--allow-unscoped` and `--format` behave as above.

**`repeater h2`**: send a field-native HTTP/2 request from an ordered HPACK field list, so duplicate or misordered pseudo-headers can be scripted.

```bash
gori run repeater h2 --target https://api.example.com --fields fields.json
```

`--fields=FILE` is a JSON file holding either a bare `[[name, value], …]` array or `{"fields": [[name, value], …], "body": "…"}` (`body_base64` for binary). Nothing in the list is normalized. A leading colon, a leading-space value, an uppercase name, or a CR, LF or NUL written as a JSON escape goes out as written. An unknown key, a `body` that is not a string, or both body keys together are refused. The Repeater's **Edit request as an HTTP/2 field list** opens a request in this format. `--target` sets the dial origin, and the `:authority` and `:scheme` fields may disagree with it. `-k`/`--insecure-upstream`, `--timeout=SEC`, `--sse-events`/`--sse-time`, `--allow-unscoped`, `--tls-preset=NAME`, `--headers-only`, `--max-body` and `--format text|json` behave as on `repeater send`.

### run send

Send one request and print the response. It is the headless form of MCP `send_request{url}`, built by the same code. It goes out through the project's upstream proxy, host overrides, scope and Sandbox like every other gori send, and leaves nothing behind unless you pass `--record-history` or `--save-as-repeater`.

```bash
gori run send https://api.example.com/v1/items/42 -H 'Accept: application/json' -b 'sid=abc'
gori run send --url https://api.example.com/v1/items -d '{"name":"x"}' -H 'Content-Type: application/json' --record-history
gori run send --url https://api.example.com --request-file req.http --headers-only
```

`-X`, `-H`, `-d` and `-b` mean what they mean to curl: `-d` is the body (and makes the request a `POST` with a form `Content-Type` unless `-X` or a `-H` says otherwise), and `-b` is a cookie. Before #1383 `-b` was the body here, so a `-b` value with no `=` (an old `-b '{"a":1}'`) is refused with a pointer to `-d`.

| Option | Description |
| -------- | ------------- |
| `--url=URL` (or the URL as the only argument) | Absolute `http://` / `https://` URL. Its path and query become the request-target. With a raw request it only names where to dial. A `user:pass@` in it is sent as Basic `Authorization`, as curl does, unless a `-H` gives one |
| `-X`, `--method=METHOD` | HTTP method (default `GET`, or `POST` when there is a body, as curl) |
| `-H`, `--header=HEADER` | `Name: value`, repeatable, sent in order. `Host` and `Content-Length` are added only when you leave them out. A header that would split into two lines, or a name that is not a token, is refused. Send malformed bytes as a raw request |
| `-d`, `--data=DATA` (`--body`) | Request body, as curl's `-d`. Repeat to join with `&`. Adds `Content-Type: application/x-www-form-urlencoded` unless a `-H` names one. `$ENV.KEY` tokens expand |
| `--body-file=FILE` | Request body read byte-for-byte, never expanded (curl's `--data-binary @FILE`: the same method and `Content-Type` defaults as `-d`) |
| `-b`, `--cookie=NAME=VALUE` | A cookie, as curl's `-b`: repeat to join them into one `Cookie` header (`a=1;b=2`, curl's join). A value with no `=` is refused, and so is `-b` beside a `-H 'Cookie: …'` |
| `-f`, `--request-file=FILE` · `-r`, `--request-raw=RAW` · `--request-stdin` | Send this raw HTTP request instead of building one. Refused beside `-X`/`-H`/`-d`/`-b`/`--body-file`. The head's bare LFs are promoted to CRLF unless `--verbatim` |
| `--verbatim` | No token expansion in `-H`, `-d`, `-b` or a raw request, no bare-LF promotion, no `-X` upper-casing, and on HTTP/2 or HTTP/3 no field-name lowercasing. The URL, which names where to dial, is still expanded |
| `--apply-rules` | Run the project's enabled Match & Replace rules (request side) over the request before sending, as MCP `send_request{apply_rules}` does |
| `--change-method` | Rewrite the request before sending: `GET`/`HEAD` becomes a `POST` with the query as a form body, any other method a `GET` with a form body moved into the query. See [Changing the method or body](#run-send-transform) |
| `--body-as=ENC` | Rewrite the body before sending as `form`, `json`, `multipart` or `xml`, converted before `--change-method` when the request has a body; a bodyless request changes method first, so a `GET` can become a JSON `POST` |
| `--http2` or `--http3` | Send over HTTP/2, or over HTTP/3 (QUIC, `https://` only); the two are refused together |
| `--sni=HOST`, `--tls-preset=NAME`, `-k`, `--timeout=SEC`, `--sse-events`, `--sse-time`, `--slot=NAME`, `--allow-unscoped` | As on `repeater send` |
| `--record-history` | Also write the request and response to History as a flow (`source: repeater`, `source_surface: cli`) and print its id. Off by default, as on `repeater send` |
| `--save-as-repeater` | Also save the request and response as a new Repeater session and print its id (`saved_repeater_id` in JSON) |
| `--headers-only`, `--max-body=BYTES`, `--format=FMT`, `--grpc-field=PATH=VALUE` | As on `repeater send` |
| `-L`, `--location` | Follow a `301`/`302`/`303`/`307`/`308` (curl's `-L`). See [Following redirects](#run-send-redirects) |
| `--max-redirs=N` | With `-L`, follow at most N redirects (default `5`, at most `20`) |

#### Following redirects {#run-send-redirects}

With `-L` each hop is your request with the `Location` as its target. Every header stays as you wrote it and `Host` changes only when the authority does. A `303`, and a `POST` on `301`/`302`, become a `GET` without the body and its `Content-Length`/`Content-Type`/`Transfer-Encoding`/`Content-Encoding`, while `307`/`308` keep the method and body. A hop to another origin goes without `Cookie`, `Authorization`, `Proxy-Authorization`, `X-Amz-Security-Token`, the SNI override when the host changes, and the `--slot` overlay. An `http` → `https` upgrade keeps them only when the `Location` names the host gori dials, not just the one your `Host` header names. That hop must pass the project scope on its own: `--allow-unscoped` covers only the URL you gave. Every hop is also held to the exclude rules, even on your own origin, since the response chose it, not you. A hop the scope, an exclude rule, the Sandbox or the request budget refuses ends the chain with the last real response as the result. So does a `Location` with whitespace or control bytes, one that is not `http`/`https`, or one carrying text gori would expand as a token (`$ENV.X`, `$BIND.X`, `§`), or a relative `Location` that resolves to such text through the path that went out. The exit status still reports your own request. Each hop goes out with your `--http2` or `--http3`, `--tls-preset`, `--timeout` and host overrides, and `--record-history` records each one. STDERR prints one line per hop (`302 → https://example.com/next`, plus what was not carried) and, when the chain stopped early, why. In `--format json` the response fields are the last response's, and `redirects` lists each hop: `status`, `location`, `url` (what the hop requested), `cross_origin`, `dropped_headers`, plus `flow_id`, `withheld_slot`, `response_status` and `error` when they apply. `redirects_stopped` says why the chain ended early. `-L` is refused with `--grpc-field`, `--sse-events`/`--sse-time` and a WebSocket handshake. `--save-as-repeater` saves your request with its own answer, not the last hop's.

The exit status reports the exchange. A `404` or `500` exits `0` (`ok: true` in JSON), so check `status`. Exit `1` (`ok: false`) means there was no response, or gori could not frame or finish reading it.

A request that is a WebSocket handshake goes out as an ordinary request and its `101` is the answer, which the command says on STDERR. A framed exchange needs a session: `repeater create`, then `repeater send`.

#### Changing the method or body {#run-send-transform}

`--change-method` and `--body-as` rewrite the request the other flags (or the raw request) describe, then send it, as the Repeater's **Change request method** and **Convert body to…** do. `--body-as form --change-method` turns a JSON `POST` into a `GET` with the fields in the query. On a request with no body the method changes first, so `--change-method --body-as json` turns a `GET` into a JSON `POST` of its query. A query or form body that moves goes as written, a malformed `%zz` included. A headless send renders no `§…§` markers, so here `§` is an ordinary byte. A conversion reads the body by its `Content-Type`, percent-decodes form values going to JSON, makes a repeated name an array, writes nested JSON as bracket names (`user[name]=x`, `ids[]=1`) and keeps a number's digits as written. It replaces `Content-Type` in place and frames the new body with `Content-Length`, recounted after `$ENV` tokens in it expand. Every other header stays as it was. It is refused with the reason, and nothing is sent, when it cannot convert faithfully. That covers a chunked or compressed body, a body that does not parse as its type, JSON whose top level is not an object, a multipart part whose `Content-Disposition` is more than `form-data` and a plain `name` (a file, `filename*`, a backslash escape, any other parameter), a multipart preamble or epilogue, XML with attributes or mixed content, and a value JSON or XML cannot carry. It also covers a token in a multipart part name, and an escape that would decode into a token (`%24ENV.X`, `\u0024ENV.X`, `&#36;ENV.X`). A body moved into the query is judged as it will go out: it is refused when an expanded value would put whitespace or a line break in the request line, when it holds a raw `#` (the rest would become a fragment), or when it still holds a token the send would expand (`$BIND.X`, `$GEN.X`). XML's root element name is not kept, and a whitespace-only leaf reads as empty. STDERR names what was rewritten (`transformed: …`), as does `transformed` in `--format json`. Both are refused beside `--verbatim`, which sends the request exactly as written.

`--format json` on `send`, `repeater <flow-id>` and `repeater send` carries MCP `send_request`'s error contract beside the raw `head`: a failed send adds `error_kind` (`connect`, `timeout`, `protocol`, `no_response`, `truncated_request`, `budget`, `busy`, `other`), `error_code`, `retryable` and `delivered`, so a script can tell a refused connection from a timeout without matching the `error` sentence. A response adds `reason`, `http_version` and the parsed `headers` (`[{"name","value"}]`, in wire order, with `value_lossy`/`value_base64` for a non-UTF-8 value). `match_replace_applied: true` says `--apply-rules` changed the request, and `bounded` (`events` or `time`) that an event stream was stopped at its `--sse-events` / `--sse-time` limit. None of the three takes `--format raw`, which belongs to [`show`](#run-show). For the response's exact bytes, send with `--record-history` and run `show <flow-id> --format raw` on the flow it prints.

### run fuzz

Sources: `--flow=ID`, `--repeater=ID`, `--request=FILE`, or stdin. Positions: `§…§` markers, `--auto`, `--param=NAME` (`--auto` narrowed to the query, cookie or body parameters named; repeatable), `--mark=TOKEN`, or `--field=SPEC` for a schema-known gRPC field.

| Group | Options |
| ------- | --------- |
| Source | `--flow=ID` (a captured flow), `--repeater=ID` (a saved repeater session; a WebSocket one seeds its handshake **and** its stored frames), `--request=FILE`, or a bare `<flow-id>` / stdin |
| Transport | `--target=URL` (required for `--request`/stdin), `--http2` or `--http3` (default: how the `--flow`/`--repeater` seed was sent), `--sni=HOST`, `--tls-preset=NAME` (one [TLS fingerprint](#per-send-tls-fingerprints) for the whole run), `-k`/`--insecure-upstream` |
| Mode | `--mode=` `sniper` (default), `batteringram`, `pitchfork`, `clusterbomb`. The first two draw from one payload set, the last two from one per marked position, and a position past the last set reuses set 1. A set the mode will never draw from, and a position that reuses set 1, are named before the run starts |
| gRPC fields | `--field=SPEC` (repeatable) sweeps a schema-known field of a unary gRPC request instead of its octets. `SPEC` is a field name, a path into a nested message (`profile.age`), a field number, or `name[i]` for one occurrence of a repeated field; `name¦chain` runs a Decoder chain over the payload before the declared type encodes it. The field must already be present on the captured message (gori replaces an occurrence, never adds one), and payloads for a `bytes` field are read as **hex** (`de ad be ef`). Each payload goes through the field's declaration on its way to bytes (`-3` is a different set of octets as `int32`, `sint32`, `bool` or an enum), every other byte of the message is copied from the capture, and the 5-byte length prefix is recomputed. Needs a descriptor set that resolves the rpc (`gori run grpc schema`). Field positions follow the template's own `§…§` positions in the run's index space, so `--mode` and the payload sets keep their meaning. An undeclared field, one whose wire type the declaration contradicts, and a payload the declared type cannot hold are all refused before the first request |
| Payloads | `-w`/`--wordlist` (a file, the name of a saved list, or `-` for stdin), `--preset=NAME[:FILE]` (built-in: `sqli`, `xss`, `traversal`, `format-string`, `bad-strings`, `command-injection`, `cache-delimiters`), `--payloads=LIST`, `--numbers=FROM-TO[:STEP]`, `--null=N` (alone, it needs no position and sends the request as it stands N times), `--brute=CHARSET:MIN-MAX` |
| Project data | `--payload-from='<QL> <projection>'` (repeatable) is a payload set read from the project's own captured data: `param-names`, `response-names`, `param-values`, `path-segments`, `js-endpoints` or `extracted`. Reads the project, sends nothing, and needs a project you named (`--flow`, `--repeater`, `--project`, `--db` or `GORI_PROJECT`). `--payload-from-sensitive` lets it read credential material (withheld by default; `extracted` needs it), `--payload-from-locations=LIST` adds `headers`/`cookies`, `--payload-from-max-flows=N` (2000, max 20000) and `--payload-from-max-values=N` (10000, max 100000) raise the caps; all of them apply to every `--payload-from`. What each source read goes to stderr. See [Payloads from the Project](/guide/repeater-and-fuzzer/#payloads-from-the-project) |
| Encoding | A payload spliced into a **query-string** or **form-urlencoded body** value is URL-encoded by default; path segments, JSON/raw bodies, headers and cookies stay raw. `--no-encode` sends the query/form ones raw too. Use it for a payload that is *already* a percent-escape (`%00` would go out as `%2500`, so the `%00` / `%c0%af` / `%2e%2e%2f` probes aimed at the origin's own decoder arrive as text). A built-in preset's own lines that are already percent-encoded are the exception: they go out as written. An explicit `--encode` replaces the default and applies to every position. `--prefix` / `--suffix` / `--case` / `--hash` / `--regex-replace` do not replace it, so their output is still encoded for a query/form position |
| Processors | `--prefix`, `--suffix`, `--encode` (`url`\|`urlall`\|`base64`\|`hex`), `--case` (`upper`\|`lower`), `--hash` (`md5`\|`sha1`\|`sha256`), `--regex-replace=/pat/rep/` (the first character is the delimiter, so `#a/b#X#` puts a `/` in the pattern) |
| Rate | `--concurrency` (20), `--rate=RPS`, `--throttle=MS`, `--timeout=SEC`, `--retries=N`, `--max-requests=N` (hard cap: retries and redirect hops count, a request the scope refused does not), `--follow-redirects`, `--no-keep-alive`, `--no-backoff` (a `429`, or a `503` with `Retry-After`, is waited out and re-sent by default while the origin still lets some requests through; this keeps it as the row, for a run that tests the limiter), `--sse-events=N` / `--sse-time=SEC` (an event-stream response stops after 50 events / 5 s by default; `0` turns one off) |
| Macro | `--macro=STEPS` replays saved Repeater sessions (ids from `repeater list`, or a tab's name; comma list, repeatable) **before** a candidate so a rotating CSRF token or nonce is fresh when the candidate resolves its `$BIND.NAME`. `--macro-every=request\|N\|off` (default `request`: a fresh value for every candidate, which runs the sweep one candidate at a time; `N` shares one value among N candidates, up to N at once). `--macro-expect=NAME` (repeatable) fails the macro unless it rebinds that binding. `--macro-on-failure=skip\|stop` (default `skip`: the candidate is not sent, and the run ends after three failures in a row). The steps run as the active `--slot`, are recorded in History as `src:macro`, and are charged to `--max-requests` and held to `--rate`. Needs a project you named. With `--race=N`, `--macro-every` must be at least N. See [Rotating Tokens with a Macro](/guide/repeater-and-fuzzer/#rotating-tokens-with-a-macro) |
| Race | `--race=N` (2-100) releases N requests together. Over HTTP/1.1 it dials N connections, holds each request one byte short, and sends the last bytes at once (last-byte sync). Over HTTP/2 or HTTP/3 the group shares one connection and completes in a single packet. With a marked position and payloads, the sweep goes out N at a time, one group after another, and each row carries its `group`. Without them it is one group of N copies of the request. `--throttle` is the pause between groups, `--stop-on` ends the run after the group that met it, and redirects, `--retries` and the 429 wait do not apply. `--race-warmup=FILE` (HTTP/1.1 only) first sends and reads this raw request on each connection before it holds the race request |
| Framing | `--verbatim` sends the template as written: no token expansion (`$ENV.KEY`, `$BIND.NAME`, `$GEN.*`), no bare-LF promotion, no client hints, no HTTP/2 or HTTP/3 field-name lowercasing (a strict origin resets a stream with an uppercase name), and its `Content-Length` untouched, with no resync after payload substitution and none added to a body that declares none (for CL / CL-TE desync payloads; a body left with no `Content-Length` and no chunked `Transfer-Encoding` is warned about, because an origin reads it as zero-length). `--no-update-content-length` is the `Content-Length` half alone, with tokens still expanded. `--reframe-grpc` recomputes the gRPC 5-byte length prefix after each payload is spliced into a unary message (off by default: a stale prefix is reported, not repaired) |
| WebSocket | A template declaring an `Upgrade: websocket` handshake is swept as a framed exchange. Each payload is one full RFC 6455 session. `--message=TEXT` / `--message-frame=SPEC` author the outbound frames (repeatable, in order; `SPEC` is the `gori run repeater send` grammar: `opcode=`, `fin=`, `rsv=`, `mask=`, `mask_key=`, `len=`, and one of `hex=`\|`b64=`\|`text=`) and replace the frames a `--flow`/`--repeater` seed carried. Mark `§…§` positions in the frames; the handshake is a position space too, and both sweep in one run. `--idle-ms=N` per-session silence timeout (100-60000, default 3000), `--ws-keep-key` sends the template's own `Sec-WebSocket-Key`. `--ws-deflate` offers independent-message compression and matches decoded replies, leaving explicit frame shapes verbatim. `--ws-http-only` sweeps the handshake as an ordinary request instead. Rows carry `ws_close_code` and `ws_frames_in`, because a successful upgrade is `101` on every row. `--race`, `--http2` and `--record-history` are refused on the framed path (all three work under `--ws-http-only`, which is an ordinary HTTP sweep and does record). `--http3` is refused on the framed path too: gori has no WebSocket-over-HTTP/3 client. `--follow-redirects`, `--timeout` and `--ac` are inert and reported once. A WebSocket seed with no outbound frames is swept as plain HTTP |
| Matchers | `--mc`/`--fc` status, `--mg`/`--fg` gRPC status from the `grpc-status` trailer, HTTP/2 or grpc-web's in-body trailer frame (`7`, `>0`, `1-16`), `--ms`/`--fs` size, `--mw`/`--fw` words, `--ml`/`--fl` lines, `--mt`/`--ft` round-trip time in **ms** (`--mt '>=5000'`, the dimension a time-based blind payload moves. A send that times out counts as a match on it), `--mr`/`--fr` body regex, `--mh`/`--fh` a case-insensitive substring of the response HEAD (`--mh 'x-powered-by: php'`; the body regex never sees a header), `--extract=REGEX`, `--extractor=SPEC` a named value per row (repeatable, at most 8; `[LABEL=]kind:selector` as `history --column` takes, response side only, printed `LABEL=⟦value⟧` and as `extracts` in JSON), `--ac` auto-calibrate (drops a response as large as the samples unless its words, headers, cookies, redirect or gRPC status differ; a payload's `<` or `"` echoed unescaped in an HTML, XML or SVG response is kept; the summary counts the rows dropped and kept) |
| Stop | `--stop-after-matches=N` ends the run once the matchers have hit N times (`1` = first hit). `--stop-on=DIM:SPEC` (repeatable) ends it when a separate condition holds. `DIM` is `status`\|`grpc`\|`size`\|`words`\|`lines`\|`time`\|`header`\|`regex`, and `!DIM` negates it (`--stop-on '!regex:Invalid password'` stops when the body no longer carries it). Either way the run ends with the terminal status `condition_met` (not `stopped`), and the CLI exits `0`. In-flight requests finish, as on `^C`. The done line names the result that tripped it, and `fuzz save` records it: `fuzz list` shows `stop:#N`, `fuzz show` says `stopped on result N`, and their JSON carries `stop_index` (null when not recorded). Not usable with `--race` |
| Keep | `--keep=all` (default) \| `interesting`: for `fuzz save`, which result rows the archive stores. `interesting` keeps the matched rows plus the ones carrying an observed fact (an error, a re-send, a truncated capture, the stop row). The run's `sent`/`matched`/`errors` counts stay whole-run and each row keeps its real payload index; `fuzz list`/`show` say `keep:interesting` and how many of how many were kept |
| Session bindings | `--bind-from=FLOW-ID` replays that captured flow first so its response fills the project's `$BIND.NAME` bindings for the rest of the run |
| Session slot | `--slot=NAME` sends as this [session slot](#run-session): its header overlay, and its binding table for `$BIND.NAME`. Applied before `--bind-from` |
| Scope | `--allow-unscoped` sends outside the project scope. Sandbox mode and explicit excludes still refuse each send |
| Output | `--format` (`text`\|`json`\|`jsonl`), `--force`, `--fail-if-no-matches` (exit `3` when nothing matched) |
| Evidence | `--record-history=none\|matched\|all` also writes each sent request + response to History as a flow (default `none`; `matched` records only the rows that matched, `all` every send, capped at 5000). Read them back with `gori run history` / `get_flow` |

#### Permanent fuzz runs

`gori run fuzz …` is ephemeral. Add the `save` verb before the same source/options to store every result permanently, with its complete rendered request, response head and response body, and the request as it went on the wire when that differs (a session slot, a `$NAME`, a new WebSocket key):

```bash
gori run fuzz save 42 --auto --preset sqli
gori run fuzz save --request request.txt --target https://api.example.com --project acme --payloads a,b
```

`fuzz save` answers with the saved run: under `--format jsonl` its last line is `{"run_id":N,"save_status":"done","saved_results":K}` (with `save_error` when the save failed), and under `--format json` the result array sits in an object beside those fields, `{"results":[…],"run_id":N,…}`. Plain `fuzz` output is unchanged.

The summary on STDERR also says what `--ac` dropped and kept, and names the slowest row when it took at least a second longer than the run's median and five times as long: `slowest: #12 25.0s (median 40.0ms), payload …`. `fuzz save` adds the same facts to its JSON answer, only when there is something to say: `calibrated_out`, `raw_echoes_kept`, `calibration_note` and `slowest` (`index`, `duration_us`, `median_us`, `timed_out`, `payloads`).

A file/stdin save needs `--project`, `--db` or `GORI_PROJECT`. It does not fall back to the most recent project. `--record-history` is independent of the save and controls only History flows.

| Command | Description |
| --------- | ------------- |
| `fuzz list` | List saved runs newest-first. `--session=ID` narrows to one TUI Fuzzer session; `--offset`, `--limit` (default 50, max 1000), `--format text\|json` page/format the list |
| `fuzz show RUN_ID` | Show one run's summary and a scalar-only page of result metrics without loading retained BLOBs. Supports `--offset`, `--limit` (default 200, max 5000), `--matched-only`, and `--format text\|json\|jsonl`. Live `--format json` streams one valid array instead of buffering full retained rows |
| `fuzz show RUN_ID --clusters` | Group the run's results by **response shape**: one line per distinct answer (payload echoes, numbers, ids, timestamps and volatile headers normalized away) with its id, result count, status or error class, length/word ranges, matcher hit count and a representative result. `--order rare\|common\|first` (default `rare`, smallest first), `--matched-only` keeps the clusters holding a hit, `--limit`/`--offset` page clusters, and `--format json\|jsonl` emits the same cluster fields as MCP `get_fuzz_run{clusters}`. A run saved before shapes were recorded groups by status/error/words/lines and marks those clusters `≈` (`approximate`) |
| `fuzz show RUN_ID --cluster ID` | Page one cluster's results (an id from `--clusters`) in the ordinary `fuzz show` row formats |
| `fuzz show RUN_ID RESULT_INDEX` | Show one exact result, including retained request/wire/response bytes. Text neutralizes terminal control sequences; JSON emits invalid UTF-8 as base64. Detail supports `text` or `json`; run metadata marks incomplete pre-current snapshots as legacy |
| `fuzz delete RUN_ID --yes` | Delete one terminal run and all of its stored result rows. An active save is refused. `--force-stale` removes a `running`/`saving` row left by a crashed writer, and must never be used while another gori is saving |

### run mine

```bash
gori run mine <flow-id> --locations query,headers --wordlist params.txt
```

| Option | Description |
| -------- | ------------- |
| `--flow`, `--request`, `--target`, `--sni`, `--http2` or `--http3`, `-k` | Request source and transport |
| `--allow-unscoped` | Send even if the target is outside the project scope (Sandbox and explicit excludes still apply) |
| `--locations=LIST` | `query`, `form`, `multipart`, `json`, `headers`, `cookies`. Default: `query`, plus `form` or `json` when the request body is one; `multipart`, `headers` and `cookies` run only when named |
| `--wordlist`, `--bucket=N` | Candidate names (a file, or the name of a saved [wordlist](#run-wordlist)) and bucket size |
| `--values=LIST` | Values each name **not** found with a random one is sent with again, one full pass per value. `@likely` is the value a name suggests, such as `format=json`, and only the names that suggest one are sent. Default: `1,true,@likely`, but none for a method that writes. `none` turns them off. In JSON, a number, `true`, `false` or `null` goes as itself and anything else as a string |
| `--name=NAME` | Test this name first, ahead of the wordlists (repeatable or comma-separated), for example a name `sitemap params` found on another endpoint |
| `--payload-from='<QL> param-names'` / `'<QL> response-names'` | Candidate names read from the project's captured data, tested after `--name` and **before** the built-in list and `--wordlist` (repeatable; needs `--flow`/`--project`/`--db` or `GORI_PROJECT`). `--payload-from-sensitive`, `--payload-from-locations`, `--payload-from-max-flows` and `--payload-from-max-values` apply as on `fuzz` |
| `--concurrency` (10), `--rate`, `--throttle`, `--timeout`, `--retries` (1), `--max-requests=N` | Rate control |
| `--sse-events=N` · `--sse-time=SEC` | An event-stream response stops after N events or SEC seconds (default 50 / 5; `0` turns one off) |
| `--no-keep-alive` | Dial a fresh connection per probe instead of reusing one |
| `--hook=ARGV` | Transform each assembled request through an external command (argv, no shell) before it is sent, for signed / HMAC'd APIs. See [Process hooks](/guide/scripting/#process-hooks) |
| `--macro=STEPS`, `--macro-every`, `--macro-expect`, `--macro-on-failure` | A request-time macro, as on `fuzz`, before **every request** the mine sends (the baseline included). Use it for a rotating CSRF token or nonce, and `--hook` when a command has to compute the value. Needs a project you named. See [Rotating Tokens with a Macro](/guide/repeater-and-fuzzer/#rotating-tokens-with-a-macro) |
| `--bind-from=FLOW-ID` | Replay that captured flow first so its response fills the project's `$BIND.NAME` session bindings for the rest of the run |
| `--slot=NAME` | Send as this [session slot](#run-session): its header overlay, and its binding table for `$BIND.NAME`. Applied before `--bind-from`, so the seed fills the slot the run then sends as |
| `--format` | `text`, `json`, or `jsonl` |

Connections are reused by default, so a mine pays one TCP (and on https one TLS) handshake per worker rather than one per probe. The `connections · N dialed · M reused` line at the end of a run shows whether the target honoured it. Turn it off with `--no-keep-alive` when the target behaves per-connection.

### run sequence

Grade the randomness of a token. **Live**: replay a request and extract the token from each response. **Manual**: analyze a pasted list with `--tokens` (no network). Alias `seq`.

```bash
gori run sequence 42 --cookie SESSIONID --count 500
gori run sequence --tokens tokens.txt          # '-' reads stdin
```

| Option | Description |
| -------- | ------------- |
| `--flow=ID`, `--request=FILE`, stdin | Request source for live replay (or a bare `<flow-id>`) |
| `--tokens=FILE` | Analyze a pasted token list (one per line; `-` = stdin from a pipe or a redirect, a terminal is refused); no network |
| Token location (pick one) | `--token-cookie=NAME` (`--cookie`), `--token-header=NAME` (`--header`), `--regex=RE`, `--position=A:B`, `--jsonpath=EXPR` |
| `--count=N` | Target token count (default 500) |
| `--target`, `--http2` or `--http3`, `--sni`, `-k` | Transport (target required for `--request`/stdin) |
| `--allow-unscoped` | Send even if the target is outside the project scope (Sandbox and explicit excludes still apply) |
| `--concurrency` (1), `--rate`, `--throttle`, `--timeout`, `--retries`, `--max-requests=N` | Rate control (concurrency stays 1 for stateful tokens) |
| `--no-keep-alive` | Dial a fresh connection per sample instead of reusing one |
| `--bind-from=FLOW-ID` | Replay that captured flow first so its response fills the project's `$BIND.NAME` session bindings for the rest of the run |
| `--slot=NAME` | Send as this [session slot](#run-session): its header overlay, and its binding table for `$BIND.NAME`. Applied before `--bind-from`, so the seed fills the slot the run then sends as |
| `--format` | `text`, `json`, `jsonl`, or `markdown` (the report the TUI's Export writes) |

### run authorize

Replay each selected flow under every identity (a header overlay standing in for an admin session, a low-privilege user, an anonymous client) and judge each response against the baseline's. An identity that gets the same response as the baseline is a likely access-control bypass. One that gets a similar response reads `review`, with the number of values that differ. It is the headless equivalent of the [Authorize tab](/guide/authorize/).

```bash
gori run authorize 12 13
gori run authorize --query 'host:acme.test method:GET' --identities identities.json
gori run authorize 12 --param path:2 --owns low-priv=2077
```

| Option | Description |
| -------- | ------------- |
| `<flow-id>…`, `--flow=ID` | Captured flows to replay, in the order given (repeatable) |
| `-q`, `--query=QL` | Also replay every flow matching this QL query, appended after the ids |
| `--lenient` | Don't refuse a query naming an unknown field; search that token as text |
| `--strict` | Refuse a query with a term QL would drop (an invalid value) instead of warning, as MCP `strict:true` does |
| `-n`, `--limit=N` | Max flows `--query` may contribute (default 50). Every row becomes one request *per identity* |
| `--identities=FILE` | Identity set as JSON (`-` = stdin from a pipe or a redirect, a terminal is refused); default: the project's saved set |
| `--param=WHERE`, `--owns NAME=ID` | Ask for [another user's object](/guide/authorize/#another-users-object): where the URL holds the id (`path:N`, a query parameter's name, or `query:NAME`) and each identity's own id (repeatable; the baseline owns the captured one). An identity with no id is not tested. Takes exactly one `GET` flow |
| `--unsafe-methods` (`--unsafe`) | Also replay `POST`/`PUT`/`PATCH`/`DELETE`; each identity re-runs the side effect |
| `--allow-unscoped` | Send even when the target is outside the project scope (sandbox and excludes still apply) |
| `--timeout=SEC`, `-k`/`--insecure-upstream` | Per-request connect + idle timeout; skip upstream TLS verification |
| `--project`, `--db` | Project to read |
| `--format` | `text` (default), `json` (one array at the end), or `jsonl` (streamed) |

Identities come from the project (the TUI Authorize tab's list) unless `--identities` names a file:

```json
[{"name": "anonymous", "remove": ["Cookie", "Authorization"]},
 {"name": "low-priv",  "set": [{"name": "Cookie", "value": "session=…"}]}]
```

`set` upserts headers, `remove` strips them, and the request as captured is the baseline unless an entry carries `"baseline": true`. At least one identity besides the baseline is required.

Flows that cannot be replayed meaningfully are listed on STDERR before anything is sent, each with its reason (`no identity changes them`, `not a safe method to repeat`, `never completed`, `answered by gori`, `outside project scope`, `already queued`, `no flow with that id`). A selection where every flow was skipped is refused. If every send was refused before the socket, the run exits `1` and says so.

### run cache-deception

Check each selected flow for **web cache deception**: replay it as its captured (authenticated) identity to prime any cache, re-request the *same* url with no session, then make an anonymous request with a unique cache-busting query parameter as a control. Matching control content supports a public verdict (`served`) only when the control itself has no cache-hit signal. If the control is also a cache hit, the cache may have ignored the query and the verdict is `review`. Matching anonymous content with a cache hit and different control content is a likely deception (`cached`). The check sends up to three requests per flow. It uses the Authorize engine. The crafted paths that trigger it (`;`, `.css`, `%00`, dot-segments) are the Fuzzer's `cache-delimiters` payload set.

```bash
gori run cache-deception 12
gori run cache-deception --flow 12 --flow 13 --format json
```

| Option | Description |
| -------- | ------------- |
| `<flow-id>…`, `--flow=ID` | Captured flows to check, in the order given (repeatable) |
| `--unsafe-methods` | Also check `POST`/`PUT`/`PATCH`/`DELETE`; the side effect can run up to three times (prime, anonymous, control) |
| `--allow-unscoped` | Send even when the target is outside the project scope (sandbox and excludes still apply) |
| `--timeout=SEC`, `-k`/`--insecure-upstream` | Per-request connect + idle timeout; skip upstream TLS verification |
| `--project`, `--db` | Project to read |
| `--format` | `text` (default), `json` (one array at the end), or `jsonl` (streamed) |

Each flow reports one verdict: `cached` (the deception: anonymous served the authenticated response from a cache and the cache-busted control differed), `served` (no cache-hit evidence or a matching control without cache-hit evidence), `review` (similar but not identical, no decisive control, or a matching control that was itself a cache hit), `protected` (anonymous got a different response), `blocked` (gori refused the send), or `errored`. Each trial includes its own cache signal. The top-level `cache` is the anonymous response. Only safe methods (`GET`/`HEAD`/`OPTIONS`) are checked without `--unsafe-methods`. A flow gori cannot replay is reported on STDERR and the run moves on to the next one. The run exits `1` when no flow could be checked.

### run cache-poisoning

Check each selected flow for **web cache poisoning** through the inputs you name, usually ones `gori run mine` found. Each input is sent with a unique canary under a fresh cache-busting query, then the same buster is requested without the input, then a new buster without it. Two preflights first request fresh busters with no input: if either one is a cache hit, the buster is not part of the cache key, so nothing is injected. The check sends two preflights plus up to four requests per input. It uses the Authorize engine.

```bash
gori run cache-poisoning 12 --header X-Forwarded-Host --param utm_content
gori run cache-poisoning 12 --header 'X-Forwarded-Host: {canary}.example' --format json
```

| Option | Description |
| -------- | ------------- |
| `<flow-id>…`, `--flow=ID` | Captured flows to check, in the order given (repeatable) |
| `--header=NAME[:VALUE]` | Header to test (repeatable). `VALUE` must contain `{canary}` and defaults to it |
| `--param=NAME[=VALUE]` | Query param to test, appended after the buster (repeatable). `VALUE` must contain `{canary}` and defaults to it |
| `--unsafe-methods` | Also check `POST`/`PUT`/`PATCH`/`DELETE`; the side effect runs twice, then up to four times per input |
| `--allow-unscoped` | Send even when the target is outside the project scope (sandbox and excludes still apply) |
| `--timeout=SEC`, `-k`/`--insecure-upstream` | Per-request connect + idle timeout; skip upstream TLS verification |
| `--project`, `--db` | Project to read |
| `--format` | `text` (default), `json` (one array at the end), or `jsonl` (streamed) |

Each input reports one verdict: `poisoned` (the canary was served to the request without the input, and not under a new buster), `reflected` (only the response to the input carried it), `clean` (no response carried it), `review` (the new buster carried it too, the preflight refused the flow, or only the captured session received the entry), `blocked` (gori refused the send), or `errored`. At least one `--header` or `--param` is required. Only safe methods (`GET`/`HEAD`/`OPTIONS`) are checked without `--unsafe-methods`. A param the captured query already carries is replaced in the injecting request. A flow where no input was sent, because a preflight refused it, does not count as checked. An interrupt keeps the inputs already judged and marks the flow `partial`. The run exits `1` when no flow could be checked.

### run session

The project's **session slots**: named identities, each a header overlay plus the extract rules whose bound values belong to it. This is the same list the TUI [Authorize tab](/guide/authorize/)'s identities card edits and MCP's `*_session_slot` tools manage. An Authorize run replays under *every* slot, and a send goes out as the *one* named by `--slot`.

```bash
gori run session                                     # list (values [REDACTED])
gori run session show admin --show-values
gori run session add --name admin --set 'Cookie: session=…' --rule SESSION
gori run session edit admin --clear-set --set 'Cookie: session=new'
gori run session baseline as-captured
gori run session rm admin
gori run session edit admin --refresh 12,14 --refresh-before jwt-exp
gori run session refresh admin
```

| Verb | Options |
| ------ | --------- |
| `list` (default) | `--show-values` (print header values instead of `[REDACTED]`), `--format text\|json` |
| `show <name>` | `--show-values`, `--format text\|json` |
| `add` | `--name`, `--set 'Name: value'` (repeatable), `--remove NAME` (repeatable), `--rule NAME` (repeatable), `--baseline` / `--no-baseline` (clear the flag; runs then compare with the request as captured), `--refresh ID,ID` (the Repeater sessions that re-authenticate the slot, in order), `--refresh-before off\|jwt-exp\|ttl=10m` |
| `from-flow <flow-id>` | `--name` (required), `--baseline`, `--show-values`. Build the overlay from a captured login exchange instead of typing it |
| `from-request <flow-id>` | `--name` (required), `--copy-header NAME` (repeatable; at least one), `--baseline`, `--show-values`. Copy selected headers from a captured request |
| `edit <name>` | The same flags, plus `--clear-set` / `--clear-remove` / `--clear-rules` / `--clear-refresh`. A collection flag REPLACES that whole collection; one you omit is left alone |
| `rm`\|`delete <name>` | Any extract rule it claimed goes back to writing the global binding table |
| `baseline <name>` | Move the Authorize baseline (exactly one slot holds it) |
| `refresh <name>` | Run the slot's refresh steps now. `--allow-unscoped`, `-k`/`--insecure-upstream`, `--format text\|json`; exits `1` when the refresh failed |

All verbs take `--project=NAME` / `--db=PATH`.

A `--set` value goes through the same header parser the TUI form uses. A name must be an RFC 7230 token and a value may not contain CR or LF. A line that fails is refused, and the error names it.

**`from-flow` builds a slot from a captured login.** Point it at the flow that logged in and gori reads that flow's *response* into the overlay: every `Set-Cookie` `name=value` folded into one `Cookie:` header (attributes dropped, and a cookie the response *deletes* skipped), then the response's own `Authorization`, else a top-level `access_token` / `token` / `id_token` string in a JSON body as `Authorization: Bearer <value>`, else the request's own `Authorization`.

```bash
gori run session from-flow 4211 --name admin
gori run repeater 900 --slot admin        # re-send flow 900 as that identity
```

The overlay is literal: the bytes the login returned, saved with the project. It does not re-authenticate by itself. For a token that rotates (a short-lived JWT, a per-request CSRF value), use `gori run rewriter extract` plus `--bind-from FLOW`, which re-mints the value once per run, [refresh steps](#refresh-steps) on the slot, or a Fuzzer or Miner [request-time macro](/guide/repeater-and-fuzzer/#rotating-tokens-with-a-macro) (`--macro`) for a value that changes on every request. The name is checked before the flow is read, so a duplicate is reported as a name clash.

**`from-request` copies named headers from a captured request.** Use it when the credential or CSRF material is already on the request, or when you want a small snapshot instead of every header in a login exchange. Repeat `--copy-header` once per header. At least one is required. `Content-Length`, `Transfer-Encoding` and `Host` are refused, since a slot is applied to messages with a different body and target. The saved values are literal bytes, stdout redacts them as `[REDACTED]` unless `--show-values` is passed, and provenance on STDERR names the copied headers without printing their values. Slots are **not host-scoped**: every send that uses `--slot NAME` receives the slot's headers, so keep each slot limited to its intended identity.

```bash
gori run session from-request 4211 --name admin \
  --copy-header Cookie --copy-header X-CSRF-Token
gori run repeater 900 --slot admin        # send with that header snapshot
```

The snapshot is literal. It does not re-authenticate or refresh a rotating token by itself. For short-lived JWTs, per-request CSRF values, or any credential that must be minted again, use `gori run rewriter extract` with `--bind-from FLOW` so the value is extracted anew for each run, give the slot [refresh steps](#refresh-steps), or give a sweep a [request-time macro](/guide/repeater-and-fuzzer/#rotating-tokens-with-a-macro) (`--macro`) for a value that changes on every request.

<a id="refresh-steps"></a>**Refresh steps re-authenticate a slot.** `--refresh 12,14` names the Repeater sessions (`gori run repeater list`) that log in, in the order they run: typically a CSRF fetch, then the login that carries `$BIND.CSRF`. Each step's response goes through the slot's own extract rules, which rebind the slot. A step resolves the *slot's* `$BIND.NAME` values and carries no slot header overlay, so the login does not send the stale credential it is replacing. Every step is recorded in History with source `refresh` (`src:refresh`), and each refresh writes one event (`list_events`, source `session`) that lists binding names and never a value.

`--refresh-before` makes the refresh run automatically before a send that goes out as the slot (`--slot NAME` on any sending command, and each identity of an Authorize run):

| Policy | Refreshes when |
| --- | --- |
| `off` (default) | Never automatically; only `session refresh` |
| `jwt-exp` | A JWT bound in the slot's table is within 30 s of its `exp` |
| `ttl=10m` | The span has passed since the last successful refresh, or before one since the slot's oldest binding (`s`, `m`, `h`; a bare number is seconds) |

A slot with a policy and nothing bound yet refreshes before its first send. It never retries a request after a `401`. The policy acts before a send and does not read responses, so a login cannot hide an Authorize verdict. A failed automatic refresh lets the send go ahead with the value it has, waits 30 s before trying again, and switches automatic refresh off after 3 consecutive failures until a manual refresh succeeds. Concurrent sends wait for the one refresh in flight. An automatic refresh is gated by the project scope as `gori run` gates any send and never inherits a command's own `--allow-unscoped`. The login host must be in scope. Its steps skip upstream TLS verification when the command was given `-k`, as its sends do.

Deleting a Repeater session that a slot uses as a step keeps the step in place, marked deleted, and a refresh refuses it rather than running whatever session takes that id next. Remove it with `--refresh` or `--clear-refresh`.

Binding values live in memory, per process. `session refresh` rebinds this command's own table, which is gone when it exits, so use it to check that a login sequence works. A `--slot NAME` sweep refreshes in its own process, and the TUI and a running `gori mcp` each keep their own.

**There is no `session activate`.** A `gori run` process sends and exits, so name the identity on the send: `--slot NAME`, on `send`, `repeater`, `repeater send`, `repeater race`, `repeater timing`, `repeater minimize`, `fuzz`, `mine`, `sequence`, `discover` and `retest run`. The run prints `slot: sending as NAME` on STDERR before its first request.

### run probe

```bash
gori run probe --severity high --category cors
gori run probe -a
```

`--severity` is `info`\|`low`\|`medium`\|`high`\|`critical`. `--fail-on=LEVEL` makes the scan exit `3` when an issue it reports is at or above LEVEL (after `--severity`/`--category`/`--in-scope`), so it can gate a CI job. `--category` is `headers`\|`cookies`\|`tech`\|`infoleak`\|`cors`\|`client`\|`active`\|`custom`. `-a`/`--active` includes light-touch active checks, and exits `1` when no active probe got an answer: the project has no scope, the scope names another host, no flow was selected, or the target is down. The report is printed first, and `3` from `--fail-on` wins. `-q`/`--query` filters with QL, `--lenient` accepts a query that names an unknown field instead of refusing it, and `--strict` refuses one with a term QL would drop. `--in-scope` reports only issues on hosts in the project's configured scope (the TUI's `s` lens, opt-in and independent of `--active`/`--allow-unscoped`). Every flow is still scanned.

With `--active`, `--unsafe` also probes unsafe methods (`POST`/`PUT`/`PATCH`/`DELETE`), whose re-sends may mutate server data. `--aggressive` raises the per-rule caps and widens the forbidden-bypass header set (and implies `--unsafe`). It also lets the NoSQL check ask a `PUT`, `PATCH` or `DELETE`, which can change other records. Both stay scope-gated unless you also pass `--allow-unscoped`. `-k`/`--insecure-upstream` skips upstream TLS verification for the active re-sends. `--concurrency=N` sets how many hosts are probed at once, from 1 to 16 (the `probe.concurrency` setting, `4` by default); each host gets one request at a time. Use them only against authorized targets.

A bare `probe` scans and prints. `--persist` also writes what it found into the persisted findings, merged the way the live scanner merges them, so a project nobody opened in the TUI has a triage list. A write that does not commit is reported, and the command exits 1 after the report. The persisted findings behind the TUI's Probe tab are a separate surface:

```bash
gori run probe issues --severity high            # the triage list, with the ids the verbs below take
gori run probe show 12                           # one finding: URLs, evidence, fix and the flows behind it
gori run probe promote 12                        # confirm one into Issues
gori run probe confirm 12 --yes                  # can this smuggling finding hit other users?
gori run probe dismiss --code missing_hsts       # mute in bulk by finding code or --host
gori run probe delete --all --yes
gori run probe rules --kind active               # list scan rules and which are armed
gori run probe rules enable <rule-id>            # ids: `probe rules`, or the Probe rules reference
gori run probe rules update custom_p_1 --regex -p 'debug_token=\w+'
gori run probe mode passive                      # off | passive | active | aggressive
```

| Verb | Options |
| ------ | --------- |
| `issues` | `-a`/`--all` (include dismissed / confirmed / resolved), `--severity`, `--category`, `--host` |
| `show <id>` | One finding with every URL it was seen at, its evidence, how to fix it, and the flow that proved it. `probe 12` on its own is refused with a pointer here; `-q 12` scans flows containing the text |
| `dismiss <id>` | With an id, toggles that finding dismissed ⇄ open; `--code=CODE` / `--host=HOST` dismiss every open finding sharing it. The code is the finding's (the `probe issues` column, such as `missing_hsts`), not its rule id, and must match exactly. A dismiss the project could not write exits `1` and leaves the finding unchanged |
| `promote <id>` | Promote a finding to a human-confirmed Issue. `--format json` (`--json`) prints `{"id","promoted","issue_id"}`, or `{"id","promoted":false,"reason"}` when it was already promoted, the same object as MCP `probe_promote` |
| `confirm <id>` | Check whether a [request smuggling](/guide/scanning/#request-smuggling) finding reaches other users, and save the verdict to it. Without `--yes` it prints what it would send and exits `1`, because a real flaw can hand another user a `404`. `--path=PATH` (default `/`), `--no-save`, `--timeout=SEC` (default 5), `-k`/`--insecure-upstream`, `--allow-unscoped`, `--format=text\|json`. An inconclusive check exits `1` |
| `delete <id>` (`rm`) | Or `--all --yes` |
| `rules [list\|enable\|disable\|add\|update\|delete]` | `list` takes `--kind=passive\|active\|custom`; `enable`/`disable`/`delete` take a `<rule-id>` from that list (the built-ins are in [Probe rules](/reference/probe-rules/)); `add` takes `-t`/`--title` (required), `-p`/`--pattern` (required), `--description`, `--side` (`request`\|`response`, default `response`), `--region` (`whole`\|`header`\|`body`, default `body`), `--regex`, `--exec` (run `--pattern` as a [process hook](/guide/scripting/#process-hooks): exit 0 raises the finding, stdout is the evidence), `-s`/`--severity` (default `info`); `update <custom-rule-id>` edits a project custom rule (`custom_p_N`) in place and takes `add`'s flags plus `--string` (match `--pattern` literally, the `add` default). A flag left out keeps the stored value, `--description ''` clears it, and `--string`/`--regex`/`--exec` are mutually exclusive |
| `mode [off\|passive\|active\|aggressive]` | Print the project's scan mode, or set it |

### run dom

What pages did in the browser while the [DOM hooks](/guide/scanning/#dom) were on. This command reads the project and sends nothing. Turn the hooks on with `gori run capture --dom-hooks` or with `m` in the DOM tab.

```bash
gori run dom                      # writes whose value came from outside the page
gori run dom --all --host app.example.com
gori run dom listeners            # message listeners and how each checks the origin
gori run dom show 12              # one event with its call stack and flows
```

| Command | Description |
| -------- | ------------- |
| `dom` (`events`) | Writes to `innerHTML`, `document.write`, `script.src` and other sinks, last seen first. `--all` adds the writes whose value matched nothing the page received |
| `listeners` | The `message` listeners the pages registered |
| `show <id>` | The value, the call stack, and the ids of the page's and the script's flows. A long value is cut to about 2,000 characters around the part that matched |
| `delete <id>` (`rm`) | Delete one event. It comes back if a hooked page does the same again |
| `clear` | Delete every event and listener of the project (needs `--yes`) |

`events` and `listeners` take `--host=HOST`, `--limit=N` (default 100), and `--format` `text` (default), `json` or `jsonl`. The rest take `text` or `json`. Every command takes `--project` and `--db`. When `redact default` is on, `events`, `listeners` and `show` redact values, messages and URL fragments unless you pass `--include-sensitive`.

### run discover

Spider a target and brute-force unlinked paths. Findings flow into the Sitemap unless `--no-store`. It sends real, unsolicited traffic, so run it only against authorized targets.

```bash
gori run discover --target https://target.example --max-depth 3 --extensions php,json,bak --format jsonl
```

| Option | Description |
| -------- | ------------- |
| `--target=URL` | Seed origin or path subtree to explore (required) |
| `--max-depth=N` | Spider depth from the seed (default 4) |
| `--no-spider` / `--no-bruteforce` | Disable link crawling / directory brute-forcing |
| `--wordlist=PATH` | Extra path wordlist (a file, or the name of a saved [wordlist](#run-wordlist)), merged with the built-in list |
| `--extensions=LIST` | Also probe these extensions (e.g. `php,json,bak`) |
| `-H`, `--header=HEADER` | Custom header on every probe (repeatable) |
| `--containment=MODE` | `same-origin` \| `scope-aware` (default) \| `host+subdomains` |
| `--concurrency` (20), `--rate`, `--throttle`, `--timeout`, `--retries`, `--max-requests=N` | Rate control |
| `--no-keep-alive` | Dial a fresh connection per probe instead of reusing one per origin |
| `--assets` | Also fetch the linked images, fonts, media and archives (default: record their directory, skip the download) |
| `-k`, `--insecure-upstream` | Skip upstream TLS verification |
| `--http2` or `--http3`, `--sni=HOST` | Force HTTP/2 or HTTP/3 (an `http://` URL met while crawling is fetched over HTTP/1.1); TLS SNI override |
| `--bind-from=FLOW-ID` | Replay that captured flow first so its response fills the project's `$BIND.NAME` session bindings for the rest of the run |
| `--slot=NAME` | Send as this [session slot](#run-session): its header overlay, and its binding table for `$BIND.NAME`. Applied before `--bind-from`, so the seed fills the slot the run then sends as |
| `--allow-unscoped` | Run even if the target is outside the project scope. Waives the up-front (Layer 1) check only. Sandbox mode and explicit exclude rules still refuse each send, and the refusal names which one fired |
| `--force` | Bypass the unbounded-run safety gate |
| `--no-store` | Do not write findings into the project |
| `--format` | `text`, `json`, or `jsonl` |

Connections are reused per origin by default, so a brute-force pass pays one TCP (and on https one TLS) handshake per worker rather than one per probe. The `connections · N dialed · M reused` line at the end of a run shows whether the target honoured it. Turn it off with `--no-keep-alive` when the target behaves per-connection.

### run wordlist

The global wordlist catalog: named lists under `$GORI_HOME/wordlists` (`~/.gori/wordlists`), each a plain file. A name is accepted anywhere a wordlist path is (`fuzz -w`, `mine --wordlist`, `discover --wordlist`, `cookie --crack --wordlist`, `jwt --crack --wordlist`) from any working directory. A value with a `/` is a path and is read as given. A bare name is looked up in the current directory first, then in the catalog. Nothing here needs a project, and nothing sends a request. See the [guide](/guide/repeater-and-fuzzer/#wordlist-catalog) for the model.

```bash
gori run sitemap params --host api.example.com --format names | gori run wordlist save api-params.txt
gori run wordlist                       # what you have: names and sizes
gori run mine 42 --wordlist api-params.txt
gori run wordlist show api-params.txt --head 5
gori run wordlist rename api-params.txt api-v2-params.txt
gori run wordlist delete api-v2-params.txt --yes
```

| Verb | Description |
| ------ | ------------- |
| `wordlist` · `list` (`ls`) | Names, sizes and modified times. Never prints a value. `--format text` \| `json` |
| `show <name>` | Path, size and a line count (over at most 32 MiB; `more than N` when the list is longer). `--head=N` also prints the first N lines (at most 1000): values, which may be sensitive |
| `save <name>` (`add`) | Save a list from exactly one source: `--from=FILE` (`-` reads stdin), one or more `--value=V`, a list piped on stdin, or `--payload-from='<QL> <projection>'` with `--project`/`--db` or `GORI_PROJECT` (values read from that project's captured data, with the same `--payload-from-*` policy as `fuzz`; a value with a line break is left out and counted). Bytes are kept as given, so a blank or `#` line stays a line; a `--value` cannot hold a line break. Atomic and owner-only; refuses an existing name unless `--overwrite` |
| `rename <old> <new>` (`mv`) | Rename a list; refuses an existing `<new>` unless `--overwrite` |
| `delete <name>` (`rm`) | Delete a list (`--yes` is the confirmation; there is no prompt). A symlink is removed, never the file it names |

A name is letters and digits of any script, `_`, `.`, `+`, `-` and inner spaces (at most 200 bytes, starting with a letter, digit or `_`, and not ending with `.` or a space). Anything with a path separator is refused. All verbs take `-h`. A mutating verb that is refused exits `1` and says why.

### Session bindings from the command line

A session binding (`$BIND.SESSION` filled from a login response; see [Session bindings](/guide/proxy/#session-bindings)) lives in the memory of the gori process that observed it. It is never written to `settings.json` or to the project database.

`gori run` is one process per invocation, and a sweep is not an extraction source, so a response that echoes an attack payload cannot rebind your session. A headless `fuzz` / `mine` / `sequence` / `discover` whose template names a declared binding has nothing to resolve it with, and the token goes out as literal text (it is not refused).

`--bind-from FLOW-ID` replays one captured flow, the login, through the deliberate-send path. Its response fills the binding table, and the sweep then runs in the same process.

```bash
gori run fuzz 42 --wordlist ids.txt --bind-from 17
# bind-from: flow #17 replayed → bound $BIND.SESS
```

Two `gori mcp` tool calls over one stdio session work the same way.

### run import

Bulk-import flows into the project's History, the CLI counterpart of the TUI's Import overlay (see [Proxy & History → Import](/guide/proxy/#import)). Exactly one source flag is required, and every source reads stdin when its PATH is `-` (`generator | gori run import --urls -`). Stdin must be a pipe or a redirect. It sends no traffic.

```bash
gori run import --postman api.postman_collection.json --db ./assessment.db --format json
```

| Option | Description |
| -------- | ------------- |
| `--har=PATH` | A browser/proxy HAR (HTTP Archive) export. Full request/response flows |
| `--urls=PATH` | A text file of URLs, one per line (`#` comments and blanks ignored) |
| `--oas=PATH` | OpenAPI 3.x or Swagger 2.0 (JSON or YAML); local JSON Pointer refs are resolved, remote refs are reported and not fetched |
| `--postman=PATH` | A Postman Collection v2 export (JSON) |
| `--insomnia=PATH` | An Insomnia v4 export (JSON) |
| `--burp=PATH` | A Burp Suite item export (XML). Request and response, byte-exact |
| `--wsdl=PATH` | A WSDL 1.1 service description (XML). One SOAP request template per operation |
| `--graphql=PATH` | GraphQL introspection JSON (`data.__schema`). One POST template per query/mutation; subscriptions are omitted with a count |
| `--endpoint=URL` | Required endpoint URL for `--graphql`; refused with other sources |
| `--curl=PATH` | curl commands, one flow per request; `-` reads stdin (`pbpaste \| gori run import --curl -`). Ignored transport flags are named on stderr (`notes` in JSON) |
| `--project=NAME` | Project to import into (default: the `GORI_PROJECT` or `project switch` project, else the most recently active one) |
| `--db=PATH` | Explicit SQLite db file to import into (created if absent) |
| `--format` | `text` (default) or `json` |

Import writes flows, so it resolves its target like `discover`: an explicit `--db` is created or reopened, and without one it writes into an existing project and does not create a default.

A malformed entry is skipped and the rest of the file still imports. The result reports both counts (`{"count": 12, "attempted": 12, "skipped": 3}`), and `notes` says which line or entry each skip was and why (the first 20). When the project cannot commit every parsed flow (a busy or unwritable store), `count` is smaller than `attempted`, the text line says how many did not commit, and the command exits `1`. Re-run the import to retry them. Only `--har` and `--burp` carry responses. The rest import request templates that show as `Pending` in History until you send them.

GraphQL example: `gori run import --graphql schema.json --endpoint https://api.example.com/graphql --db ./assessment.db`. Use `--graphql -` to read stdin instead. See the [GraphQL import limits](/guide/proxy/#import) and edit placeholders before replaying.

### run sitemap

```bash
gori run sitemap --in-scope --format paths
```

`-q`/`--query=QL` filters endpoints with the same QL as history (also positional), plus the Sitemap's own `tag:` for path memos ([Where It Applies](/reference/query-language/#where-it-applies)). `-n`/`--limit=N` caps the endpoints scanned (default 10000), `--in-scope` limits to in-scope hosts, and `--hide-static` leaves out images, fonts and audio/video (per flow, like the TUI tree). `--no-group` disables id folding and `--no-fold-query` disables query-string folding (the two are separate axes). `--js-refs` also draws the paths captured JavaScript references and nobody requested (see `sitemap js`; `js_refs` and `unrequested` in JSON, and never in `paths`). `--routes` also draws the pages a client was on that no captured request fetched, as the TUI's [`route` rows](/guide/proxy/#page-routes) do (`route` in JSON, with its `url`, `flow_id`, the newest request sent from the page, and `document`, the path it ran in, when known; never in `paths`). A query about the address filters them too, and one with any other field draws none and says so on stderr. So does an app whose API is on another origin: it needs `gori run capture --dom-hooks`. `--untested` keeps only the endpoints with no flow recorded in History by an active tool (Repeater, Fuzzer, Miner, Sequencer, Authorize, Probe, Retest) and no saved fuzz run, while every endpoint that has one shows `touched_by` (tool → recorded flows or saved fuzz results, per path without its query) in text and JSON. A sweep that was neither recorded nor saved leaves nothing to count. `--format` is `text` (tree), `json`, or `paths`, `--lenient` accepts a query that names an unknown field instead of refusing it, and `--strict` refuses one with a term QL would drop.

The tree has one root per origin (scheme, host and port), so `http://127.0.0.1:19021`, `http://127.0.0.1:19022` and `https://127.0.0.1:8443` are three roots. `paths` prints each endpoint as a full URL (`GET  https://127.0.0.1:8443/only-tls`), with the default port left out. Each `json` host object keeps `host` as the bare host and adds `scheme`, `port` and `origin` (the prefix `paths` prints). A tag belongs to the host, so it shows under every origin of that host.

**`sitemap tag`**: pin a free-text memo onto one path, the same note the TUI's Sitemap shows.

```bash
gori run sitemap tag --host api.example.com --path /v1/users --tag "IDOR candidate"
gori run sitemap tag --host api.example.com --path /v1/users --clear
gori run sitemap tag --list
gori run sitemap tag --list --json   # [{"host","path","tag"}], the same array as MCP list_sitemap_tags
```

**`sitemap params`**: the parameter inventory, the same one the TUI's [Params sub-tab](/guide/proxy/#params) shows. One row per origin (scheme, host and port), method, path, location and name, with the number of flows that carried it, up to `--samples` distinct values (default 5), and `reflected` when a value of four or more bytes appears verbatim in the first 256 KiB of the decoded response body (an observation, not a finding).

```bash
gori run sitemap params --host api.example.com
gori run sitemap params 'method:POST' --location json,form --format json
gori run mine 42 --wordlist <(gori run sitemap params --host api.example.com --format names)
```

`-q`/`--query=QL` (also positional), `--in-scope` and `--hide-static` narrow the flows read, per flow as in `history`. `--host` is an exact host and `--origin=URL` one of its origins (`http://127.0.0.1:19021`; not with `--host`), `--path=PREFIX` a path prefix, and `--location=LIST` picks locations (default all). Standard browser headers are left out unless `--all-headers`. `--max-flows=N` reads the newest N matching flows (default 2000). A note on stderr says when older ones were skipped. Values of cookies, credential headers and credential-named fields such as `password` or `token` print as `[REDACTED]` unless `--include-sensitive`. Redaction goes by name and by JWT / private-key shape only, so a secret under any other name (a presigned `X-Amz-Signature`, a custom `sig=`) prints in the clear, as does one inside a URL path. Text groups rows under their origin (`https://api.example.com`), and `json` rows carry `scheme`, `host` and `port`. `--format` is `text`, `json`, or `names` (one name per line, JSON leaf names, no headers unless `--location` names them), which is a Miner or Fuzzer wordlist. `--lenient` accepts a query that names an unknown field instead of refusing it.

**`sitemap js`**: the endpoints captured JavaScript references, the same ones the TUI's [Sitemap](/guide/proxy/#js-refs) draws as `js` rows. By default it lists only the ones no captured request reached on their own origin, grouped by origin (`http://h:9090` and `https://h` are two groups), each with the flow and line it was read from, the literal, and flags (`comment`, `templated`, `base: referer|guessed`).

```bash
gori run sitemap js --scan
gori run sitemap js --host api.example.com --format json
gori run sitemap js --format urls | httpx -silent
```

`--scan` first reads the captured JavaScript responses and HTML pages no scan has read yet (newest first, `--max-flows` of them, default 500) and stores what they reference. It sends nothing. `-q`/`--query=QL` (also positional) narrows the flows it reads, and `--rescan` reads already-scanned ones again. The listing takes `--host` (exact), `--path=PREFIX`, `--all` (also references traffic already reached), `--all-hosts` (also hosts gori never captured and no scope include names, which are hidden by default), `--no-comments` and `--in-scope`, and `--lenient` accepts a `--scan` query naming an unknown field. `--format` is `text`, `json` or `urls` (one URL per line; templated references, which are not sendable as-is, are left out). The references are deleted with their source flows.

**`sitemap export`**: the captured API as an OpenAPI 3.0.3 document on stdout, the same one `⇧E` on the TUI's [Sitemap](/guide/proxy/#openapi) writes. What was left out and why goes to stderr.

```bash
gori run sitemap export --host api.example.com > api.json
gori run sitemap export --host api.example.com --format openapi-yaml > api.yaml
gori run sitemap export --origin http://127.0.0.1:19021 > one-service.json
gori run sitemap export --in-scope --examples > api.json
```

- **Paths** are templated one path at a time. A numeric, UUID, long-hex or date segment becomes a parameter named after the segment before it, so `/users/123/orders/9f1c2b7d0a4e` becomes `/users/{userId}/orders/{orderId}`. A single captured id is enough, while the tree's display folding waits for many. Endpoints whose templates match merge into one operation. Query-string variants of one path are one operation too.
- **Parameters** (query, header, cookie) are `required` only when every sample of the operation carried them. Standard browser headers are left out, and a repeated query key is an array.
- **Bodies**: request bodies and responses per status carry a schema inferred from every sample. A JSON schema merges types (`integer` and `number` become `number`, and different types become `oneOf`), unions object properties and requires the members every sample had. Forms become object schemas, and other media types a string.
- **Security**: an `Authorization` header becomes an `http` bearer, basic or digest scheme. Another credential header (`X-Api-Key`, `X-Auth-Token`, …) and a session cookie become `apiKey` schemes. Their values are never written.
- **Skipped**: requests gori sent itself (Repeater, Fuzzer, Miner, Discover and the other tools; `--include-gori` keeps them), WebSocket, gRPC, SSE and incomplete flows, and methods OpenAPI has no slot for (CONNECT, WebDAV). Each is counted on stderr.

`-q`/`--query=QL` (also positional), `--in-scope` and `--hide-static` narrow the flows read, per flow as in `history`. `--host` is an exact host, and `--path=PREFIX` is a path prefix. When the flows span several origins, one document lists every origin under `servers` and a path answered by only some of them lists its own. Use `--host` for one API per document. `--max-samples=N` (default 20) caps the flows read per operation, `--max-flows=N` (default 5000) the flows read in all, and `--max-endpoints=N` (default 1000) the operations kept. A note on stderr says when a cap cut the document short.

There are no `example` values unless `--examples`. Examples come from one sample each and pass the redaction profile (`--redact=PROFILE`, by default the project's, else the global one, else `default`). The profile's field and form-key names apply to query parameters too. A name that reads as a credential (`X-Access-Token`, `apiKey`, `userPassword`, `sig`) is a placeholder regardless of the profile, and cookie values always are. A path id gets an example only when it is a short counter or a date under a segment that does not name a secret. A UUID, hex or token-shaped segment never gets one. Token-shaped path segments (a JWT, a long random string) and `;jsessionid=`-style matrix parameters never reach the path key. Output is deterministic. The same flows export to the same bytes, so `diff` between two exports shows how the API changed.

### run oast

Out-of-band listener. `listen` is ad-hoc and store-free by default (register a payload, print it, stream callbacks). `--save` makes it a project session instead. `list` / `resume` / `release` act on those saved sessions, the same rows the TUI's RESUME LISTENER picker shows.

```bash
gori run oast presets                          # list built-in public providers
gori run oast presets --check                  # …and probe each one for reachability
gori run oast listen                           # interactsh, poll until Ctrl-C
gori run oast listen --provider webhook.site --once --json
gori run oast listen --save                    # …and keep it as a project session
```

`presets` lists the public providers, and `presets --check` probes each one over the network and prints the stage it fails at (`dns` / `connect` / `proxy` / `tls-verify` / `tls` / `timeout` / `exchange` / `dial`), so you can tell a custom trust store or a restricted resolver from a provider outage. It exits non-zero only when nothing answered.

```bash
gori run oast presets --check
gori run oast presets --check --format json
```

| Option | Description |
| -------- | ------------- |
| `--check` | Probe each preset over the network and report reachability |
| `--format=FMT` | `text` (default) or `json` |
| `--project=NAME` · `--db=PATH` | With `--check`: probe the way that project dials (its pinned upstream proxy and timeouts) |

A failed `listen` names the same stage. On `tls-verify`, fix this machine's trust store rather than switching provider. Run with `SSL_CERT_FILE=/path/to/ca-bundle.crt` (or `SSL_CERT_DIR=/path/to/certs`) so the private or TLS-inspecting CA is trusted. For gori's own service traffic that bundle is additive (the system store is still loaded), so the public presets keep working. There is no `--ca-file` flag.

`listen` options:

| Option | Description |
| -------- | ------------- |
| `--provider=KIND` | `interactsh` (default) \| `custom-http` \| `webhook.site` \| `BOAST` \| `postbin` |
| `--server=URL` | Provider server / base URL (default: the provider's public preset) |
| `--token=TOK` | Optional provider auth token |
| `--interval=SEC` | Poll interval (default 5) |
| `--once` | Poll once and exit |
| `--save` | Save the registration as a project OAST session (see `oast list`) |
| `--json` | Emit each callback as a JSON line (same shape as MCP) |

`--save` turns an ad-hoc listener into a project one. Every callback is written into the project (so the TUI OAST tab shows the same hits), the registration is kept on exit so `oast resume ID` can pick it up later, and the out-of-band probe rules (`ssrf_oast`, `xxe_oast`, `cmd_injection_oast`, `rfi_oast`, `log4shell_oast`, `java_deserialization_oast`) have a session to mint payloads against. Without one they plan nothing and `gori run probe --active` says so. It takes `--project` / `--db` like the session verbs. `oast release ID` tears it down.

**`oast list` / `resume` / `release`**: the project's saved listening sessions, as opposed to the providers below. A provider is where you listen, and a session is one live registration on it. A registration outlives the process that minted it, so a payload planted yesterday can still be watched.

```bash
gori run oast list                                       # id, provider, payload host, hits, last poll
gori run oast list --format json
gori run oast resume 7                                   # re-arm session #7, stream its callbacks
gori run oast resume 7 --once --json                     # one poll, JSON lines, then exit
gori run oast release 7                                  # deregister it server-side
```

`resume` and `release` take the session **id** (`7`, or the `#7` `list` prints). `resume` re-arms the server-side state so payloads already planted keep resolving, then polls. Every callback is written into the project, so the TUI OAST tab shows the same hits, and `last_poll_at` is stamped like a TUI listener's. Ctrl-C stops polling and keeps the registration. `release` tears the registration down. The stored callbacks are kept either way. Nothing auto-resumes.

| Option | Description |
| -------- | ------------- |
| `--project=NAME` · `--db=PATH` | Which project's sessions (default: the `GORI_PROJECT` or `project switch` project, else the most recently active one) |
| `--format=FMT` | On `list`: `text` (default) or `json` |
| `--interval=SEC` | On `resume`: poll interval (default 5) |
| `--once` | On `resume`: poll once and exit |
| `--json` | On `resume`: emit the payload and each callback as a JSON line |

**`oast providers`**: the saved providers stored with the project, as opposed to the ad-hoc `listen` above. Verbs: `list` (default), `add`, `update`, `enable`, `disable`, `delete` (`rm`).

```bash
gori run oast providers                                  # tokens print as [REDACTED]
gori run oast providers add --name lab --kind custom-http --host https://oast.lab.internal
gori run oast providers enable p_1
```

`enable`, `disable`, `update` and `delete` take the provider **id** (`p_1`, or a bare `1`), not its display name. `add` prints the id it assigned, and `list` shows it. `list` also shows the global providers from `settings.json` as `g_<hex>`. Those are read-only here.

| Option | Description |
| -------- | ------------- |
| `--name=NAME` | Display name. Required on `add` |
| `--kind=KIND` | `interactsh` (default) \| `custom-http` \| `webhook.site` \| `BOAST` \| `postbin` |
| `--host=URL` | Server / base URL (defaults to the kind's public preset) |
| `--token=TOK` | Provider auth token |
| `--enabled` / `--disabled` | Arm or disarm the provider on `add` / `update` |
| `--show-tokens` | On `list`: print tokens instead of `[REDACTED]` |

### run jwt

Decode, verify, re-sign, or generate attack payloads for a JWT. It needs no project and computes locally. The token comes from the `<token>` argument or stdin. An encrypted five-part token (JWE) decodes to its protected header. gori reads `alg`/`enc`/`kid` and does not decrypt the claims.

```bash
gori run jwt eyJhbGci...                        # decode (default)
gori run jwt eyJhbGci... --encode --alg HS256 --secret s3cret
gori run jwt eyJhbGci... --encode --set role=admin --secret s3cret
gori run jwt eyJhbGci... --encode --set-header kid=../../dev/null --secret ''
gori run jwt --encode --payload '{"sub":"admin"}' --secret s3cret   # mint, no token
gori run jwt eyJhbGci... --encode --alg ES256 --key ./private.pem
gori run jwt eyJhbGci... --verify --key ./public.pem
gori run jwt eyJhbGci... --attacks --key ./public.pem
```

| Option | Description |
| -------- | ------------- |
| `--decode` | Decode header / payload / signature (default) |
| `--encode` | Re-sign the token's claims with `--alg` and `--secret` / `--key`. With both `--header` and `--payload` no token is read, and with only one the other half is still taken from the `<token>` argument or STDIN (pass `""` or `</dev/null` to start it from `{}`) |
| `--verify` | Check the token's signature against `--secret` / `--key` (one is required; `--secret ''` checks the empty secret). Prints `verified: yes\|no` and a `reason`, and exits 1 unless it verifies. `--format json` adds a `code` (`signature_mismatch`, `unsigned`, `alg_unsupported`, …) |
| `--crack` | Search an HS256/HS384/HS512 token's secret offline; exits 0 on a hit, 1 on a miss or refusal. JSON: `{found, secret?, tried}`; unsigned/asymmetric/JWE tokens are refused |
| `--secrets=LIST` | `--crack`: comma-separated candidate secrets, tried first |
| `--wordlist=PATH` | `--crack`: newline-delimited file or saved list name; empty lines and spaces are preserved |
| `--attacks` | Generate testing payloads (alg:none, weak-secret, header injection) |
| `--alg=ALG` | Signing alg for `--encode`: `HS256` (default) \| `HS384` \| `HS512` \| `RS256/384/512` \| `PS256/384/512` \| `ES256/384/512` \| `EdDSA` \| `none` |
| `--secret=SECRET` | HMAC secret, for an HS algorithm |
| `--key=PEM` | PEM key for an RS/PS/ES/EdDSA algorithm: inline PEM text or a path to a `.pem` file. `--encode` needs the private key. `--verify` takes a public key, a certificate, or the private key. `--attacks` takes the server's public key and adds the algorithm-confusion payloads. Mutually exclusive with `--secret` |
| `--payload=JSON` | `--encode`: replace the claims wholesale before re-signing (mutually exclusive with `--set`) |
| `--set=CLAIM` | `--encode`: patch one claim before re-signing, as `key=value`, repeatable; the value is JSON if it parses (`true`/`3`), else a string |
| `--header=JSON` | `--encode`: replace the header wholesale (mutually exclusive with `--set-header`); `alg` always comes from `--alg` |
| `--set-header=FIELD` | `--encode`: patch one header field (`kid`, `jku`, `jwk`, …) as `key=value`, repeatable, typed like `--set`; `alg` always comes from `--alg` |
| `--format` | `text` (default) or `json` |

### run saml

Generate variants of a SAML response that a service provider may accept although the user in them was never signed. It needs no project, no key, and computes locally. The response comes from the `<response>` argument or stdin, as the `SAMLResponse` value, its XML, a form body or a whole raw request.

```bash
gori run saml "$RESPONSE"                                             # which variants fit
gori run show 42 --format raw | gori run saml --name-id admin@corp.test --attack forged-first
```

| Attack | What it tests |
| -------- | ------------- |
| `signature-removed` | The signature is only checked when there is one |
| `forged-first` · `forged-last` | An unsigned copy of the assertion beside the signed one |
| `original-in-forged` · `original-in-signature` · `original-in-extensions` | The signed assertion moved where the signature check still finds it, with an unsigned copy in its place |
| `response-in-signature` · `response-in-extensions` | The same for a signature over the whole Response |
| `nameid-comment` | A comment splits the signed NameID, so `admin@corp.test<!---->.evil.test` can read as `admin@corp.test`. It needs an account whose name begins with the target's |

| Option | Description |
| -------- | ------------- |
| `--attack=NAME` | Print this variant as a URL-encoded `SAMLResponse` value for a form body |
| `--name-id=VALUE` | The user to name in the unsigned copy, written as given (default: the original user) |
| `--xml` | With `--attack`: print the XML instead |
| `--format` | `text` (default) or `json` |

The signed bytes are moved, never rewritten. A variant that would change them is listed with the reason. The two `-in-signature` variants hide the original under its own signature, which only a verifier that reads the transform loosely accepts. A signature on the Response is dropped when only the assertion is moved. `--name-id` changes the NameID alone: edit the XML yourself for a server that reads the user from an attribute. The Redirect binding and encrypted assertions are refused. Assertions expire within minutes, so capture a fresh login first.

### run cookie

Decode, verify, brute-force, or forge a signed Flask / Rack / Django session cookie. It needs no project and computes locally. The cookie comes from the `<cookie>` argument or stdin.

```bash
gori run cookie 'eyJ1c2VyIjoi...'                            # decode (default), format auto-detected
gori run cookie 'eyJ1c2VyIjoi...' --crack --wordlist secrets.txt
gori run cookie --forge --type flask --secret s3cret --payload '{"user":"admin"}'
```

| Option | Description |
| -------- | ------------- |
| `--decode` | Parse into payload / timestamp / signature (default) |
| `--verify` | Verify the signature against `--secret` |
| `--crack` | Brute-force the secret over `--secrets` or `--wordlist` |
| `--forge` | Re-sign `--payload` (or a Rack `--value`) with `--secret` |
| `--type=T` | `flask` \| `rack` \| `django` (default: auto-detect) |
| `--secret=S`, `--secrets=LIST`, `--wordlist=PATH` | The signing secret, a comma-separated candidate list, or a newline-delimited file (or the name of a saved [wordlist](#run-wordlist)) |
| `--payload=JSON` | Session JSON to sign (Flask / Django `--forge`) |
| `--value=B64` | Base64 Marshal cookie value (Rack `--forge`, opaque) |
| `--salt=SALT` | Flask / Django signing salt (Flask default `cookie-session`; Django default `django.core.signing`, a Django session cookie uses `django.contrib.sessions.backends.signed_cookies`) |
| `--algorithm=ALG` | Django HMAC algorithm: `sha256` (default) or `sha1`; when unset, `--verify` and `--crack` detect it |
| `--timestamp=UNIX` | Unix second to stamp on `--forge` (default: now) |
| `--format` | `text` (default) or `json` |

### run decoder

Run a [Decoder](/guide/decoder/) chain over a value. Steps are separated by `|`, `>`, or `,`.

A step written `exec:COMMAND` is an [external process hook](/guide/scripting/#process-hooks)
instead of a converter. The running value goes to `COMMAND` on stdin and its stdout becomes the
step's output. It is exec'd with no shell, so the three separators cannot appear in its arguments.

```bash
gori run decoder 'base64-decode | jwt-decode' "$TOKEN"
echo -n secret | gori run decoder 'sha256 | base64'
gori run decoder 'base64-decode > exec:./parse-envelope --json' "$BLOB"
gori run decoder list                           # every converter (name, category, direction)
```

| Option | Description |
| -------- | ------------- |
| `--input=STR` | Value to convert (else the 2nd positional arg, else stdin) |
| `-o`, `--output=MODE` | Render final bytes: `auto` (default) \| `text` \| `base64` \| `hex` |
| `--format` | `text` (default) or `json` (per-step detail) |

### run issues / notes

```bash
gori run issues --format markdown --export report.md
gori run issues --format sarif --export issues.sarif    # upload to GitHub code scanning / a CI dashboard
gori run issues 'sev:>=high' -status:closed               # the Issues tab's / query, positionally or with -q
gori run issues -status:fp --format markdown --export report.md
gori run issues --count status:open
gori run issues show 7
gori run notes --all
```

Write issues from scripts with `create` / `update`:

```bash
gori run issues create --title "Reflected XSS on /search" --cvss 8.8 --host app.example.com --flow 42
gori run issues update 7 --status confirmed --notes "Verified on staging" --severity critical
gori run issues delete 7 --yes

# The notes body can come from a file or a pipe instead of the argument vector
gori run issues create --title "IDOR on /v1/users/{id}" --severity high --notes-file writeup.md
report-generator | gori run issues update 7 --status confirmed --notes-stdin
```

When `issues create` links a flow or Repeater tab, its text output identifies each link and gives a command to freeze the current exchange in the same database. The JSON result uses the same `links` and `evidence` arrays as `issues show --format json`.

`--notes`, `--notes-file` and `--notes-stdin` are mutually exclusive, and the body is read byte-for-byte, multiline UTF-8 and CRLF included. The value of a bound project env var is still masked to `$ENV.NAME` on the way in, as it is for every issue field. A write-up piped in or read from a file stays out of the process listing and the shell history. On `create` it is written with the issue in one transaction. `--notes ''` clears the notes on `update`. A file or a pipe that yields nothing is refused, so a report generator that dies cannot erase a write-up. `--notes-stdin` needs a pipe or a redirect (`--notes-stdin < notes.md`) and refuses a terminal, as `--request-stdin` does.

| Option | Description |
| -------- | ------------- |
| `[query]`, `-q`/`--query` | Filter with the Issues tab's `/` query: `status:` (`open`, `confirmed`, `fp`, `resolved`, `closed` = any non-open), `sev:` with `>=`/`<=`, `cvss:>=7`, `host:`, `title:`. A bare word searches title and host, so it goes through `-q` (a bare first word is read as a subcommand). Applies to every `--format` and `--export`. An unknown field or value is refused; `--lenient` searches an unknown `field:` as text instead, as the TUI bar does |
| `--count` | Print how many issues match (`{"count":N}` under `--format json`) |
| `--format` | `text` (default) \| `json` \| `markdown` \| `sarif`, the same reports the TUI's Export writes |
| `--export=PATH` | Write to `PATH` instead of STDOUT (bytes verbatim; STDOUT is escape-scrubbed) |
| `--include-sensitive` | Emit `Authorization` / `Cookie` / `Set-Cookie` / `Proxy-Authorization` / API-key values in `sarif`'s `webRequest`/`webResponse` headers instead of `[REDACTED]`. Inert in the other formats, which say so on STDERR |
| `create` | `-t`/`--title` (required), `--cvss` (score or vector; auto-derives severity), `-s`/`--severity` (`info`\|`low`\|`medium`\|`high`\|`critical`), `--host` (default: the `--flow`'s host), `--flow=ID`, `-n`/`--notes`, `--notes-file=FILE`, `--notes-stdin` |
| `show <id>` | One issue in full, as its block in the Markdown report (notes, related links, frozen evidence, the filing flow's exchange); `--format json` prints the listing's object, `--format nuclei` a Nuclei template (`--include-sensitive` keeps credential headers and the body values the redaction profile would replace) |
| `update <id>…` | Several ids set `--severity` / `--status` / `--cvss` / `--host` on each in one write; the rest need one id. `-t`/`--title`, `--cvss` (new score/vector; empty to clear), `-s`/`--severity`, `-n`/`--notes` (empty to clear), `--notes-file=FILE`, `--notes-stdin`, `--status` (`open`\|`confirmed`\|`false-positive` or `fp`\|`resolved`), `--host` (empty to clear), `--flow=ID` (the seed flow; empty to clear, and the old seed stays as a removable link) |
| `delete <id>…` (`rm`) | Delete the issues and their evidence links (every id must exist, or nothing is deleted). Requires `-y`/`--yes`. `--json` answers `{"ok":true,"deleted":true,"ids":[…]}`, also for one id. To keep it in the report but mark it closed, use `update <id> --status=resolved` instead |

`--format sarif` writes a [SARIF 2.1.0](https://docs.oasis-open.org/sarif/sarif/v2.1.0/sarif-v2.1.0.html) log, the format GitHub code scanning, DefectDojo and Azure DevOps ingest. Each issue becomes one result. Its severity maps to a SARIF `level` (with `rank` and the rule's `security-severity` preserving the full five-way scale), a `false-positive` or `resolved` triage status becomes a `suppression` so a dismissed finding does not reappear as open, and a linked flow is included as `webRequest`/`webResponse` with real headers and (decoded, 64 KiB-capped) bodies.

`issues show <id> --format nuclei` writes one issue as a [Nuclei](https://docs.projectdiscovery.io/templates/introduction) template, so a CI job or a team without gori can re-run the check. The request is the issue's first retest `variant` step when it has one, with a hand-typed head promoted to CRLF. Its `$ENV` and binding tokens stay as written, and a note names them, unless you pass `--include-sensitive`, which builds it as the retest sends it (a binding with no value is then refused). Otherwise the request is the flow the issue was filed from, as captured. It goes in the `raw:` form as captured, except that the `Host` value and an absolute-form `scheme://authority` become `{{Hostname}}` / `{{RootURL}}` when they name the target (a folded `Host`, or one with trailing whitespace, stays verbatim), and head line breaks are written as LF. An HTTP/2 or HTTP/3 capture's request line says `HTTP/1.1`, since its version token is gori's projection of the frames. A request that is not UTF-8, has a bare CR or LF in its head, or whose head does not end in CRLF CRLF is refused, and so is one with a line Nuclei would read as an annotation (`@Host:`, `@tls-sni:`, `@timeout:`, `@once`), because `@Host:` sends the request to another host. The template always matches the status: the retest's `status:` expectation when the stored response meets it, else the stored response's code. It adds a `word` matcher only for a retest `json:<path>=<value>` value that the stored response meets at that path, of at least 4 characters and not a JSON boolean, null or number, and otherwise says on STDERR and in a comment that it is status-only. Credential headers, and body values and words the project's redaction profile withholds, stay out unless you pass `--include-sensitive`, and a note says when the profile withheld the expected value. gori does not run templates.

Credential header values are masked in that log by default, and the message is marked `gori/sensitiveHeadersRedacted: true` when anything was withheld. This is the same default as `history --format json` and `evidence show`. `--include-sensitive` writes the captured values. A repeated header is combined the way that field allows: list values with `, `, `Cookie` pairs with `; `. `Set-Cookie` never combines, so its fields are joined with a newline and also listed one per field in the message's `gori/setCookie` property.

Notes are readable and writable too. `notes` with no argument lists them (`*` marks the active note). `notes <n>` prints one by index:

```bash
gori run notes                                  # list
gori run notes 2                                # print note 2
gori run notes create --text "SSRF candidate on /fetch"
echo "pasted from a scratchpad" | gori run notes create
gori run notes append 1 "confirmed on staging"
gori run notes update 1 --text "rewritten from scratch"
gori run notes delete 2 --yes
```

| Option | Description |
| -------- | ------------- |
| `list` | `--all` prints every note in full instead of a summary line |
| `<n>` · `--id ID` · `--position N` | Print one note in full: by list position, by stable id, or by list position even where `N` is also another note's id |
| `create` | `--text=TEXT`, or a positional argument, or STDIN |
| `update <n>` (`edit`) · `append <n>` | Replace the note's text, or add to it on a new line (`append`, or `update --append`). The text is `--text`, the words after `<n>`, or STDIN. An empty text is refused. Applied by the note's stable id inside the write, so a peer's edit a moment earlier is appended to rather than overwritten |
| `delete <n>` (`rm`) | Delete the note at index `n`. `-y`/`--yes` is required |

The index is a list position, so `notes delete 2` names a different note once an earlier one is gone. `--json` prints each note's stable `id`, which `notes <n>`, `update`, `append` and `delete` take as `--id ID`; `--position N` names the list position. Under `--json`, a bare `<n>` that is also the id of a note at another position is refused, naming both, so a script that passes an id never reads or changes the note at that position. Without `--json` a bare `<n>` is always the list position, and the reply names the note it changed. `delete` refuses without `-y`/`--yes` (there is no interactive prompt), and the refusal quotes the note's first line, when it has one.

### run notify

`notify` lets a script reach the operator in the TUI, as an agent does with MCP `reply_to_operator`. The summary is one line for the notification ring and Miss Ring's bubble. `--detail` (or `--detail-file`, `-` for STDIN) is the long form the ring opens on `↵`:

```bash
gori run fuzz --flow 42 --auto --preset sqli > hits.txt && gori run notify "fuzz on flow 42 done" --level success --detail-file hits.txt
./nightly-scan.sh 2>&1 | tail -20 | gori run notify "nightly scan finished" --detail-file -
```

| Option | Description |
| -------- | ------------- |
| `--detail=TEXT` / `--detail-file=PATH` | The long form (≤32 KiB); `-` reads STDIN. Mutually exclusive |
| `--level=LEVEL` | `info` (default) \| `success` \| `warn` \| `error`; anything else is refused |
| `--format json` / `--json` | `{ok, id, project, summary, tui}`, where `tui` is `{live, windows}` or `{unknown: true}`, the shape MCP `reply_to_operator` and `get_current_context` use |

The line is written to the project's event feed under the `script` source, so the ring shows it without the `ai` marker an agent's reply carries, and the Activity tab can filter it. It is written whether or not a TUI is open, and `notify` exits `0` either way. The output says whether a window was there to show it. When none was, the next TUI to open on the project sums it up in one note along with any agent replies that also arrived while it was closed.

### run links

The evidence an Issue or Note points at: a captured Flow, a Repeater session, or a Fuzz / Miner run. The Markdown issue export resolves these already. This command lists and edits them.

```bash
gori run links --owner=issue --id=7
gori run links add --owner=issue --id=7 --ref=flow --ref-id=42
gori run links delete --owner=note --id=2 --ref=repeater --ref-id=3
```

| Option | Description |
| -------- | ------------- |
| `--owner=KIND` | Owner kind: `issue` (default) or `note` |
| `--id=N` | Owner issue / note id. Required unless `--note-position` names the note |
| `--issue=N` · `--note=N` | Shorthand for `--owner=issue --id=N` / `--owner=note --id=N`, the spelling `evidence` and `retest` use |
| `--note-position=N` | A note by the 1-based list position `gori run notes` shows, instead of its stable id |
| `--ref=KIND` | Target kind for `add` / `delete`: `flow`, `repeater`, `fuzz`, `miner` |
| `--ref-id=M` | Target id for `add` / `delete` |
| `--format=FMT` | `text` (default) or `json`, on `list` and `add` |

A pointer whose target was pruned stays in the list as `(stale)`. `add` is idempotent, and both ends must exist.

### run evidence

An Issue's frozen evidence: the immutable copy of one exchange, taken from a captured Flow or a Repeater tab at the moment it proved the finding. `links` points at the live source. `evidence` keeps the archived bytes. The Repeater's next send and History retention cannot reach a copy, so freeze once when a response confirms a finding and again after the retest. One snapshot can be linked to several Issues, and removing its last Issue link leaves it orphaned until it is linked again or deleted.

```bash
gori run evidence freeze --issue=7 --ref=repeater --ref-id=3       # copy + the live link
gori run evidence freeze --issue=7 --ref=flow --ref-id=42 --no-link
gori run evidence --issue=7                                        # list: source, time, status, size, SHA-256
gori run evidence                                                  # the whole project archive, orphans included
gori run evidence show 12                                          # the copy, credentials redacted
gori run evidence show 12 --include-sensitive --format=json
gori run evidence link 12 --issue=9                                # add another Issue membership
gori run evidence unlink 12 --issue=7                              # snapshot remains if orphaned
gori run evidence delete 12 --yes
```

| Option | Description |
| -------- | ------------- |
| `--issue=N` | The Issue to link. Required on `freeze`, `link` and `unlink`; on `list` it narrows to one Issue's copies, and omitting it lists the whole project archive (newest first, orphans included) |
| `--ref=KIND` | Source kind for `freeze`: `flow` or `repeater` (a fuzz or miner session has no single exchange) |
| `--ref-id=M` | Source id for `freeze` |
| `--no-link` | `freeze` only copies. By default it also files the live link `links add` would, in the same transaction |
| `--allow-drift` | `freeze` a Repeater tab whose request was edited after its stored response arrived. Refused without it (see below) |
| `--include-sensitive` | `show` prints Authorization / Cookie / Set-Cookie / API-key values verbatim instead of `[REDACTED]`. The SHA-256s cover the stored wire bytes, so verifying them needs this |
| `--format=FMT` | `text` (default) or `json`, on `freeze`, `list` and `show` |

A Repeater tab that has never been sent is refused, and so is a flow whose response has not landed. A Repeater copy pairs the tab's saved request (bindings unexpanded) with the last response the store holds for it (a successful send's), so freeze right after the send that proved the finding.

**Request drift.** A Repeater tab holds one request and one response, and editing the request does not change the response beside it. Send, edit, then freeze, and the copy pairs an edited request with an earlier exchange's response. gori records the SHA-256 of the request each send went out with. `freeze` refuses such a tab by name and tells you to send it again, `--allow-drift` writes the mismatched pair anyway, and the TUI asks before it writes. A response persisted by a gori older than this one has no recorded digest and is treated as unknown, not as drift. A WebSocket copy is the handshake. The frame transcript is not copied. A project's frozen evidence is bounded at 256 MB. Past that, `freeze` refuses until a copy is deleted. `show` decodes bodies and cuts the text form at 64 KB (the stored copy is complete). The JSON form takes the same shape `get_flow` returns.

### run retest

An Issue's retest: the ordered Repeater sends that reproduce the finding, each with a role and at most one assertion, plus the bounded record of what happened the last few times it ran. `links` records what is related and `evidence` keeps the bytes that proved it, but neither can be run. A retest turns "send #4 to log in, then #5 should answer 403" into something CI can execute.

```bash
gori run retest add --issue=7 --repeater=4 --role=setup                        # log in first
gori run retest add --issue=7 --repeater=5 --role=baseline --assert=status:200
gori run retest add --issue=7 --repeater=6 --role=variant  --assert=status:403
gori run retest --issue=7                                                      # the plan, with what each step will send
gori run retest move 9 --to=1                                                  # reorder (ids from --format=json)
gori run retest update 9 --role=control --assert=body:same
gori run retest remove 9                                                       # drop one step (`rm` is accepted)
gori run retest clear --issue=7 --yes                                          # delete every step
gori run retest run --issue=7                                                  # exit 0 only on `pass`
gori run retest runs --issue=7                                                 # the bounded run history
gori run retest show 3                                                         # one run's result table
gori run retest forget 3                                                       # drop one run from the record
```

| Option | Description |
| -------- | ------------- |
| `--issue=N` | The Issue. Required on `steps`, `add`, `clear`, `run` and `runs` |
| `--repeater=M` | `add`: the Repeater session this step sends (ids from `gori run repeater list`) |
| `--role=ROLE` | `setup` \| `baseline` \| `variant` (default) \| `control` \| `cleanup` |
| `--assert=EXPR` | The one expected result (below). Omit it (or pass an empty value on `update`) to record the outcome and assert nothing |
| `--to=POS` | `move`: the new 1-based position, clamped to the list |
| `-y`, `--yes` | `run`: confirm a batch that contains a state-changing method. `clear`: confirm the deletion |
| `--allow-cleanup` | `run`: send the cleanup steps even after gori refused a send |
| `--allow-unscoped` | `run`: send outside the project scope. Sandbox and explicit excludes still apply |
| `--no-record-history` | `run`: do not write each send to History (default: record, since a retest is evidence) |
| `-k`, `--insecure-upstream` | `run`: do not verify the upstream TLS certificate |
| `--slot=NAME` | `run`: send every step as this session slot: its header overlay and its `$BIND.NAME` table |
| `--timeout=SEC` | `run`: per-step connect + idle timeout (default 20) |
| `--limit=N` | `runs`: how many runs to print (default 20, all that is kept) |
| `--format=FMT` | `text` (default) or `json` |

`forget RUN` drops one run summary and its result rows. The steps that produced it stay, and so do the History flows each send recorded. The history is pruned to the newest 20, so use `forget` for a run that should not be on the record (a batch sent at the wrong target, or under a scope since fixed).

Assertions, one per step:

| Expression | Passes when |
| -------- | ------------- |
| `status:200` | The response status is exactly 200 |
| `status:2xx` | The status is in that class |
| `status:200-299` | The status is in that inclusive range |
| `json:data.user.id` | The JSON field exists (a field whose value is `null` counts) |
| `json:data.role=admin` | The JSON field equals the literal. The literal is untyped text, so `n=3` matches the number `3` and the string `"3"` |
| `json-absent:data.token` | The JSON field is not there |
| `body:same` | The decoded body is identical to the last `baseline` step's |
| `body:diff` | It differs from it |

A JSON path is the same one `sequence --jsonpath` takes: dotted (`data.items.0.id`) or bracketed (`$.data.items[0]["id"]`). A path gori cannot read (a wildcard, a filter, `..`, an unclosed bracket) is refused when the step is added, so a `json-absent:` cannot pass on a path gori could not read. A readable path to a field that is not there is an ordinary absence.

A step sends whatever its Repeater tab holds when the run happens, so a retest tracks a request as it is fixed, while `gori run evidence` freezes one as it was. Each send goes out under the project's scope and Sandbox gates and is recorded in History as `src:retest` with the issue and step on the row, so a result row still opens the response it reported after the tab has changed. The tab's own stored response is never overwritten.

A `setup` step that fails halts the measurement steps, but cleanup still runs. Once gori refuses a send (scope, Sandbox, an exclude rule), the rest of the run is skipped, cleanup included, unless `--allow-cleanup` is given. Every skipped step still gets a row saying why, so a partial run cannot read as a pass. A `body:` assertion is `inconclusive`, not a pass, when there is no baseline behind it, or when the last `baseline` step missed its own expected result.

The verdict is `pass` only when every step ran and every assertion was decided. `blocked` outranks `fail`, since a run gori refused to finish reflects the scope configuration, not the target. `run` exits `0` on `pass` and `1` otherwise. The newest 20 runs per Issue are kept.

### run steps

A flow of several requests, and the same flow with one step skipped, repeated, moved or sent as another user. It is the headless twin of the [Steps tab](/guide/steps/).

```bash
gori run steps create checkout --repeaters=3,4,5,6,7   # or --flows=11,14,15,17,20
gori run steps show 1                                  # steps, variants, and what the last run found
gori run steps vary 1 --skip-each                      # one variant per step that leaves it out
gori run steps vary 1 --repeat=3:3 --name="coupon ×3"
gori run steps vary 1 --as=5:bob
gori run steps run 1                                   # says what it would send, and stops
gori run steps run 1 --yes
gori run steps issue 1 --variant=2 --step=5 --severity=high
gori run steps update 1 --move=4:2                     # step 4 goes to position 2
gori run steps delete 1                                # its Repeater sessions and History flows stay
```

| Option | Description |
| -------- | ------------- |
| `--repeaters=IDS` · `--flows=IDS` | `create`: the steps, in order. A flow becomes a new Repeater session |
| `--skip=STEP` · `--repeat=STEP:TIMES` · `--move=STEP:POSITION` · `--as=STEP:SLOT` | `vary`: what the variant changes. Give several to change several things at once |
| `--skip-each` | `vary`: one variant per step, each leaving that step out |
| `--name=NAME` | `vary`: the variant's name. `update`: the scenario's |
| `--delete=ID` | `vary`: delete a variant. `runs`: delete one run's results |
| `--add=IDS` · `--remove=STEP` · `--move=STEP:POSITION` | `update`: append Repeater sessions, remove a step, move a step |
| `-y`, `--yes` | `run`: send it. Without it, `run` says how many requests it would send and exits `1` |
| `--variants=IDS` | `run`: only these variants. The normal flow always goes |
| `--keep-going` | `run`: send the variants even when the normal flow gets a 4xx or 5xx |
| `--slot=NAME` | `run`: send the flow as this session slot. A variant's own slot still wins for its step |
| `--allow-unscoped` | `run`: send outside the project scope. Sandbox and explicit excludes still apply |
| `-k`, `--insecure-upstream` | `run`: do not verify the upstream TLS certificate |
| `--timeout=SEC` | `run`: per-step connect + idle timeout |
| `--run=N` | `show`: one run instead of the newest |
| `--variant=V` · `--step=N` | `issue`: the variant and step whose answer to file. The issue has no retest when one could not send the same requests |
| `--expect=EXPR` | `issue`: what a fixed server answers there, in the form `retest add --assert` takes |
| `--title=TEXT` · `--severity=LEVEL` | `issue`: its title and severity (default `info`) |
| `--include-sensitive` | `show`, `run`: print changed values as recorded, even when a redaction profile is on by default |
| `--format=FMT` | `text` (default) or `json` |

`run` sends the normal flow twice, then each variant, one request at a time. What differs between the two normal runs is left out of every comparison. A difference is a lead and not a failure, so `run` exits `0` when everything it planned was sent and compared, and `1` when something was not. Each send is recorded in History as `src:steps`. The newest 20 runs of a scenario are kept.

### run rewriter

Manage Match & Replace rules from scripts. The same rules the [Rewriter tab](/guide/proxy/) edits, applied to live proxy traffic:

```bash
gori run rewriter                                       # list rules in apply order
gori run rewriter add --op set_header --target request \
  --find X-Forwarded-For --value 127.0.0.1 --host '*.example.com'
gori run rewriter add --op replace --target response --part body \
  --match regex --find 'secret=(\w+)' --value 'secret=[redacted]'
gori run rewriter add --op remove_header --target response \
  --find Content-Security-Policy --scope global          # applies in EVERY project
gori run rewriter preview --op replace --part body --find password --value hunter2
gori run rewriter add --op short_circuit --map-dir ./tampered \
  --strip-prefix /static/ --fallthrough                 # missing files reach the origin
gori run rewriter add --op short_circuit --find /api/pay --fault reset
gori run rewriter add --op short_circuit --from-flow 42  # a captured response as the stub
gori run rewriter disable 3
gori run rewriter disable 2 --scope global               # off in THIS project only
gori run rewriter disable 2 --scope global --everywhere  # off by default, everywhere
gori run rewriter rm 3
```

| Option | Description |
| -------- | ------------- |
| `--op=OP` | `replace` (default), `add_header`, `set_header`, `remove_header`, `short_circuit`, `pipe`, `json_set`, `json_remove` |
| `--side=SIDE` (`--target`) | `request` (default) or `response` |
| `--part=PART` | `head` (default; `body` for the json ops), `body`, or `ws` (a WebSocket message). Only meaningful for `replace`, `pipe` and the json ops, which refuse `head` |
| `--match=MODE` | `literal` (default) or `regex`, for `replace`, `pipe` and `short_circuit`. Regex replacements take `$1`, `$2`; `$$` is a literal `$` |
| `--response-file=PATH` | `short_circuit`: read the canned response from PATH (`-` = stdin from a pipe or a redirect, a terminal is refused) |
| `--body-file=PATH` | `short_circuit`: serve PATH as the response body, re-read whenever it changes |
| `--map-dir=DIR` | `short_circuit`: serve the file the request path names from DIR (Map Local). `--value` becomes an optional head template |
| `--strip-prefix=PATH` | With `--map-dir`: the URL prefix removed before the path is joined under DIR (`/static/`). Without `--find`, the rule matches this prefix on the request line |
| `--fallthrough` | With `--map-dir`: a request whose file is missing goes to the origin instead of a `502` |
| `--fault=KIND` | `short_circuit`: answer with no response: `close`, `reset` or `hang` |
| `--hang=MS` | With `--fault=hang`: how long to hold before closing (default 30000) |
| `--delay=MS` | `short_circuit`: wait before answering (max 120000) |
| `--from-flow=ID` | `short_circuit`: copy flow ID's captured response into the rule. `--find`, `--host` and `--value` override what it drafts |
| `-f`, `--find=FIND` | Required, except with `--from-flow` or `--map-dir --strip-prefix`. The literal, pattern, header name, or (json ops) JSON path such as `$.user.role` to act on |
| `-v`, `--value=VALUE` | Replacement text, header value, the new value as JSON text for `json_set` (`'"admin"'`, `true`), or (with `--op=pipe`) the COMMAND to run. See [Process hooks](/guide/scripting/#process-hooks) |
| `--host=GLOB` | Limit the rule to a host and its subdomains (`example.com` also matches `api.example.com`, but not `xexample.com`). `*` is the wildcard. A port, scheme or path is refused, since the rule matches the host on every port. Omit to apply everywhere |
| `--name=NAME` | Label shown in the rule list |
| `--disabled` | Create the rule without arming it |
| `--scope=SCOPE` | `project` (default) or `global`. A global rule lives in `settings.json` and applies in every project. On the bare listing: show only that store's rules (default: both) |
| `--everywhere` | On `enable`/`disable` of a global rule: change the rule's own default instead of this project's override |

A request-head rule matches the origin-form request line the proxy forwards (`GET /path`), never the absolute form (`GET http://host/path`) History stores for a plain-HTTP proxy flow, so write `--find 'GET /path'`.

`preview` takes the same rule flags and reports how many stored flows the rule would have changed, without writing it. Its `--format json` carries `skipped`, the flows a JSON rule left out because their body was too large to preview, and `scan_capped`, true only when older flows than the 500 it read exist. `rm` (`delete`), `enable` and `disable` take a rule id from the list, plus `--scope`, since the two stores number their rules independently. The list prints the scope as a `G`/`P` prefix (`G*` = this project overrides that global rule's default) and shows global rules first, the order the proxy applies them in. See [Global and project rules](/guide/proxy/#global-and-project-rules).

**`rewriter update <id>`**: edit a rule in place, keeping its id and its place in the apply order. It takes the rule flags above, plus `--enabled` / `--disabled`. A flag left out keeps the stored value. `--name ''`, `--host ''` and `--value ''` clear theirs. The id may be spelled as the list prints it (`P#1`, `G#2`), which names its store. A `--scope` that disagrees is refused. On a global rule, `--enabled` / `--disabled` set this project's override. For a `short_circuit` rule, `--respond=inline|file|dir|fault` picks how it answers (when left out, the kind is kept or follows the flags given), `--body-file ''` returns it to an inline body, and `--no-fallthrough` turns `--fallthrough` off again.

```bash
gori run rewriter update 1 --value 'secret=[hidden]'     # only the replacement changes
gori run rewriter update 2 --no-fallthrough              # a missing file is answered 502 again
gori run rewriter update G#1 --disabled                  # off in THIS project only
```

Body rules re-sync `Content-Length` and de-chunk as needed, on HTTP/1.1 and HTTP/2 alike. See [Proxy & History](/guide/proxy/) for the interactive editor.

**`rewriter preset`**: install a [response-modification preset](/guide/proxy/#rewriter-presets), a named starting point that writes ordinary Match & Replace rules. Verbs: `list` and `add <name>`.

```bash
gori run rewriter preset list
gori run rewriter preset add unhide-hidden-fields
gori run rewriter preset add remove-csp --scope global --disabled
```

Names are `unhide-hidden-fields`, `enable-disabled-fields`, `remove-length-limits`, `strip-validation`, `remove-csp`, `remove-security-headers` and `disable-sri`. `add` takes `--scope=project|global`, `--disabled` (install without arming, to review them first) and `--format json`, which prints MCP `create_rule_from_preset`'s object, including the new rules' `ids`. The rules it writes go through the same path `rewriter add` does, so they are listed, editable and deletable afterwards. Installing the same preset twice adds its rules twice.

**`rewriter extract`**: the rules that declare [session bindings](/guide/proxy/#session-bindings): which response a `$BIND.NAME` is read from, and where in it. Verbs: `list` (default), `add`, `update`, `rm` (`delete`), `enable`, `disable`.

```bash
gori run rewriter extract add --name SESS --kind cookie --selector session --host '*.example.com'
gori run rewriter extract add --name CSRF --kind regex --selector 'name="csrf" value="([^"]+)"'
```

| Option | Description |
| -------- | ------------- |
| `--name=NAME` | Binding name, without the `$`. Required |
| `--kind=KIND` | `cookie` (default), `header`, `regex`, `position`, `jsonpath` |
| `--selector=SEL` | Cookie / header name, regex, or JSON path |
| `--range=A:B` | `position` only: a half-open byte range of the decoded body |
| `--when=FILTER` | Which messages to read, in intercept-filter syntax (`''` = any) |
| `--host=GLOB` | Limit to a host glob (`''` = all) |
| `--disabled` | Create the rule without arming it |

**`rewriter extract update <id>`** takes the same flags, plus `--enabled` / `--disabled`. A flag left out keeps the stored value. `--when ''`, `--host ''` and `--range ''` clear theirs. Renaming a rule drops the value bound to its old name.

```bash
gori run rewriter extract update 1 --name SID --host ''
```

**`rewriter bindings`**: list the names those rules declare (`--format text|json`). Values are not shown here. A binding's value lives in the memory of the running gori and is never written anywhere. The Rewriter tab's `bindings` sub-tab shows the live table. For a headless sweep, `--bind-from` fills the values in-process. See [Session bindings from the command line](#session-bindings-from-the-command-line).

### run grpc

The gRPC [`.proto` lens](/guide/proxy/#proto-schema) from the command line: what schema this project renders captured gRPC through, and where each piece came from.

```bash
gori run grpc                                  # what is loaded (schema is the default verb)
gori run grpc schema --format json
gori run grpc reflect https://api.test:443     # ACTIVE: ask the target for its descriptors
gori run grpc forget https://api.test:443      # drop one cached target (`rm` is accepted)
gori run grpc forget --all
```

`schema` and `forget` touch nothing outside the project database. `reflect` sends requests. It asks the target's `grpc.reflection.v1` service (falling back to `v1alpha`, still what most deployed servers expose) for the services, then the file declaring each one, then their imports until the graph closes, and caches the result in the project. It goes through the same scope gate every other active `gori run` command does, so an out-of-scope target is refused before the dialer. When a server answers neither reflection version, the command says so. Nothing is re-fetched automatically.

| Option | Description |
| -------- | ------------- |
| `--format=FMT` | `text` (default) or `json`, on `schema` and `reflect` |
| `--allow-unscoped` | `reflect`: send even though the target is outside the project scope |
| `-k`, `--insecure-upstream` | `reflect`: do not verify the target's TLS certificate |
| `--timeout=SECONDS` | `reflect`: per-operation timeout (default: the project's io timeout) |
| `--all` | `forget`: drop every cached reflection target |

A descriptor-set **file** (Project settings → Proto schema) is not unloaded by `forget`. Clear the path in the project's settings instead. Where a file and a reflection fetch disagree about a declaration, the count is reported as `redefined` and the reflected declaration wins.

### run graphql

A GraphQL endpoint's schema as compact SDL, the headless MCP `graphql_schema`: the root operations with their arguments and return types, then every type reachable from them (builtins omitted).

```bash
gori run graphql schema 42                            # flow 42's response is an introspection result
gori run graphql schema 42 --send                     # ACTIVE: re-send its request as the introspection query
gori run graphql schema 42 --filter user --format json
```

Without `--send` nothing is sent, so the flow's response must already be an introspection result (`data.__schema`). One that is not is refused with a pointer to `--send`, and so is a response cut at the capture cap. A server with introspection off answers with `errors`, and the refusal names its message. `--send` re-sends the flow's request rewritten into the introspection query, keeping the flow's headers, through the project's scope gate, as `repeater send` does. An answer that is not a schema is refused, with `--legacy` suggested for an older server.

| Option | Description |
| -------- | ------------- |
| `--send` | Re-send the flow's request as an introspection query (ACTIVE, scope-gated) |
| `--legacy` | With `--send`: the query without `subscriptionType` and directives, for an older server |
| `--filter=TEXT` | Only root fields, and types, whose name (or one of whose field names) contains TEXT, case-insensitively |
| `--max-bytes=N` | Cap on the SDL text (default 65536); the cut is by line and reported on STDERR (`truncated` in JSON) |
| `--allow-unscoped`, `-k`/`--insecure-upstream`, `--timeout=SECONDS` | With `--send` only, as on `repeater send`. Without `--send` they are refused |
| `--format=FMT` | `text` (default: the SDL on STDOUT, `N of M type(s)` on STDERR) or `json`: MCP `graphql_schema`'s object (`flow_id`, `source` `captured`\|`sent`, `status` when sent, `query_type`, `mutation_type`, `subscription_type`, `types_total`, `types_shown`, `truncated`, `sdl`) |

### run colormarker

Manage **Colormarker** rules: which captured History rows get coloured, and how. A colour rule only changes the display and never modifies traffic.

```bash
gori run colormarker                                        # list rules in precedence order
gori run colormarker add --when 'status:>=500' --color red --style full --name 'prod 5xx'
gori run colormarker add --when 'host:cdn' --color blue --style strip --scope global
gori run colormarker update 2 --color orange                # edit in place, keeping precedence
gori run colormarker move 2 --up                            # higher precedence
gori run colormarker preview --when 'method:DELETE'
gori run colormarker preview --when 'resp.body:secret' --scope global
gori run colormarker disable 1 --scope global               # off in THIS project only
gori run colormarker disable 1 --scope global --everywhere  # off by default, everywhere
gori run colormarker rm 3
```

| Option | Description |
| -------- | ------------- |
| `-w`, `--when=FILTER` | Required. The condition a flow must match; see below |
| `--color=NAME` | `red`, `orange`, `yellow` (default), `green`, `blue`, `purple` (resolved through the active theme, so they read correctly on light and dark alike), or the name of a custom colour (see below), which carries an absolute hex |
| `--style=STYLE` | `full` (default) tints the whole row · `strip` paints one colour cell in a narrow column ahead of `TIME` |
| `--name=NAME` | Label shown in the rule list |
| `--disabled` | Create the rule without arming it |
| `--scope=SCOPE` | `project` (default) or `global`. A global rule lives in `settings.json` and applies in every project. On the bare listing: show only that store's rules (default: both) |
| `--everywhere` | On `enable`/`disable` of a global rule: change the rule's own default instead of this project's override |
| `--up` / `--down` | On `move`: raise or lower the rule's precedence |
| `--limit=N` | On `preview`: how many recent flows to scan (default 500) |

On `update` every field is optional and defaults to the rule's current value, so `--color` alone is a recolour and `--when` alone a re-aim. Use it instead of delete and re-add. A re-added rule lands at the end of its scope block and loses its precedence. `enable` / `disable` stay separate, because for a global rule they set this project's override.

Precedence decides which colour a row gets. Every enabled Match & Replace rule runs, in order, but for colour rules the first enabled match paints the row and the rest are not consulted, so `colormarker` has a `move` verb and `rewriter` does not. Global rules resolve before project ones.

`--when` is a History QL condition, with the same grammar and fields as the filter bar above the list it paints, `~regex` and `AND` / `OR` / `NOT` / `-negation` / `(grouping)` included. A term the captured row can answer (`host:` `path:` `url:` `method:` `scheme:` `status:` `proto:`) is matched in memory with no query. The rest (`body:` `header:` `size:` `dur:` `stub:` `static:` `src:` `scope:`) resolve against the project database in one batched query per rule per repaint. gori warns about four cases that would otherwise fail silently:

- **`body:` reads only the first 64 KiB of each side here**, because the rule runs while the list is drawn. A compressed body is decompressed from that prefix. A match past it is found by the filter bar but not painted. (Warned.)
- **`host:` is a substring, not a DNS-label glob.** `host:alpha.test` also matches `xalpha.test`. (Warned.)
- **A flow with no response yet has no status.** A `status:` rule paints the row once the response lands. (Warned.)
- **`scope:` follows the project's scope rules and ignores the `s` display lens.** With no scope rules configured *nothing* is in scope, so `scope:in` and `scope:out` both paint nothing, while a negated one (`-scope:in`) paints every row. (Warned.)

Refused outright: an unknown field (otherwise `hsot:` becomes a free-text search and the rule never fires), a `~` pattern that will not compile, a term whose value that field does not take (`size:>bogus`, which would be *dropped* and leave the rule painting more than it says), and a condition that matches *every* flow (empty, or a half-typed `host:`).

`preview` reports how many recent flows the condition matches and how many it would paint. The two differ when an earlier enabled rule already claims the row. `preview` takes `--scope` too: every global rule resolves before every project one, so no project rule can claim a row from a `--scope=global` candidate. `update`, `rm` (`delete`), `enable`, `disable` and `move` take a rule id from the list, and `--scope`, since the two stores number their rules independently. The list prints the scope as a `G`/`P` prefix (`G*` = this project overrides that global rule's default).

The tab is off the bar by default. `0` opens it, or `settings:tabs` gives it a slot next to Rewriter. See [Proxy & History](/guide/proxy/) for the interactive editor.

#### colormarker color

The **custom colour palette**: named colours the picker offers in every project on top of the six built-ins. A built-in resolves through the active theme, so it reads correctly on light and dark alike. A custom colour carries an absolute hex and does not track the theme. Colours live in `settings.json` (`colormarker.colors`), so they are global.

```bash
gori run colormarker color list
gori run colormarker color add --name hotpink --hex '#ff69b4'
gori run colormarker color update hotpink --hex '#e0559b'   # recolour, keep the name
gori run colormarker color update hotpink --name fuchsia    # rename, keep the hex
gori run colormarker color rm fuchsia
gori run colormarker add --when 'method:DELETE' --color hotpink
```

The name is the identity (it is what a rule's `--color` stores and what the picker shows), so it is lowercased, must be unique, and may not be one of the built-in words. `update` takes either half alone.

Deleting or renaming a colour does not rewrite the rules that name it. They keep the reference and fall back to a visible default, and re-adding the colour restores them. A rule references a colour by name, so recolouring changes it everywhere.

### run views

Manage **History views**: named QL queries the History list narrows to. A view is ANDed with any other filter, so `gori run history --view History -q 'status:5xx'` means both. Seven built-ins ship with every project: the source trio `All` / `History` (`src:proxy`) / `History + Repeater` (the default), plus `WebSocket`, `gRPC`, `SSE` and `Errors`. Saved views live in two stores, as colour rules do.

```bash
gori run views                                              # list; the TUI's active view is marked ●
gori run views --scope global --format json
gori run views add 'acme errors' -q 'host:api.acme.test status:5xx'
gori run views add 'proxied' -q 'src:proxy' --scope global
gori run views set 'acme errors' -q 'status:>=500'          # new query, same name
gori run views rename 'acme errors' --to 'acme 5xx'
gori run views scope 'acme 5xx' --to global                 # re-home between the two stores
gori run views rm 'acme 5xx' --scope global
```

| Option | Description |
| -------- | ------------- |
| `-q`, `--query=QL` | Required on `add` and `set`. The view's query, in the same History QL the filter bar and `run history -q` take |
| `--scope=SCOPE` | `project` (default) or `global`. A global view lives in `settings.json` and appears in every project. On the bare listing it also accepts `builtin`, and shows only that store's views |
| `--to=NAME` | On `rename`: the new name |
| `--to=SCOPE` | On `scope`: the destination store, `project` or `global` |

A view is addressed by name, as `--view` and the picker take it. Names are unique within a scope and may collide across them. `--view` then resolves project → global → built-in, the same precedence project env vars and host overrides follow. Every mutator takes `--scope`, as `colormarker rm` does, since the two stores are addressed independently. The listing prints the scope as a `G`/`P`/`·` prefix.

The query is validated when the view is saved. A query naming an unknown field, holding a broken regex, or one whose every term would be dropped is refused. The TUI, the CLI and MCP run the same check.

Built-in views cannot be edited or deleted, and a saved view may not take a built-in's name.

Deleting the view a project is currently looking through drops that project back to `All`. Another project's pointer at a global view you delete stays inert, since view ids are never reused. See [Proxy & History](/guide/proxy/#views) for the interactive picker.

### run project

List, create, export, import, or delete projects, or manage project-scoped config (scope rules, env vars, host overrides):

```bash
gori run project --format json
gori run project list
gori run project list --all
gori run project list --query=acme
gori run project list --query=#bugbounty
```

| Option | Description |
|--------|-------------|
| `--all` | Include projects with nothing captured in them |
| `--query=TEXT` | Keep only the projects whose display name, directory slug, short id, bound workspace path or a tag contains TEXT (case-insensitive). `#TAG` keeps the projects with a tag starting with TAG |
| `--format=FMT` | `text` (default) or `json` |

`list` hides the empty projects (zero captured flows). Emptiness is counted, not inferred from file size. Two are always listed, even when empty, and marked: `◆` is the project a `--project`-less `gori run` reads, `◇` the one the TUI last opened. In `--format json` those are the `current` and `tui_active` fields, beside a `flows` count and the project `description`. The count of what was hidden goes to stderr, so a JSON pipe stays a clean array.

`--query` matches a substring of any spelling that addresses a project. It is looser than `--project`, which requires an exact name, slug or short id. It is applied before the flow census, which opens every listed project's database, so a query is also faster on a host holding hundreds. It is independent of `--all`, and what it excludes is reported on stderr. A query that matched nothing reports how many projects the host has, and a query that filtered out the `◆` project names it, since `--query` does not pin that row as the empty-hiding default does. `--format json` carries the bound `workspace` and the `tags` beside the rest. MCP `list_projects{query}` uses the same predicate.

#### project create

Create a project without capturing into it first. `gori run capture --project=NAME` also creates on demand. `project create` needs no traffic, so scripts can set up scope and env before the proxy starts.

```bash
gori run project create "API test"
gori run project create api-test --description="staging sweep"
gori run project create api-test --tag=web --tag=bugbounty
gori run project create api-test --format json
```

| Option / subcommand | Description |
| --------------------- | ------------- |
| `<name>` | Display name. Quote it if it contains spaces |
| `--description=TEXT` | Stored in the project's settings |
| `--tag=TAG` | A tag classifying the project. Repeatable, or comma-separated (`--tag=web,api`) |
| `--format=FMT` | `text` (default) or `json` |

A name that already exists reopens that project instead of failing. `--format json` reports it as `"created": false`. The reopen keeps the stored display name (`project rename` changes it), replaces the description when a non-empty `--description` is given (`project describe --clear` removes one), and replaces the tags when any `--tag` is given. A new name that is already another project's directory slug or short id is refused, since `--project` could not then reach the project it made.

#### project rename

Change a project's display name. The directory slug and short id stay, so `--project` by either, an open capture and the `project switch` pin keep pointing at it. The new name is refused when it is already another project's slug or short id, as on `create`.

```bash
gori run project rename api-test "API test (staging)"
gori run project rename a1b2c3 "API test"      # by short id
```

#### project describe

Set or clear the project's description: the note on what the engagement is for, shown on the Project tab, in `project list --format json` and by MCP `project_info`.

```bash
gori run project describe api-test "staging sweep, read-only creds"
gori run project describe api-test --clear
```

#### project tag

Replace the project's tags: the labels that classify the engagement (`web`, `mobile`, `bugbounty`, a client name). Tags are found by `project list --query=#TAG`, by MCP `list_projects{query:"#TAG"}`, and by typing `#TAG` in the TUI picker's search. The Project tab shows them and edits them with `Ctrl-P` → **Edit project tags**.

```bash
gori run project tag api-test web external
gori run project tag api-test --clear
```

Tags travel in a project archive (`project export` / `import`). A tag keeps its case, so a non-English tag is stored as typed, but two spellings that differ only in case are one tag. A leading `#` is dropped and spaces become `-`. A tag may not hold a comma or a control character, is at most 32 characters, and a project holds at most 10.

#### project switch

Pin the project every `--project`-less `gori run` command reads. Without a pin they read the most-recently-active project, which a single write to any other project changes:

```bash
gori run project switch api-test     # pin (by name, slug or short id)
gori run project switch              # print the default and what chose it
gori run project switch --clear      # back to the most-recently-active project
GORI_PROJECT=api-test gori run history   # a per-process pin, for one script
```

`GORI_PROJECT` wins over the pin, and `--project`/`--db` win over both. A pin or `GORI_PROJECT` that names no project is refused, and deleting the pinned project clears the pin. `project list` marks whichever one is in force with `◆`, and `--format json` on `switch` reports `project`, `id`, `source` (`env`, `pinned` or `recent`) and `pinned`. `gori mcp` and the TUI do not read it. MCP has its own binding (`GORI_MCP_PROJECT`, the workspace), and the TUI opens what you pick.

#### project export

Export one project's database, including committed writes still in its WAL, to a compact archive. The source project stays open and unchanged.

```bash
gori run project export "API test" -o engagement.gori
gori run project export api-test --output=before-clear.gori --force
```

| Option / subcommand | Description |
|---------------------|-------------|
| `<name>` | Project display name, directory slug, or short id |
| `-o PATH`, `--output=PATH` | Destination archive path (required) |
| `--force` | Replace an existing destination file |

Before writing, gori prints flow, session-slot and project env-var counts, and whether project upstream credentials are set, to stderr. The archive copies the full database as stored, without redaction, and is created with owner-only file permissions. Existing files are refused unless `--force` is given. The destination cannot be inside the source project directory.

#### project import

Validate an archive and register it as a separate project. Import never replaces or reopens an existing project.

```bash
gori run project import engagement.gori
gori run project import engagement.gori --name "API test copy"
```

| Option / subcommand | Description |
|---------------------|-------------|
| `<archive>` | Path to a `.gori` project archive |
| `--name=NAME` | Display name for the imported project (defaults to the archived name) |

Before creating the project, gori prints the archive's flow, session-slot and env-var counts, and whether project upstream credentials are set, to stderr. An existing display name, directory slug, or short id is refused, and the refusal names `--name` to resolve it. The imported project gets a new short id and no machine-local workspace binding or lock files. Older database schemas migrate when the project is first opened. A schema newer than this build supports is rejected. Import adds the project to the registry but does not open it.

The copy is imported as data only. Import drops the project's network settings (`net.*`), host overrides, Rewriter/Colormarker global-rule overrides and Probe mode, turns off every session slot's auto-refresh, and disables `pipe` rules, file-backed short-circuit rules and `exec` custom probe rules. Every other enabled Rewriter and extract rule stays on and acts on traffic as soon as the copy captures, so gori prints how many there are, and says when the archive turns off redaction by default or brings a redaction profile of its own. An archive whose tables or columns are spelled in another letter case is refused. Re-enable what you trust after reviewing it.

The archive's project description stays, marked as imported: MCP hands it to an agent as data rather than as your guidance until you write one yourself (`project describe`, or the Project tab).

#### project delete

Delete a project directory and everything captured in it (flows, issues, notes, scope, rules). It cannot be undone. Without `--yes` it only prints the target and exits non-zero.

```bash
gori run project delete api-test              # preview only, nothing is removed
gori run project delete api-test --format json
gori run project rm api-test --yes            # actually delete
```

| Option / subcommand | Description |
| --------------------- | ------------- |
| `<name>` | Matches a short id, id prefix, directory slug, or display name |
| `--yes` | Perform the delete. Without it the command removes nothing |
| `--format=FMT` | `text` (default) or `json` |

The preview shows flow and issue counts, disk usage, and the two locks gori checks before deleting a project.

- `capture_lock_held` indicates whether a capture is running. It is `null` if gori cannot read the lock because the project directory is not writable.
- `open_in_another_instance` indicates whether another gori instance has the database open. An MCP server can write to the database without holding the capture lock.

`deletable` combines both checks. The last line tells you whether deletion with `--yes` would succeed. If either lock is held, stop the capture or close the project in the other instance first. gori also refuses to delete the project when `capture_lock_held` is `null`.

Display names are not unique (two workspaces with the same basename share one). When a name matches more than one project, delete refuses and lists their slugs and short ids, as every `--project` does. Slugs and short ids are unique, so either always resolves.

#### project prune

Every `gori mcp` started in a new worktree binds a project to it, and removing the worktree leaves that project behind. `prune` deletes the ones that are both orphaned and empty: bound to a workspace directory that no longer exists, and holding nothing (no flows, repeaters, issues, notes, rules or other rows). A project you created by hand has no workspace binding and is never pruned. Like `delete`, it lists the targets and exits non-zero without `--yes` when there is something to remove. With nothing to prune it says so and exits `0`.

```bash
gori run project prune                 # list only, nothing is removed
gori run project prune --yes           # delete them
gori run project prune --yes --format json
```

A project another gori instance has open is skipped and named on stderr (in `skipped` under `--format json`), and the command then exits non-zero. `--format json` is `{dry_run, projects: [{name, id, slug, workspace}], skipped: [{slug, reason}]}`. Its emptiness is checked again under the delete's lock, and a project directory holding any file gori did not write there (an env-migration backup, for one) is kept. A workspace on an unmounted volume reads as gone, so its empty project is pruned and the next `gori mcp` there binds a new one.

#### project scope

Manage the project's include/exclude scope rules from scripts:

```bash
gori run project scope                                          # list rules + enabled state
gori run project scope --format json
gori run project scope add --kind=include --type=host --pattern=api.example.com
gori run project scope add --kind=exclude --type=regex --pattern='.*\.(css|js)$'
gori run project scope delete 3
gori run project scope enable
gori run project scope disable
```

| Option / subcommand | Description |
| --------------------- | ------------- |
| (default) | List rules; `--format` is `text` or `json` |
| `add` | `--kind=include\|exclude` (default `include`), `--type=host\|string\|regex` (default `host`), `--pattern=…` (required). Prints the new rule's id; `--format json` prints the rule as the listing does (`id`, `kind`, `type`, `pattern`) |
| `update <rule-id>` (`edit`) | Change a rule's `--kind` / `--type` / `--pattern`; a field you omit keeps its value. `--format json` prints the edited rule as `add` does |
| `delete <rule-id>` (`rm`) | Remove a rule by id |
| `enable` / `disable` | Toggle whether scope filtering is applied; `--format json` prints `{"enabled":…}` |
| `sync --from FILE\|-` | Replace the scope with a document shaped like the `--format json` listing. `--dry-run` prints the change and writes nothing |

`scope sync` makes each section the document has exactly so and leaves a section it leaves out as it is: `rules` (matched by `kind`/`type`/`pattern`; a rule that stays keeps its id, and `id` in the document is not read; `"rules": []` clears them), `sandbox`, `enabled` and `bypass_hosts`. A document with none of them is refused. Leaving `rules` out keeps them as the store holds them when the sync commits, so a script that manages only `bypass_hosts` never overwrites a rule someone added meanwhile. It runs in one transaction, so a capture never sees half of it, and a running capture applies it within two seconds. Running the same document again changes nothing. A rule that `scope add` would refuse, any key the listing does not have, a field of the wrong JSON type (`"kind": null`, `"type": 7`, a non-integer `id` or `generation`), or a bypass entry an exclude names refuses the whole document (exit `1`) and changes nothing, so a document written for a newer gori is not half-applied. A `bypass_hosts` entry is an exact host or `*.domain`, with an optional `:port` (443 when it names none). `--format json` prints `{"changed","dry_run","added","removed","enabled","sandbox","bypass_hosts","generation","scope"}`. `enabled`/`sandbox`/`bypass_hosts` are `{"from","to"}` or `null`, `generation` is the scope generation after the write, and `scope` is the listing after the write (absent under `--dry-run`). Every change to the scope rules, the lens, the Sandbox or the bypass list moves the generation by one, and a running `capture` reports the one it enforces as `applied_generation` in its `--ready-file` and `.capture.status`. Either way the exit code is `0`.

```bash
gori run project scope --format json > scope.json   # edit, then:
gori run project scope sync --from scope.json --dry-run
gori run project scope sync --from scope.json --format json
```

The listing prints a second line, `Active-send gate: ON (N rules)`, whenever a rule exists, enabled or not, because every active send (`send`, `repeater`, `fuzz`, `mine`, `discover`, MCP) refuses a target the rules leave out of scope unless `--allow-unscoped`. An exclude rule still stops `fuzz`, `mine` and `discover` under `--allow-unscoped`, and a scope with only exclude rules leaves every target out of scope (`scope add` warns when it makes one). `--format json` carries it as `active_send_gate`, beside `sandbox`. With no rules, `gori run` sends are unrestricted and MCP refuses every send, unless the [Sandbox](#project-sandbox) is on. The Sandbox refuses every out-of-scope send, `--allow-unscoped` or not, and the line says so.

#### project sandbox

Get or set the hard-containment sandbox gate, the headless equivalent of the TUI Project settings toggle. When on, the capture proxy forwards only requests the scope allows and blocks everything else. This is distinct from `project scope enable`, which is only the display lens.

```bash
gori run project sandbox                 # show the current state (status is the default)
gori run project sandbox status --format json
gori run project sandbox on              # start blocking out-of-scope traffic
gori run project sandbox off             # stop blocking
```

| Option / subcommand | Description |
| --------------------- | ------------- |
| (default) / `status` | Show the gate state; `--format` is `text` or `json` |
| `on` / `enable` | Block every request the scope does not allow |
| `off` / `disable` | Stop blocking. Both take `--format json`, which prints `{"sandbox":…}` as `status` does |

A blocked HTTP/1.1 request gets `403 Forbidden` with `X-Gori-Sandbox: blocked` and a one-line `text/plain` body naming the URL (or the `host:port` of a refused `CONNECT`) and saying it is outside the project's scope, so a client that reads it can stop retrying. On HTTP/2 the stream is cancelled (`RST_STREAM`), as before.

> With no include rule, turning the sandbox on blocks **all** captured traffic until you add one (`gori run project scope add …`). The command warns and proceeds, so it can bootstrap containment for CI.

#### project env

Manage project env vars used for `$ENV.KEY` substitution in outbound requests (Repeater, Fuzzer, Miner, CLI, MCP). Global vars live in `settings.json` / the TUI Settings. This command only touches the per-project layer. The name is stored bare. How the token is spelled in a request is a global setting, chosen with [`gori settings env-syntax`](#env-syntax).

```bash
gori run project env                              # list KEY=[REDACTED] (--show-values prints values)
gori run project env --format json
gori run project env set TOKEN=secret
gori run project env set HOST api.example.com
printf %s "$TOKEN" | gori run project env set TOKEN --value-stdin
gori run project env delete TOKEN
```

| Option / subcommand | Description |
| --------------------- | ------------- |
| (default) | List project vars; `--format` is `text` or `json` |
| `set KEY=value` · `set KEY value` | Upsert a project var (KEY must match `[A-Za-z_][A-Za-z0-9_]*`) |
| `set KEY --value-stdin` | Read the value from stdin (a pipe or a redirect, never a terminal), so a token stays out of the process listing and the shell history. One trailing newline is dropped |
| `delete KEY` (`rm`) | Remove a project var |

#### project host-override

Manage project host overrides: `/etc/hosts`-style maps that change only the TCP dial target (SNI, certificate hostname, and `Host` header stay the original name). The value may carry a port (`IP`, `IP:PORT` or `[v6]:PORT`), so a hostname can be redirected at a listener on a different port. A bare IP keeps the request's own port. Project entries win over the global hostname overrides on collision. Alias: `host-overrides`.

```bash
gori run project host-override                              # list
gori run project host-override --format json
gori run project host-override add --host=api.example.com --ip=10.0.0.1
gori run project host-override add 10.0.0.1 api.example.com   # /etc/hosts order
gori run project host-override add --host=api.example.com --ip=127.0.0.1:8443   # move the port too
gori run project host-override update 1 --host=api.example.com --ip=10.0.0.9
gori run project host-override delete 1
```

| Option / subcommand | Description |
| --------------------- | ------------- |
| (default) | List overrides; `--format` is `text` or `json` |
| `add` | `--host=…` + `--ip=…`, or positional `IP HOST`. `--format json` prints the new override as the listing does (`id`, `host`, `ip`) |
| `update <id>` | `--host=…` + `--ip=…` (both required). `--format json` prints the edited override as `add` does |
| `delete <id>` (`rm`) | Remove an override by id |

#### project network

Read and edit the project's own network settings, the `net.*` rows the TUI's **Project settings** card writes. A value set here wins over the global `network.*` in `settings.json` for this project only. `unset` returns the key to the global value. See [Per-Project Overrides](/reference/config/#per-project-overrides) for what each key does and where it applies. Alias: `net`.

```bash
gori run project network                                   # every key: its value here, and where it comes from
gori run project network --format json
gori run project network set upstream_proxy=http://proxy.corp.example:3128
gori run project network get upstream_proxy
printf %s "$PROXY_PASS" | gori run project network set upstream_auth alice --password-stdin
gori run project network set capture_max_mib 16
gori run project network unset capture_max_mib
gori run project network set outbound_max_rps=10          # every run, every process, together
```

| Key (`net.` prefix optional) | Value |
| ------ | ------- |
| `bind_host` · `bind_port` | Proxy listen address and port. Applied only where gori listens: the TUI and `gori run capture` |
| `upstream_proxy` | `http://`, `http+tls://`, `socks5://` or `socks5h://` URI. An empty value pins a direct route: no global proxy, `upstream_rules` entry or `HTTP(S)_PROXY` applies to the project any more. Credentials in the URI are refused |
| `upstream_destination_host` | Host pattern the project's proxy routing applies to; anything else goes direct. `*` (the default) clears the row |
| `upstream_auth` | Proxy credentials: the value is the username, the password is read from stdin with `--password-stdin`, never from the argument vector, so it stays out of the process listing. HTTP Basic for an HTTP proxy, RFC 1929 for SOCKS5 |
| `connect_timeout_secs` · `io_timeout_secs` | Outbound connect and idle timeouts, seconds (min 1) |
| `capture_max_mib` | Body bytes captured and stored per message, MiB (1-2047) |
| `outbound_max_rps` · `outbound_max_requests` | The project request budget: a ceiling on gori-originated requests per second (a positive number, `0.5` allowed) and in total, held across every run and every process on the project. Proxied traffic is not counted. `unset outbound_max_requests` resets the count. See [Per-Project Overrides](/reference/config/#per-project-overrides) |

| Subcommand | Description |
| --------------------- | ------------- |
| (default) / `list` | Every key with the value in effect and its source (`· project`, `· global`). `--format json` carries `value` (the project's own row, `null` when unset), `inherited` and `effective` |
| `get KEY` | The value in effect: the project's own, else the inherited one (named on STDERR, so `$(…)` captures the value alone). Credentials print the method and username. The password is never printed |
| `set KEY=VALUE` · `set KEY VALUE` | Pin a value, even one equal to the global, so a later global edit does not reach the project. The Project settings card folds a value equal to the global back to inherit when it saves. `set` does not, because it names one key |
| `unset KEY` (`rm`, `delete`) | Drop the project's value so it inherits again. A key that is not set is not an error |

Credentials pin the upstream they were entered for, as they do in the Project settings card. `set upstream_auth` also pins an inherited global upstream to the project, in the same write, so the password cannot follow a later global edit or an upstream rule to a different proxy. `set upstream_proxy` moves stored credentials to the new address (re-deriving Basic vs SOCKS5 for it). `unset upstream_proxy` is refused until `unset upstream_auth`. The multi-row edits are one transaction, so a busy project cannot store a password beside an address it was not validated against. Every edit is recorded in the project's event feed, without the credential.

A gori that already has the project open (a TUI, a capture, an MCP server) read these rows when it opened the project and keeps them until the project is reopened there. The command says so on STDERR when that is the case.

### run redact

Manage the redaction profiles that [safe evidence export](#safe-evidence-export) applies, and where they apply.

```bash
gori run redact profiles
gori run redact set pci --json-field card_number --json-field cvv --json-pointer /data/acct
gori run redact use pci
gori run redact default on
```

| Subcommand | Description |
| ---------- | ----------- |
| `profiles` (`list`, default) | Every profile available here (the project's first, then `settings.json`'s, then the built-ins), with its scope, its rule counts, a `*` on the one a safe export would use, and whether redaction is on by default. `--format json` for the full rule lists |
| `use <name>` \| `use --none` | Pick the profile a safe export uses. Writes this project unless `--global` |
| `default on\|off` \| `default --none` | Whether shareable output is sanitized *without* `--redact`. Project scope unless `--global`. `--none` clears the project's setting so it inherits the global one |
| `set <name>` | Create or **replace** a profile from repeatable rule flags. Project scope unless `--global` |
| `rm <name>` (`delete`) | Delete a profile. A built-in cannot be deleted; define one of the same name to replace it |

`set` takes four kinds of rule, each repeatable, plus `--description`:

| Flag | Matches |
| ---- | ------- |
| `--json-field NAME` | A JSON object member name, case-insensitively, at any depth |
| `--json-pointer PTR` | An [RFC 6901](https://www.rfc-editor.org/rfc/rfc6901) pointer, at exactly one location (`/data/user/ssn`), for a field name too common to redact everywhere. The array token `-`, which the RFC reserves for "past the last element", is read here as any index: `/users/-/token` covers the whole array |
| `--form-key KEY` | An `application/x-www-form-urlencoded` key, case-insensitively. The key is percent-decoded before it is matched, and every other segment of the body survives byte-for-byte |
| `--pattern REGEX` | A regex over body text (also over each JSON string leaf and each decoded form value). With a capture group, group 1 is what is replaced and the rest is the context you matched on: `account=(\d+)` keeps `account=` and replaces the digits. With no group, the whole match is replaced. Compiled case-insensitively, like the three name lists above. A pattern that does not compile is refused by `set` |

**Scopes.** A profile lives in the project database or in `settings.json`. Put your own standing policy ("never export a `password` field") in a global profile, and engagement data ("this target calls it `pwd_hash`, and the account number is at `/data/acct`") in the project, so it does not follow you into the next engagement. Resolution is most-specific-first (project, then global, then built-in), and the first match by name wins, so a project profile shadows a global one and a global one shadows a built-in of the same name.

**The built-in `default`** covers credentials, tokens and the common government/financial identifiers by field name (`password`, `client_secret`, `access_token`, `api_key`, `session_id`, `otp`, `pin`, `ssn`, `card_number`, `cvv`, `iban`, …) and carries no regexes. It does not cover fields such as `email`, where the value is often the finding. Add what you want to a profile of your own.

**`default on` is opt-in.** gori ships with it off, so scripts reading `gori run show --format raw` keep getting the captured bytes. Once it is on, `--no-redact` returns the captured bytes for one invocation. With it on, the TUI's `Space` → `Y` **Copy as…** menu and MCP `get_flow` sanitize too: a copy heading reads `COPY REQUEST AS · SANITIZED (3)`, and `get_flow` returns a `body_redaction` object naming the profile, the counts and what it did not look at. MCP's `include_sensitive: true` turns body redaction off along with the header redaction.

**Placeholder tags** are `[REDACTED:<8 hex>]`, an HMAC of the value under a secret made once per install and kept in `redaction.key` in the gori home. Equal values share a tag so a report can still correlate them. Masked credential headers (`history --format json`, `evidence show`, exported reports, MCP) carry the same tags. A plain `[REDACTED]` says nothing about whether two values are equal: gori prints it for a value that was cut or is not valid UTF-8, and when it cannot write the key. A tag does not contain the value and means nothing outside this install. A factory reset keeps the key, so placeholders in artifacts already written stay valid, and `gori settings export` never carries it.

## gori mcp

MCP stdio server. See the [MCP guide](/guide/mcp/) for tool details.

| Option | Description |
| -------- | ------------- |
| `--db=PATH` | Serve this database (overrides `--project`) |
| `--project=NAME` | Serve a named project's database |
| `--workspace=DIR` | Serve the project bound to DIR, Git repository or not, creating it on first use. A missing DIR is refused. Not combinable with the other selectors. See [Running from a host app](/guide/mcp/#running-from-a-host-app) |
| `--use-active-project` | Ignore Git-workspace selection and serve the active TUI/MRU project |
| `--no-project` | Start unbound even inside a Git workspace (agent picks via list/create/switch) |
| `--insecure-upstream` | Skip upstream TLS verification for every tool that sends to a target (`send_request`, fuzz, `grpc_reflect`, session refresh, …). OAST servers are always verified; see [Custom CA Bundles](/guide/oast/#custom-ca-bundles) |
| `--read-only` | Disable action tools (`send_request`, create/update issues, fuzz/mine). `switch_project` (and `create_project` when unbound) stay available unless `--pin-project` |
| `--tools=SPEC` | Advertise only these tools: comma-separated names, globs or profiles (`@minimal`, `@recon`), a leading `-` subtracts (`@recon`, `@minimal,send_request` or `-fuzz_*,-mine_*`). The startup log reports the size of what is served. Unset, a hand-run server serves every tool and an `--install-*` entry gets `@recon`; `'*'` selects every tool. See [Choosing which tools are exposed](/guide/mcp/#choosing-which-tools-are-exposed) |
| `--pin-project` | Keep the server on the project it starts with: withhold `list_projects`, `switch_project`, `create_project`, `delete_project`, `import_project`, `export_project` and `diff_projects`. Refused with `--no-project`. A start that ends up unbound aborts |
| `--install-claude` | Write Claude Desktop `mcpServers` config |
| `--install-claude-code` | Write Claude Code `~/.claude.json` `mcpServers` entry (or `$CLAUDE_CONFIG_DIR`) |
| `--install-codex` | Write OpenAI Codex `~/.codex/config.toml` `[mcp_servers.gori]` (or `$CODEX_HOME`) |
| `--install-agy` | Write Antigravity `~/.gemini/config/mcp_config.json` `mcpServers.gori` |
| `--install-grok` | Write Grok `~/.grok/config.toml` `[mcp_servers.gori]` |
| `--install-hermes` | Write Hermes `~/.hermes/config.yaml` `mcp_servers.gori` (or `$HERMES_HOME`) |
| `--install-pi` | Write Pi `~/.pi/agent/mcp.json` `mcpServers.gori` (or `$PI_CODING_AGENT_DIR`). Requires an MCP adapter |
| `--usage` | Print what the [usage log](/guide/mcp/#usage-log) recorded and exit without starting a server. The log is off unless `mcp.usage_log` is set in `settings.json`. Takes only `--since` and `--json` |
| `--since=AGE` | With `--usage`: how far back to read, as `24h`, `7d` (the default) or `all` |
| `--json` | With `--usage`: print the report as JSON |

Several `--install-*` flags may be given in one run. Each named client is configured and reported separately, and one unwritable config does not stop the others. Every other flag on the command line (`--db`, `--project`, `--workspace`, `--no-project`, `--use-active-project`, `--read-only`, `--tools`, `--pin-project`, `--insecure-upstream`, and the global `--config`) is written into the installed command, with paths made absolute (`--project` is recorded as the name). With no `--tools`, the command gets `--tools=@recon` and the install prints a line saying so; `--tools='*'` installs every tool. Existing config files are updated in place: other entries, tables and comments survive, permissions are preserved, and the replacement is atomic.

The printed `Command:` quotes globs and arguments with spaces for copying into a shell; the installed argv is unchanged.

## gori ca

```bash
gori ca
gori ca --pem
gori ca --der -o gori-ca.crt
gori ca --ca-dir=DIR
gori ca info [--json]
gori ca regenerate
gori ca regenerate --yes
gori ca import --cert root.crt.pem --key root.key.pem --yes
```

Prints the path to gori's root CA certificate (creates it on first use). Use this when trusting the CA in a browser or system store, or when pointing a client at `--cacert`.

| Option | Description |
|--------|-------------|
| `--ca-dir=DIR` | CA directory (default `~/.gori/ca`, or `$GORI_HOME/ca`) |
| `--pem` | Print the certificate PEM to stdout instead of the path |
| `--der` | Write the certificate DER instead (Android, Windows and MDM installers take the `.crt`/`.cer` form). Refuses a terminal: use `-o` or a redirect |
| `-o FILE`, `--out=FILE` | With `--pem` or `--der`, write the certificate to FILE instead of stdout. Prefer it to `>` on Windows: PowerShell before 7.4 re-encodes a redirected native command's bytes as text, which corrupts a DER file |

A verb comes first and its flags after it: `gori ca regenerate --ca-dir=DIR`, not `gori ca --ca-dir=DIR regenerate`. The reverse order is a usage error. None of the forms takes a positional argument.

`gori ca` also reports a root CA that loads but cannot serve (a private key that does not match the certificate, or a key gori cannot sign with) on stderr, since the symptom otherwise appears only at the client as an "unknown CA" or "bad signature" handshake failure. `regenerate` and `import` are the fix, and both work on a CA directory in any state, including one where only one file of the pair survives.

### gori ca info

Prints what a trust store or device shows about the root, so you can confirm it is the one gori signs with: the path, the subject, the validity window with the days left (or `EXPIRED` / `NOT YET VALID`), the SHA-256 fingerprint in the colon-hex form `openssl x509 -fingerprint -sha256` and the OS certificate viewers print, the SPKI pin Chromium's `--ignore-certificate-errors-spki-list` takes, and the `<subject_hash_old>.0` file name Android's system store expects. It never creates a root, and an empty CA directory is an error. `--json` emits the same fields (`path`, `subject`, `not_before`, `not_after`, `expired`, `not_yet_valid`, `days_left`, `sha256`, `spki_sha256`, `android_file`).

### gori ca regenerate

Replaces the on-disk root CA with a new one. **Destructive**: every client that trusted the old CA must re-trust the new certificate. Any already-running gori process keeps the old CA in memory until restarted.

| Option | Description |
|--------|-------------|
| `--yes`, `-y` | Skip the interactive confirm (required when stdin is not a tty) |
| `--ca-dir=DIR` | CA directory to regenerate |

Without `--yes`, the command prompts on a tty and expects you to type `regenerate` (same word as the TUI confirm). Scripts and CI should pass `--yes`. On success the new cert path is printed to stdout.

### gori ca import

Adopts an externally-created root CA (a certificate + matching private key, both PEM) in place of gori's own, for sharing one CA across a team or machines, or reusing an organization CA. gori needs both files because it signs per-host leaf certificates on the fly. Clients trust only the certificate. **Destructive**, like `regenerate`: it replaces the on-disk root and voids prior trust.

| Option | Description |
| -------- | ------------- |
| `--cert FILE` | Root CA certificate PEM to adopt (required) |
| `--key FILE` | Matching private key PEM (required) |
| `--yes`, `-y` | Skip the interactive confirm (required when stdin is not a tty) |
| `--ca-dir=DIR` | CA directory to install into |

The pair is validated before anything is written: the key must match the certificate, the certificate must be a CA (`basicConstraints CA:TRUE`), and gori must be able to sign a leaf certificate with the key. That last check rules out **Ed25519 and Ed448 roots**, because gori signs leaves with SHA-256, which those keys do not support. Use an EC P-256 or an RSA root. A rejected pair aborts without touching the current CA. An expired or not-yet-valid certificate imports with a warning. Confirm by typing `import` on a tty, or pass `--yes`. The same action is available from the TUI palette (**Import CA certificate**).

Generate a root with OpenSSL, then import it:

```bash
openssl ecparam -genkey -name prime256v1 -out root.key.pem
openssl req -x509 -new -key root.key.pem -days 3650 -subj "/CN=my ca" -out root.crt.pem
gori ca import --cert root.crt.pem --key root.key.pem --yes
```

Trust only `root.crt.pem` in your clients. Never distribute the private key.

## gori settings

```bash
gori settings                      # print the settings.json path
gori settings --edit               # open it in $EDITOR, then check it still loads
gori settings sections             # list the top-level sections
gori settings export [-o FILE]     # write a shareable profile (stdout by default)
gori settings import FILE          # apply a profile's sections
gori settings tls-fingerprint      # the JA3/JA4 gori sends to each destination
gori settings env-syntax [VALUE]   # read or set the env-token grammar
gori settings user-agents          # the list $GEN.USER_AGENT draws from
```

### `gori settings env-syntax` {#env-syntax}

Which grammar spells an env token: `namespaced` (`$ENV.KEY` for env vars, `$BIND.NAME` for session bindings, `$GEN.NAME` for [per-request generators](/guide/repeater-and-fuzzer/#environment-variables)) or `bare` (`$KEY`, `$NAME`, with no generator spelling). It is a global setting and applies to the tokens in every project. With no argument it prints the value in force and where it came from.

```bash
gori settings env-syntax
# namespaced  (from /Users/me/.gori/settings.json)
#   $ENV.KEY / $BIND.NAME / $GEN.UUID

gori settings env-syntax bare
# env syntax: bare — $KEY / $NAME
# Each project is re-spelled the next time it opens: its stored tokens are rewritten from
# namespaced to bare, a backup is written beside the database, and the run that does it says
# so. Captured evidence is left exactly as it was. Switch back with `gori settings env-syntax namespaced`.
```

Namespaced is the default, so the absence of `env.syntax` in `settings.json` means the file predates namespaces. The next start adopts `namespaced`, re-spells the global rewrite rules (keeping a `settings.json.pre-namespaced-<timestamp>` copy) and writes the key. Each project is re-spelled the first time it opens after the grammar moved (in the TUI, in any `gori run …`, or in a `gori mcp` server), with a `gori.db.pre-<grammar>-<timestamp>` backup beside the database (`VACUUM INTO`, so the WAL is included) and one line per project on stderr saying how many tokens moved. Rewritten: Repeater drafts (request, target, SNI, name) and their WebSocket messages, Fuzzer templates, Miner and Sequencer requests, rewrite-rule replacements, session-slot header values, and the masked tokens in issue titles/notes and note bodies. Left alone: every row whose provenance is a capture (`flow_id` set; a capture expands nothing), any row the target grammar has no equivalent spelling for, and names that are table keys rather than tokens (env vars, extract rules, rule patterns, payload sets).

`env.syntax = bare` is the opt-out and re-spells each project back on its next open, escaping a literal `$NAME` that would otherwise start resolving. See [Environment Variables](/guide/repeater-and-fuzzer/#environment-variables). `gori settings import` says on stderr when a profile's `env.syntax` differs from this install's. An import never changes the grammar.

### `gori settings user-agents` {#user-agents}

The list [`$GEN.USER_AGENT`](/guide/repeater-and-fuzzer/#environment-variables) draws from. With no flag it prints the list in use under a `#` line naming its source. `--set` reads that same format back, so you can save the output, edit it, and set it again. `--set` **replaces** the built-in list with the file's lines, one User-Agent per line, with blank and `#` lines skipped. If gori cannot put a line in a header, the whole file is refused and nothing changes. `--reset` goes back to the built-in list.

```bash
gori settings user-agents > ua.txt       # the list in use
gori settings user-agents --set ua.txt   # replace the built-in list
generator | gori settings user-agents --set -
gori settings user-agents --reset        # back to the built-in list
```

Stored as [`user_agents`](/reference/config/#user-agents) in `settings.json`, and editable in the TUI from Settings → **Variables** → **User-Agents**.

### Profiles

`export` and `import` move settings between machines, share them with a team, or check a configuration into a repository for a reproducible run. The unit is the top-level section, listed by `gori settings sections`.

```bash
gori settings export --sections network,scan_rules -o team-profile.json
gori settings import team-profile.json --dry-run     # show what would be applied
gori settings import team-profile.json --dry-run --diff
gori settings import team-profile.json --sections network
```

`gori settings sections` lists every section gori knows, marking the ones this install has no value for yet:

```
…
statusline  (can carry commands)
…
network
…
editor  (can carry commands)
…
env  (holds secrets — excluded unless named; not set — at its default)
scan_rules  (can carry commands; not set — at its default)
…
decoder  (holds secrets — excluded unless named; can carry commands; not set — at its default)
rewriter  (can carry commands)
…
```

A section marked *not set* is still a valid name for `--sections`. Exporting it carries nothing (gori says so on stderr), and importing one writes it for the first time.

| Flag | Applies to | Description |
| ------ | ----------- | ------------- |
| `--sections a,b` | both | Comma-separated section names; at least one. Export defaults to everything except secret-bearing sections; import defaults to every section in the file |
| `-o`, `--out FILE` | export | Write to a file instead of stdout |
| `--dry-run` | import | Print which sections would be applied, then exit without writing |
| `--diff` | import | Use with `--dry-run` to see changed fields and list sizes before and after replacement |
| `--allow-commands` | import | Apply rules that run an external command, serve a local file, or send an environment variable to a proxy or a rewritten request. Required when the profile carries one; without it the import is refused and nothing is written |
| `--json` | tls-fingerprint | Emit the report as JSON, always including the decomposed JA3 string and `ja4_r` |
| `--preset NAME` | tls-fingerprint | Report what a per-send `--tls-preset NAME` override would send instead (see below) |

A section you do not select, or that the profile does not carry, is left as it was. Within a section the profile *does* carry:

- **List and table sections replace wholesale**: `upstream_rules`, `outbound_tls`, `listeners`, `scan_rules`, `hostname_overrides`, `tabs`, and the rest. A profile carrying `"upstream_rules": []` clears the table.
- **Object-of-scalars sections apply key by key**: `network`, `editor`, `probe`. A key the profile omits keeps its current value, so a team profile that pins `network.upstream_proxy` leaves everyone's `bind_port` alone.

`export` omits a section sitting at its factory default, so exporting from a machine where a value is default does not reset that value on a machine where it is not. Pass `--dry-run` to see which sections an import would touch. It errs on the side of listing one, so a section it does not name is a no-op.

`--dry-run --diff` applies the profile in memory and compares the result with the loaded settings. For example, `tabs  replace list (7 → 3)` means three entries will replace seven. A list still appears if its contents change while its length stays the same. A partial section that only sets fields to their current values reads `(unchanged)`.

The diff hides command text, environment values, list entries and custom theme names. It summarizes command and network warnings on stderr. To review the actual commands before importing, run `--dry-run` without `--diff`.

Import goes through the same writer the TUI uses, so it keeps the atomic write and cannot clobber a concurrently-running gori's edit to, or deletion of, a section it did not touch. Unrecognised sections in the file are reported and ignored.

If gori cannot load your `settings.json` (unparseable, unreadable, or a `--config` pointing at something it cannot open), both `export` and `import` refuse, since every section would read as its factory default. Fix or remove the file first. A regular import or export tries to back up an unparseable file as `settings.json.corrupt`. With or without `--diff`, `--dry-run` leaves the file and any existing backup untouched and reports on stderr that it is comparing against defaults.

`env`, `decoder` and `oast_providers` are excluded from an export by default: `env` holds token values, `decoder` holds your saved chain library (open sub-tabs live in the project store, not here), and `oast_providers` holds self-hosted interactsh tokens. Name one in `--sections` (`--sections env`) to include it. `upstream_rules` is safe to share: it stores a username and an environment-variable *name*, never a password.

A profile never carries, and an import never changes, the values that decide how this install's existing data is read: the token grammar (`env.syntax`), the token prefix (`env.prefix`) and the redaction salt (`redaction.salt`). An import keeps the local values, and says on stderr when the profile's grammar or prefix differed. Imported global rewriter rules, colormarker rules and saved views are numbered from this install's own counters, so a project's override of a deleted local rule never attaches to an imported one.

`-o` pointing at your live `settings.json` is refused. An export omits every section at its factory default, and omits `env`, `decoder` and `oast_providers` unless you name them, so writing one back over the real file would delete those sections.

When an export does carry one of those sections, `-o FILE` is created `0600` and gori says so, naming what is in the file. An ordinary export stays `0644`, and an export that names `env` on an install with no env vars is an ordinary export. The mode follows what the document contains, not what you typed.

### Profiles that carry commands

Five sections can hold a command rather than data. They export like any other setting, and both export and import say what is in the file.

| Section | What carries it | How it runs |
| --------- | ----------------- | ------------- |
| `rewriter` | a rule with `op: pipe` | argv, no shell. Runs on matching proxied traffic |
| `scan_rules` | an entry with `kind: exec` | argv, no shell. Runs on every analyzed flow |
| `decoder` | a `chains` spec step written `exec:…` | argv, no shell. Runs when the chain is run |
| `statusline` | `command` | **`/bin/sh -c`**. Runs every `interval` seconds |
| `editor` | `command` | argv. Runs on `gori settings --edit` and the TUI's `^E` |

The first three are [process hooks](/guide/scripting/#process-hooks). `statusline` carries the most risk. It runs a full shell rather than an argv exec, it carries its own `enabled` in the same section so a profile arms it outright, and it fires on a timer with no traffic needed. An `editor` command is only reported when the profile sets one. An empty value means gori falls through to your own `$VISUAL`/`$EDITOR`/`vi`.

Three more shapes run no command but are listed and gated the same way, as `env` and `file` rows: an `upstream_rules` entry with a `password_env` (gori reads that variable on your machine and sends it to the proxy the profile names), a `rewriter` rule whose replacement names an `$ENV` or `$BIND` token (it writes a value stored on your machine into traffic for the host the rule matches), and a `rewriter` short-circuit with a `body_file` (it serves a local file, or with `respond: dir` a directory, to pages on the matched host).

`export` counts them on stderr, leaving the profile on stdout clean:

```
note: 5 entries in this profile run a local command (2 rewriter pipe, 1 scan_rules exec, 1 statusline sh -c, 1 editor exec) — whoever imports it runs them with their own privileges
```

`import` lists them one per line, argv included, and refuses to write until you acknowledge them. With `--dry-run` alone, you can review the same list without writing anything.

```
$ gori settings import team-profile.json
5 entries in this profile run a local command here, with your privileges:
  rewriter pipe     resign body    ./resign.sh --key $TOKEN
  rewriter pipe     (unnamed)      /usr/local/bin/hmac  [disabled]
  scan_rules exec   leak detector  ./detect.py
  statusline sh -c  command        gori-status --project
  editor exec       command        nvim
importing them is the same trust decision as running the author's script
gori settings import: refused — the 5 entries listed above run a local command with your privileges. Read them, then pass --allow-commands. Nothing was written.
```

Read the commands, then pass `--allow-commands`. There is no interactive prompt, so the flag is the acknowledgement. An entry the profile carries but leaves off is marked `[disabled]`. It runs nothing until someone arms it, but it is still in the file. `--sections` narrows this too. An import that applies only `network` arms nothing, so it neither lists an entry nor asks for the flag. It does print a note when the profile stops certificate verification, sends traffic through a new upstream proxy, or binds the proxy or a listener beyond loopback.

### `gori settings tls-fingerprint`

Prints the JA3 and JA4 fingerprint of the ClientHello gori sends, per destination. This is the offer an anti-bot stack (Cloudflare, Akamai, DataDome, PerimeterX) reads before it decides whether to challenge you. Use it to check the [`outbound_tls`](/reference/config/#outbound-tls) fingerprint fields. OpenSSL reports only what was negotiated, not what was offered.

```bash
gori settings tls-fingerprint                    # every rule, plus the no-rule default
gori settings tls-fingerprint shop.example.com   # the one policy that host would get
gori settings tls-fingerprint --json             # machine-readable, with the raw lists

# …and what a PER-SEND override would send instead, the same narrowing a Repeater tab's
# ␣Pt or a `--tls-preset` run applies, without touching settings.json:
gori settings tls-fingerprint shop.example.com --preset curl
```

```
shop.example.com  (matched rule "shop.example.com")
  preset          chrome
  groups          X25519:P-256:P-384
  …
  tunnelled (gori offers h2) — ALPN h2, http/1.1
    JA3  c99e92e692ba483e2602b38b3c0a5645
         771,4865-4866-…,65281-0-11-10-35-5-16-22-13-43-45-51-21,29-23-24,0
    JA4  t13d1513h2_8daaf6152771_afafd945c4ab
         t13d1513h2_002f,0035,…_0005,000a,…_0403,0804,…
```

Each policy is reported for two legs. gori offers `h2` on a decrypted MITM connection. On a leg where it will speak HTTP/1.1 (the forward-proxy dial, the Repeater, WebSocket) it drops `h2` from the offer, and with no `alpn` configured it sends no ALPN extension, so those legs carry different ClientHellos. The second line under each digest is the list it hashes. It shows which field a setting moved, and it is the line to compare against a browser.

The report reads the same context a dial builds. A `groups` or `sigalgs` string this OpenSSL rejects is reported on stderr for that rule and the rest still print.

`--preset NAME` narrows every reported policy the way a per-send override does (see [Per-send TLS fingerprints](#per-send-tls-fingerprints)), so you can check what `--tls-preset curl` will put on the wire for a host that already has a `chrome` rule. The client certificate, protocol range and `permissive` flag stay the destination's. Only the ClientHello shape is replaced. An unknown name is refused.

### Per-send TLS fingerprints

`outbound_tls` is keyed by destination host. To test whether one endpoint answers differently as `chrome` than as `curl`, use a per-send override. Editing a global rule between two sends would also change the handshake for every other tab and background capture hitting that host.

A per-send override names a preset for one send or one run, resolved at dial time, without touching the destination table:

```bash
gori run repeater 42 --tls-preset chrome           # replay a captured flow as Chrome
gori run repeater 42 --tls-preset curl             # …and again as curl, comparably
gori run repeater send 7 --tls-preset firefox      # override a saved session for one send
gori run repeater create --tls-preset chrome …     # store it on the session
gori run fuzz --flow 42 --auto --tls-preset chrome # the whole sweep, one handshake
```

In the TUI it is `␣Pt` on a Repeater tab (a ` TLS … ` chip on the TARGET band), persisted with the tab so a reopened one sends what it sent before, and the Fuzzer's **TLS fingerprint** row on the `^O` advanced card. Over MCP it is `send_request{tls_preset}` and `fuzz_start{tls_preset}`, both echoed back so a result set says which handshake produced it.

The override narrows the destination policy:

| Field | Under an override |
| ------- | ------------------- |
| `preset`, `groups`, `sigalgs`, `ciphers`, `ciphersuites`, `alpn`, `session_tickets`, `ocsp_stapling` | **replaced** by the named preset's. This is the ClientHello shape, and merging would leave the destination's own values winning |
| `client_cert`, `client_key` | **kept**. An override changes the shape of the hello, not gori's client identity |
| `min_version`, `max_version` | **kept**. The version range is a reachability fact about that destination |
| `permissive` | **kept**. An override can neither grant nor revoke security level 0 |

Two sends differing only in the override dial two separate SSL contexts, so they are two handshakes. `https` only, since a plaintext leg sends no ClientHello. As with the destination-level presets, these are approximations (extension order and GREASE placement are OpenSSL's), so check one with `gori settings tls-fingerprint HOST --preset NAME`.

### `--config PATH`

`--config` points gori at a specific settings file for one run. It works before any subcommand:

```bash
gori --config ./ci-profile.json run capture --for 5m
gori --config ~/profiles/corp.json          # the TUI, with a different config
```

Resolution order is `--config` → `$GORI_CONFIG` → `$GORI_HOME/settings.json`.

It is independent of `GORI_HOME`. It changes only which settings file is read and written, leaving the CA, the project databases, the themes and the wordlists where they are.

## gori wizard

```bash
gori wizard
```

Runs the interactive setup (global proxy bind default, then theme, then the Miss Ring mascot, then a review that also names your editor keyset and where to change it). Also runs automatically on first launch, where it opens on the theme step while the default address is free. The bind step writes the shared `settings.json` defaults and warns when something already listens on the chosen port (press `Enter` again to keep it anyway). Projects can still pin their own address in the Project tab. `--listen` / `--port` override for one run only. `Esc` twice skips the wizard. The rows are also clickable.

## gori tutorial

```bash
gori tutorial
```

Interactive tour of the TUI on a mock UI: tab/pane navigation (including a sub-tab strip), the space menu (`Space`) and its second cards, the command palette's search (`Ctrl-P`), READ/INS edit mode, where to point a client and how to trust the CA, the capture switch, intercept (`i` outside an editor), and Help and quitting. The mock menus and every key the tour names read from your install. Each lesson demos the move and prompts you to try it, and its step on the rail turns ✓ only once the whole move is done (◐ marks a step you only visited). Practice has six optional checks across the first four moves. The last card guides you from the screen you return to: picker, a `--db` project (with picker fallback), shell, or current session. Finishing a standalone `gori tutorial` prints the next command to run. Offered at the end of `gori wizard`, and available inside a session as the palette command **Guided tour** (`Ctrl-P`). It is safe to re-run anytime without a live proxy session. See the [Quick Start](/getting-started/quick-start/) and [Space Menu & Palette](/guide/space-menu-and-palette/).

## gori doctor

```bash
gori doctor
gori doctor --report > bug-report.md
```

Run `gori doctor` in the affected terminal to see the gori and SQLite versions, OS family, CPU architecture, terminal family and size (columns × rows), and session details such as WSL, X11, Wayland, SSH and tmux. Unavailable details appear as `unknown`.

`--report` writes the same summary to stdout as a Markdown draft with blank sections for steps to reproduce, expected behavior and actual behavior. Fill them in and review the draft before sharing it.

Both forms work offline without an interactive terminal, settings file or project. They leave `GORI_HOME` untouched and omit usernames, hostnames, paths and raw environment values. The command never collects logs, accesses the clipboard or submits a report.

## gori update

```bash
gori update
gori update --exec   # Homebrew/Snap: run the package-manager command
gori update --check  # compare with the latest release only
```

`--check` downloads and changes nothing. It prints whether a newer release exists and exits `0` when up to date, `10` when an update is available, and `1` when the check failed (offline, or no release could be resolved; a rate-limited API falls back to the release redirect and says so), so a script can tell "no update" from "could not ask". It cannot be combined with `--exec`.

Detects how this `gori` binary was installed and updates accordingly:

| Install channel | Behavior |
| ----------------- | ---------- |
| Standalone binary (curl install, manual download, workspace build, or a manual copy into `/usr/bin` that no package manager owns) | Downloads the latest GitHub release asset for this OS/arch and replaces the binary (macOS also refreshes sibling `lib/` in a dedicated dir) |
| Homebrew | Prints `brew upgrade gori` (use `--exec` to run it; never overwrites the brew-managed path) |
| Snap | Prints `snap refresh gori` (use `--exec` to run it) |
| Chocolatey | Prints `choco upgrade gori -y`; run it from an elevated shell with gori closed, since Windows will not replace a running `gori.exe` |
| pacman / AUR | Prints `yay` / `paru` / `pacman` guidance |
| deb (dpkg) | Prints `apt` upgrade guidance |
| rpm | Prints `dnf` / `yum` / `zypper` guidance |
| Nix (a store path) | Prints `nix profile upgrade` / flake-update guidance; the store is read-only, so nothing is downloaded |

A store path is `/nix/store/…`, and also a relocated store: a rootless install keeps one under `~/.local/share/nix/root`, and `NIX_STORE_DIR` moves it anywhere. Off the default prefix it is the store-hash shape that identifies one, so a directory you happen to have called `nix/store` is still an ordinary binary install.

Paths under `/usr/bin` or `/bin` are classified by package ownership (`pacman -Qo`, `dpkg-query -S`, `rpm -qf`). If a manager owns the file, gori never overwrites it. If probes find no owner, the binary channel self-updates. When no package tools are available, `/etc/os-release` (`ID` / `ID_LIKE`) picks Arch-like / Debian-like / RHEL-like guidance as a fallback.

Release asset names match the [installation guide](/getting-started/installation/) (`gori-v*-linux-*` plain binaries, `gori-v*-osx-*.tar.gz` archives). macOS archive updates require a dedicated layout (e.g. `PREFIX/opt/gori` from the curl installer) so bundled `lib/` is never written under shared roots like `/usr/local/lib`. If no release assets exist yet, the command exits with an error pointing at the releases page.
