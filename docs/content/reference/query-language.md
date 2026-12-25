+++
title = "gori Query Language"
description = "The filter syntax used across History, Sitemap, Probe, Issues, Intercept, and the MCP tools."
weight = 30
+++

gori has a small query language (QL) for filtering flows. The same syntax works in the TUI filter bars, in `gori run` (`-q`/`--query`, or positionally), and through the MCP tools. The built-in reference is also available as the TUI's Help **Query** page and the `ql_reference` MCP tool.

## Fields

Match a field with `field:value` (substring or exact, depending on the field):

| Field | Matches |
|-------|---------|
| `host` | Request host. An address works too: `host:acme.test:8443` and `host:https://acme.test/login` match the name, and the port when there is one |
| `port` | Server port, an integer (`port:8443`, `port:>=8000`), so two services on one host can be told apart |
| `path` | Request path **and query string**, so `-path:x` also drops `?q=x` |
| `url` | Full URL |
| `method` | HTTP method |
| `scheme` | `http` / `https` |
| `proto` | Protocol: `http`, `ws`, `grpc`, `sse`. Suffix `s` for the TLS one (`https`, `wss`, `grpcs`, `sses`), and `websocket` is an alias of `ws`. The HTTP version is `h1`, `h2` or `h3` (also `http1`, `http2`, `http3`, `http/2`, `http/3`), read from the flow's request line: `h1` is everything that is neither HTTP/2 nor HTTP/3. The two kinds combine, as in `proto:h3 proto:grpc` |
| `src` | Where the flow came from ([below](#src-provenance)) |
| `via` | `tui` / `cli` / `mcp`. Which gori surface sent it ([below](#via-surface)) |
| `client` | The client tag a captured flow's proxy login named, matched exactly ([below](#client-tag)) |
| `status` | Response status code |
| `size` | Total request + response bytes |
| `reqsize` / `respsize` | Per-side byte count |
| `dur` | Response time in milliseconds |
| `duration` | Total response time in milliseconds, equivalent to `dur` |
| `ttfb` | Time to first byte in milliseconds |
| `header` | Substring over the header lines of the request and the response |
| `body` | Text of the request or response body, decompressed ([below](#matching-request-and-response-content)) |
| `ws` | A WebSocket flow whose socket carried a TEXT or BINARY message containing the value, in either direction ([below](#websocket-messages)) |
| `rpc` | A flow whose request body is a JSON-RPC call (MCP included) whose method starts with the value ([below](#json-rpc-methods)) |
| `llm` | `true` / `false`, or part of a model name. A flow whose request body is an LLM API call ([below](#llm-calls)) |
| `stub` | `true` / `false`. Flows gori answered itself from a [short-circuit rule](/guide/proxy/#short-circuit), with no origin involved |
| `rewritten` | `true` / `false`, or one rule as `project/4` / `global/3`. Flows a [Match & Replace rule](/guide/proxy/#match-replace) changed. A rule that matched and changed nothing is not recorded, and a flow captured before gori recorded rules matches neither `true` nor a rule |
| `static` | `true` / `false`. Images, fonts and audio/video, by response Content-Type (by path extension when there is none). Only a `GET` or `HEAD`, so an upload is never one. Not SVG, CSS, JS or an image proxy (`?url=`), and only a successful fetch (2xx or 304). `-static:true` is the [hide-static lens](/guide/proxy/#hide-static) |
| `scope` | `in` / `out`. The project's scope rules ([below](#scope-in-scope-out)) |
| `cache` | `hit` / `miss` / `dynamic` / `none`: the cache verdict read from the response's cache headers (`Age`, `X-Cache`, `CF-Cache-Status`, `Cache-Status`, …). `none` is a real value (no verdict, which includes a pending flow). A `cache:` query adds a CACHE column to History |

```text
host:example.com
method:POST
status:404
```

### One side only: `req.` / `resp.`

`header:` and `body:` search both the request and the response. Prefix either with `req.` or
`resp.` to search one side. `header:` is a substring of the header lines, so `header:authorization`
also matches a request whose only such header is `X-Authorization-Debug`. To test one header's
name, anchor it as a regex at a line start: `req.header~(?im)^authorization:`. `header:` leaves
out the request line and the status line, which `path:`, `method:` and `status:` read. `header~`
reads them too.

| Field | Meaning |
| --- | --- |
| `req.body` / `resp.body` | That side's body only |
| `req.header` / `resp.header` | That side's header lines only |

```text
resp.body:secrettoken                 a token only the response carries
resp.header:set-cookie                responses that set a cookie
-req.header~(?im)^authorization:      requests with no Authorization header
-resp.body:abcd                       responses whose body lacks abcd
req.body~(?i)password                 regex over the request body only
NOT (req.body:token OR resp.body:token)
```

`request.` is a synonym of `req.`, `response.` and `res.` are synonyms of `resp.`, and
`req.size` / `resp.size` are synonyms of `reqsize` / `respsize`. `host`, `port`, `path`, `url`,
`method`, `scheme` and `status` have only one side, so the prefix of that side changes nothing:
`response.status:404` is `status:404`. The other side is refused.

## Source: `src:` {#src-provenance}

`src:` matches flows by who put the request on the wire. `src:proxy` is traffic a client
sent through gori. Every other value is a request gori made itself, and `src:import` is a
capture read out of somebody else's file.

| Value | Matches |
|-------|---------|
| `proxy` | The capture proxy relayed a client's request. Ordinary captured traffic |
| `repeater` | A Repeater send (the TUI, `gori run repeater send --record-history`, MCP `send_request`) |
| `fuzzer` | A fuzz result recorded with `--record-history` / `record_history` |
| `discover` | A crawl fetch (Discover persists by default) |
| `retest` | One step of an Issue's retest (`gori run retest run`, MCP `run_retest`, the TUI's RETEST card). Kept apart from `repeater`, which is a request an operator sent by hand |
| `steps` | One request of a [Steps](/guide/steps/) run (the Steps tab, `gori run steps run`, MCP `run_steps`). `source_ref` names the scenario, the variant and the step |
| `refresh` | One step of a session slot's [refresh](/guide/authorize/#refreshing-a-slot), by hand or before a send (`source_ref` names `slot NAME step N`). Shown as `RFRSH` |
| `macro` | One step of a Fuzzer or Miner run's [request-time macro](/guide/repeater-and-fuzzer/#rotating-tokens-with-a-macro), replayed before a candidate (`source_ref` names `macro step N`). Shown as `MACRO` |
| `probe` | The request that proved a finding of an active check (`source_ref` is the finding's code) |
| `miner`, `sequencer`, `authorize` | Reserved. Those tools do not record flows yet |
| `import` | Read in from a HAR, Burp export, `--urls`, an OpenAPI document |
| `gori` | Every source gori SENT. The union of the middle rows, and **not** `import` |

```text
src:proxy                             read History as traffic that really happened
-src:proxy                            everything gori put there
src:gori                              …the same set, stated positively
src:repeater status:200               your own resends that came back OK
src:fuzzer resp.body:root:            fuzz hits, so a payload is not mistaken for a finding
```

The History **SRC** column prints a short tag for each of these (`PROXY`, `RPTR`, `FUZZ`,
`CRAWL`, `IMPRT`, …) and `src:` accepts those tags too, so `src:rptr` and `src:repeater` are the
same query. `source:` is accepted as a long spelling of `src:`.

Two edge cases:

- **An imported flow is not `src:gori`.** gori never sent it. It describes a real
  endpoint somebody else captured. `-src:proxy` keeps it, `src:gori` does not.
- **A flow captured before gori recorded provenance matches neither direction.** Those rows
  hold no source. gori already wrote repeater sends, crawls and imports into History before
  the column existed, so old rows are not backfilled as `proxy`. They show `—` in the SRC
  column, and both `src:proxy` and `-src:proxy` skip them, the way a Pending flow falls out
  of `status:` and `-status:`. Only flows captured after the upgrade carry a source.

The two common `src:` scopings are also **views**. Press `v` in History to pick `History`
(`src:proxy`) or `History + Repeater`, and the list stays narrowed while you type other filters.
`History + Repeater` is what a project opens on. See [Views](/guide/proxy/#views).

## Surface: `via:` {#via-surface}

`src:` says which tool sent a flow. `via:` says which gori entry point drove it: `tui`, `cli`
(`gori run`) or `mcp` (an agent). MCP `send_request` records `src:repeater`, the same as a send
from the Repeater tab, so `via:` is how the two are told apart.

```text
via:mcp                               everything an agent sent or imported
src:repeater via:tui                  only the resends you made by hand
-via:mcp                              everything the agent did not send or import, captures included
```

A proxy capture has no surface, so it matches no `via:` value and every negation keeps it. A
flow gori sent before it recorded the surface behaves the same way.

## Client: `client:` {#client-tag}

A client that sends gori a proxy login, `HTTPS_PROXY=http://agent-1:x@127.0.0.1:8070`, names
itself with the username, and every flow it sends is stored with that tag
([client tags](/guide/proxy/#client-tags)). `client:` matches the tag exactly, case included.

```text
client:agent-1                        what that client sent
-client:agent-1                       everything else, untagged traffic included
```

A flow from a client that sent no login, or one captured before gori recorded tags, has no tag:
it matches no `client:` value and every negation keeps it.

## Scope: `scope:in` / `scope:out` {#scope-in-scope-out}

`scope:in` matches the flows inside the project's scope (the same include/exclude boundary the
TUI's `s` lens and `gori run history --in-scope` apply), and `scope:out` matches the ones
outside it. It is an ordinary term, so it negates and it groups:

```text
scope:in status:5xx                   server errors on the target
scope:out -host:cdn                   traffic that leaked out of scope, minus the CDN
(scope:in OR host:staging.example.com) method:POST
```

Three rules:

- **It ignores whether the `s` lens is switched on.** `scope:in` means the same thing either
  way. With the lens on, it is redundant, since the lens already ANDs the same predicate over
  your query, and `scope:out` matches nothing, since the lens has already dropped every
  out-of-scope row.
- **With no scope rules configured, both spellings match nothing.** In that state `scope:out`
  does not mean "everything", and `-scope:in`, a negated never-match, is not the same as
  `scope:out`. `ql_explain` reports `scope_rules_configured: false` and warns, and
  `gori run history delete` refuses a scope query, so a term with no answer cannot delete a
  project's history.
- **`scope:` is per-FLOW.** On the Sitemap that makes it different from `gori run sitemap
  --in-scope`, which selects whole HOSTS (a host is kept if any of its traffic is in scope), so a
  `scope:in` query can keep a host and drop some of its endpoints.

None of this affects capture. gori records everything, and `scope:` only narrows what a query
returns.

## Status Classes

`status:` accepts class shorthands:

```text
status:2xx      status:4xx      status:5xx
```

## Comparisons

Numeric fields (`status`, `port`, `size`, `reqsize`, `respsize`, `dur`, `duration`, `ttfb`) support comparison operators `<`, `<=`, `>`, `>=`, `=`. With no operator the value is `=`:

```text
status:>=500        server errors
size:>100000        large exchanges
dur:>500            slower than 500 ms
dur:<2s             faster than 2 s (s / ms suffixes allowed)
ttfb:>2s           time to first byte over 2 s
dur:12              shown as 12 ms (11.5 up to 12.5), and dur:1.2 as 1.2 ms
size:>100k          byte fields take k/kb, m/mb, g/gb suffixes
size:3.4k           shown as 3.4 KB; with no suffix the byte count is exact
status:<400         a flow that failed with no response is not below 400
status:>=4xx        a class shorthand takes a comparison too
```

In History, open the command palette (`Ctrl+P`) to toggle the **DUR** and **TTFB** columns, or sort by capture time, duration, or TTFB. Timing sorts show the longest values first; the list refreshes as responses arrive. A `ttfb:` filter also shows the TTFB column when there is room.

## Regular Expressions

Use `~` for a regex match on `host`, `path`, `url`, `method`, `scheme`, `header`, `body` or `ws` (and the `req.`/`resp.` sides of `header` and `body`). The `~` is its own field/value separator. Do **not** put a colon before it. Matching is case-sensitive. Prefix `(?i)` for case-insensitive.

```text
path~/admin/
host~^api\.
header~set-cookie
method~^P(OST|UT|ATCH)$                every write verb in one term
```

A `~` on any other field (`status`, `size`, `dur`, `proto`, …) has no regex form. The term is
dropped and reported, like a bad numeric value, and is not searched as text.

## WebSocket Messages {#websocket-messages}

`ws:needle` matches a flow whose socket carried a message containing `needle` (case-insensitive).
`ws~regex` matches by regex. Both directions are searched, TEXT and BINARY payloads alike, as the
stored bytes, so a NUL earlier in a payload does not hide a later hit. Ping, pong and close frames
are not messages and never match, and neither do the `[gori] ` notice rows gori writes about a socket. Notices are told apart by that prefix, so a peer message that starts with `[gori] ` is skipped too.
`-ws:x` keeps every flow that carried no such message, including flows that are not sockets at all.

```text
ws:admin                               which socket mentioned admin?
proto:ws ws~(?i)token=[a-f0-9]{32}     a token in any frame
```

There is no index behind `ws:`, so it scans the transcript of every socket in the project. Capture
is not slowed. Only a query that uses the term pays the cost.

To narrow one flow's transcript, use History's MESSAGES pane (search with `^F` and pick
**Narrow messages to ^F query** from the space menu, again to show all), `gori run show <id>
--ws-match=QUERY`, or MCP `get_flow` with `ws_query`. Each takes `ws:needle`, `ws~regex` or a bare
needle, matches as the QL term does, and reaches messages older than the window those
surfaces otherwise load.

## JSON-RPC Methods {#json-rpc-methods}

`rpc:method` matches a flow whose request body is a JSON-RPC call naming that method. The
value is a case-sensitive prefix, so `rpc:tools/` is every MCP tool method and `rpc:tools/call`
is only the calls. A compressed request body is decompressed, and a `"method"` key nested inside
`params` counts too. The body must carry `"jsonrpc":"2.0"`, and a `/` in the value also matches JSON's escaped `\/`.

```text
rpc:tools/call                         every MCP tool call
rpc:initialize host:mcp.example        an MCP handshake against one server
```

The decoded call, paired with its reply, is the RPC pane (named `MCP` for an MCP server) in
History's detail view, a `json_rpc` key in `gori run show --format json` and MCP `get_flow`.

## LLM API Calls {#llm-calls}

`llm:true` matches a flow whose request body has the shape of an LLM API call: a `"model"` beside
`"messages"` or `"input"`, which covers OpenAI chat completions, OpenAI responses and Anthropic
messages. The host is not read, so a self-hosted or proxied gateway counts. Any value other than
`true` or `false` is a case-insensitive substring of the model name.

```text
llm:true                               every LLM API call
llm:claude status:>=400                failed calls to any Claude model
-llm:true host:api.example             the rest of that host's traffic
```

Like `rpc:`, it reads the request only, decompressed, so an embeddings request (`model` and `input`) matches too.
The LLM pane in History's detail view reads the reply as well and leaves that one out.

## Combining Terms

- Terms separated by spaces are **AND**-ed together. `AND` may also be written out.
- `OR` matches either side. `NOT` and a `-` prefix both negate.
- Parentheses group. Precedence is `NOT` then `AND` then `OR`.
- A bare word (no `field:`) is free text over method, host, and target. An address (`https://acme.test/login`, `acme.test/login`, `localhost:3000`) is looked for in the whole URL too. It never searches a header or a body: use `body:card` for that. When a bare word finds nothing, every surface says so.
- A bare word shaped like a comparison typed without its colon (`status>=400`, `host=api`) stays free text, so it usually matches nothing. The History and Sitemap empty states, `gori run history` and MCP `ql_explain` then name the colon form (`status:>=400`). A quoted or negated word is taken as intended.
- A field whose value is typed after whitespace (`path~` on one line, `^/login` on the next) is two terms: the empty `path~` is dropped and `^/login` is searched as free text. The same surfaces name the joined form (`path~^/login`).
- An unknown `field:` name is read as a typo, not as free text: `gori run history`, `gori run sitemap` (and its `params`, `js` and `export` verbs), `gori run probe`, `gori run diff` and `gori run authorize` **refuse** it, name the nearest real field, and exit non-zero. The MCP query tools refuse it as `QUERY_SYNTAX`. `--lenient` (MCP `lenient:true`) searches the token as text instead, as every surface used to do silently (`methd:GET` then matches nothing and looks like an empty project). The TUI filter bar still accepts a half-typed name as you type it.

```text
host:example.com status:5xx           both must match
host:api AND status:5xx               the same thing, spelled out
method:POST -status:200               POST, but not 200
host:a.com OR host:b.com              either host
(host:a.com OR host:b.com) -path:/js  either host, no /js
NOT (host:cdn OR host:static)         neither host
-(host:cdn OR host:static)            the same: `-(` and `NOT(` negate the group
login                                 free-text search
```

`AND`, `OR` and `NOT` are recognised uppercase only, so searching for the words
"and", "or" or "not" still works. Quote them to force a literal even in caps.
When a query with a lowercase `or` finds nothing, the empty result says that the
word was searched and how to write the operator.

Double quotes keep spaces inside one term:

```text
host:"my host"                        one host value, space and all
"two words"                           free text for the whole phrase
"OR"                                  the literal word, not the operator
```

Inside quotes, `\"` is a literal quote: `body:"\"role\":\"admin\""` searches for `"role":"admin"`.
A `body:` or `header:` value holding a control character (a tab inside quotes, a NUL) is dropped and reported, not searched.

Type text as it reads, and `field:value` also finds the forms an encoder gives it:

| Term | Also finds |
|------|------------|
| `path:` `url:` `header:` and a bare word | percent-encoding: `path:"red shoes"` finds `red%20shoes` and `red+shoes`, `path:https://evil.test` finds `https%3A%2F%2Fevil.test` |
| `body:` `ws:` | percent-encoding, JSON escapes (`\"`, `\/`, `\u003c`) and HTML entities (`&lt;`, `&#39;`). `+` counts as a space in a posted form only |

Encoders leave letters, digits, `-`, `.` and `_` alone, so a payload that encodes them (`%61`, `%2e%2e%2f`) is found only as sent. So is everything under `~`, and so is a value of many hundred characters.

A parenthesis inside a value stays literal, so `path:/a(b)` needs no escaping. A `(`
only opens a group at the start of a term, and `)` only closes one at the end.

## Where It Applies

Every filter bar shares the boolean grammar above (`AND`/`OR`/`NOT`, `-`, parentheses, quoting). The flow bars (History, Sitemap, colour rules, Intercept) also share the comparisons and `~` regex. The other bars compare only `severity` and `cvss` (below), and have no `~` (a `~` term there is free text). Otherwise the bars differ only in their field set, since each filters a different kind of row.

| Surface | Fields |
|---------|--------|
| History, `gori run history`, MCP | The full table above |
| Sitemap, `gori run sitemap`, MCP `list_sitemap` | The same, plus `tag:` for per-node path memos: a case-insensitive substring of the memo, matching the tagged path, everything under it and the paths leading to it. `-tag:` drops that subtree, and every `tag:` term is ANDed with the rest of the query |
| Colour rules (Colormarker) | The same. A colour rule takes the query the History bar takes |
| Intercept catch condition, extract-rule condition | `host`, `port`, `path`, `url`, `method`, `scheme`, `status`, `proto`, `header`, `body`. **Every other field is refused** (see below). `proto` answers only `ws` or `http` here: gRPC and SSE are read off a captured response's Content-Type, so `proto:grpc`, `proto:sse` and the TLS spellings never match. Neither do the HTTP versions (`proto:h1`, `proto:h2`, `proto:h3`) |
| Probe | `severity` (`sev`), `status` (`st`), `category` (`cat`), `host`, `code` |
| Issues | `severity` (`sev`), `status` (`st`), `host`, `title`, `cvss` |
| Sub-tab strip `/` filter (Repeater and the other tool tabs), MCP `get_repeater_context` `filter` | `tag`, `name`, `host` (`target`), `method` (`verb`), `status`: the last send's outcome as a code matched by prefix (`status:4` is every 4xx), `error` or `unsent` |
| Evidence tab | `issue`, `host`, `method`, `status`, `confirmation` (`confirm`), `source` (`src`), `date` |

A hold gate and an extract-rule condition evaluate one live message, before it is captured, so
they refuse every History field that message cannot answer: `scope:` (a
project's scope rules are not part of a message), `size:`, `reqsize:`, `respsize:`, `dur:`, `duration:` and `ttfb:`
(the exchange has not finished), `stub:`, `rewritten:`, `static:`, `src:`, `via:`, `cache:`, `rpc:`, `llm:` and `ws:` (a gate holds
one message, not a transcript; its `body:` already means that message), and the one-sided
`req.`/`resp.` spellings. A refused field is never searched as free text instead. The
condition rows say so where you type them, an extract rule carrying one will not save, and MCP
`intercept_set_filter` and `gori run intercept filter` refuse the condition.

Probe and Issues take severity names (`info`, `low`, `medium`/`med`, `high`, `critical`/`crit`) and triage states (`open`, `confirmed`/`conf`, `false-positive`/`fp`, `resolved`/`done`, plus `closed` for any non-open state). Severity supports comparisons, so `sev:>=high` works. Issues also accepts `cvss:` with numeric comparison operators (`cvss:>=7.0`, `cvss:<4.0`), exact scores (`cvss:7.5`), or vector substrings (`cvss:3.1`).

```text
sev:>=high -status:fp                 Issues: high and critical, no false positives
cvss:>=7.0 status:open                Issues: high or critical CVSS findings still open
cat:cors sev:medium                   Probe: medium CORS findings
host:api.example.com method:POST      Intercept: hold POSTs to one host
body:secret AND -host:cdn             Colour rule: paint leaks, ignore the CDN
```

Both the Intercept and colour-rule bars Tab-complete field names and known values as you type.

### Matching Request and Response Content

`header:` and `body:` search the bytes of a message, so they work only where those bytes exist when the filter runs:

- **History, Sitemap and colour rules** search a captured flow, so both fields always work, on both sides of the exchange.
- **Intercept and extract-rule conditions** search the message in flight. `header:` works at the HTTP request and response gates and in an extract-rule condition, but not for a held WebSocket message, which has no head of its own. `body:` works for a held WebSocket message and for an extract-rule condition, where the payload is in hand, but not at an HTTP hold gate, because that gate decides whether the body is buffered.

Queries and colour rules read `body:` differently:

- In a **query**, `body:` finds text anywhere in the body, whatever its size, as a reader would see it: decompressed, with a chunked body put back together. It skips binary bodies such as images and archives. `body~regex` reads those too, and the chunk-size lines of a chunked body. gori builds a search index in the background, and a flow it has not reached yet is read directly, so the index changes only how long a query takes.
- In a **colour rule**, `body:` reads the first 64 KiB of each side, because the rule runs while the list is drawn. A match past 64 KiB is found by the query but not painted.

A compressed body is decompressed for queries and colour rules only. In flight, `body:` reads the bytes as they are, so it finds nothing inside a gzipped body. That includes an extract rule's condition, which is evaluated before the response is decoded. Only the extraction that follows sees decompressed text. To match on compressed content there, match something outside it: a header, the path, or the response size.

## Caveats

In a few cases a query result looks complete even though some rows were never checked:

- **A pending flow** has no status, duration, time to first byte or response size, so it drops out of both `status:` and `-status:` (and the same for `dur`, `duration`, `ttfb` and `respsize`).
- **A dropped term widens the query.** A value gori cannot read (`status:>=foo`) is ignored, not refused, but it is named: `gori run` prints a warning (`--strict` refuses instead), and the MCP query tools list it in the reply's `ignored_terms` (pass `strict:true` to have them refuse the query instead). `list_history` with `count_only` is the exception: a count has no rows to show that the filter moved, so it refuses such a query unless you pass `strict:false`. Check what survived with `ql_explain`.
- **A bad regex is an error**, never silently dropped: `body~[` fails the whole query.
- **A body gori cannot decompress** (an unknown coding, or one cut off at the capture cap) is searched as far as it could be read, so `-body:` can keep a flow whose text it never saw.

## Examples

```bash
# Errors on one host
gori run history -q 'host:api.example.com status:5xx'

# Slow POSTs mentioning a token
gori run history -q 'method:POST dur:>1s body:token'

# Admin paths, excluding static assets
gori run history -q 'path~/admin/ -path~\.(css|js|png)$'

# Scope a passive scan
gori run probe -q 'host:example.com'
```
