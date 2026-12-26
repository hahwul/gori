+++
title = "Repeater & Fuzzer"
description = "The request workbench and the Intruder-style fuzzer, in the TUI and headless."
weight = 20

[extra]
group = "Core"
shot = "repeater"
+++

Once you've captured an interesting flow, **Repeater** and the **Fuzzer** are where you test it.

## Repeater

Repeater is a request workbench. Send a flow to it, edit any part of the request, and re-send. The response, timing, and a diff against the previous response are shown side by side. Sessions persist with the project, so you can come back to them later.

`Space` → **Past sends…** (`H`) lists what the current tab has sent, newest first, with time, status, size, request line and what changed from the send before it (`Cookie, body changed`). `Enter` puts the tab back to the chosen one. Its request goes into the editor as you sent it (`$ENV` tokens unexpanded), its response into the pane, and the session saves it. Undo in the request brings back the request text it replaced, while the target and flags stay as restored. Sending again from there adds a new entry and keeps the later ones. The list keeps the last 50 sends of each tab, up to 64 MB of requests and responses, for the session and is not saved with the project. WebSocket, gRPC and decoded tabs don't record one.

**Follow a redirect** one hop at a time: when the response is a `301`, `302`, `303`, `307` or `308` with a `Location`, `Space` → **Follow redirect** (`F`), from any pane of the tab, puts the same request, re-targeted at the `Location`, into the tab and sends it like `Ctrl-R`, so it lands in **Past sends…**, History and the diff like any send. A `303`, and a `POST` on `301`/`302`, become a `GET` without the body or its `Content-Length`/`Content-Type`/`Transfer-Encoding`/`Content-Encoding`. `307`/`308` keep the method and body. Every other header stays as you wrote it, and `Host` changes only when the authority does. A hop to another origin also moves the target, and it goes without `Cookie`, `Authorization`, `Proxy-Authorization`, `X-Amz-Security-Token` and the active session slot. An `http` → `https` upgrade keeps them only when the `Location` names the host the target dials, and the status line names what was left behind. Once a hop has left without the session slot, later presses on that target keep it off until you change the target or load another request. A plain `Ctrl-R` still sends with the slot. If the target or the transport changed since the response, the press is refused until you send again. A `Location` that would put whitespace or a control byte in the request line, or text gori would expand as a token (`$ENV.X`, `$BIND.X`, `§`), is refused with the reason and the tab stays as it was. One press is one hop, and `Ctrl-Z` in the request brings back the request it replaced, with the target it had when the hop moved it. [Redo](/guide/hotkeys/#undo) goes there again.

**Paste a curl command** to start from one: Space → **Paste cURL** (`U`), or the palette, opens a box you paste into, and `Enter` opens each request as a new sub-tab. It reads the command with curl's own meaning of every flag (`-b` is a cookie, `-d` a body, `-u` basic auth, `-G` moves the data into the query), keeps each `-H` line as typed and in order, and leaves out curl's own `User-Agent`/`Accept`, so a request gori exported with **Copy as → cURL** comes back byte-for-byte. Like a shell, `Enter` continues a command that ends in `\` or an open quote. Transport flags (`-k`, `-x`, `-L`, `--resolve`, timeouts) are ignored and named in the status line, since gori sends through its own network settings, and a flag that reads a local file (`-d @body.json`, `-F f=@a.png`, `-T`) is refused with the reason. gori parses the command and never runs it. If the request itself holds a `§…¦exec:…§` marker, which would run a program when you send it, the box names the program and opens the tab on a second `Enter`.

**Ask a GraphQL endpoint for its schema** without typing the query: on a tab that holds a request to the endpoint, `Ctrl-P` → **GraphQL: insert introspection query** rewrites it into a `POST` of the standard introspection query (the one GraphiQL sends) to the same path. The target, the active session slot and every other header stay as they were, each with its own line ending, so the query goes out with the session you are testing. Only `Content-Type` and `Content-Length` are replaced (a `Transfer-Encoding` or `Content-Encoding` is dropped, since the new body goes out as plain JSON), and a GET binding's `query`/`variables`/`operationName`/`extensions` parameters leave the request line. **GraphQL: insert legacy introspection query** drops `subscriptionType` and the directives block for an older server that fails the whole query on a field it does not know. Either is one undoable edit (`Ctrl-Z`), and nothing is sent until you press `Ctrl-R`. A hex, WebSocket, gRPC or SAML tab, or one that still holds several requests split on `%%%`, refuses it with the reason.

**Test a per-request rate limit on GraphQL**: `Ctrl-P` → **GraphQL: multiply operation (batched array)** packs 100 copies of the tab's operation into one batched JSON array, and **GraphQL: multiply operation (aliased)** repeats its top-level field under 100 `aN:` aliases in one document. Only the operation is rewritten, so variables, `operationName` and the headers stay as they were (Content-Length follows the body when auto-length is on). Trim the copies in the editor before `Ctrl-R`. Either is one undoable edit, TUI only. A body that is already a batch, a form or a GET request is refused with the reason, and the aliased form also refuses fragments or several operations.

**Change the method or the body encoding** for a CSRF, content-type confusion, XXE or WAF test without retyping the request: `Ctrl-P` → **Change request method (GET ↔ POST)** turns a `GET` or `HEAD` into a `POST` whose form body is the query, and any other method into a `GET` with a form body moved into the query. The moved bytes go as written, a malformed `%zz` included. **Convert body to JSON**, **…to form-urlencoded**, **…to multipart** and **…to XML** re-encode the body the `Content-Type` names. Form values are percent-decoded going to JSON, a repeated name becomes an array, nested JSON becomes bracket names (`user[name]=x`, `ids[]=1`), a number keeps its digits, and XML is a `<root>` with one element per name. Reading XML, the root element's name is dropped (the way out wraps the fields in `<root>`), and a leaf holding only whitespace reads as an empty value. `Content-Type` is replaced on its own line. With auto Content-Length on, `Content-Length` follows the new body. With it off, both rewrites leave `Content-Length` as you have it, and the status line says so. Every other header stays as it was. `$ENV`/`$BIND`/`$GEN` tokens and `§…§` markers are kept as text, so they still expand at `Ctrl-R`, and a marker stays one field even when it holds `&`, `=` or `%`. On a captured tab whose `§` you never declared as markers (the REQUEST border says so), `§` is an ordinary byte here as it is on the wire. Each is one undoable edit, and nothing is sent until you press `Ctrl-R`. When the body cannot be converted faithfully the status line says why and the tab stays as it was. That covers a chunked or compressed body, a body that does not parse as its type, JSON whose top level is not an object, and a multipart part whose `Content-Disposition` is more than `form-data` and a plain `name` (a file, `filename*`, a backslash escape, any other parameter), or a multipart preamble or epilogue. It also covers XML with attributes, namespaces or mixed content, a value JSON or XML cannot carry, and a token or marker in a multipart part name. So is an escape that would decode into a token (`%24ENV.X`, `\u0024ENV.X`, `&#36;ENV.X`): the source said that `$` was data, so convert it by hand. Moving a body that holds a raw `#` into the query is refused too, since the rest would become a fragment. On a GraphQL tab the decoded pane follows the new body, and closes when the body no longer reads as GraphQL (XML or multipart), so a decoded edit cannot overwrite the converted body. A hex, WebSocket, gRPC or SAML tab, or one that still holds several requests split on `%%%`, refuses them too. `gori run send --change-method --body-as=ENC` and MCP `send_request{change_method, body_as}` apply the same rewrite before sending.

**Encode part of a request in place.** Select text in the REQUEST pane, or in the Fuzzer's TEMPLATE, then `Ctrl-P` → **Encode selection…** lists it as URL, URL (every byte), Base64, HTML and URL-decoded, each with its result. `Enter` puts the highlighted one where the selection was, and `Ctrl-Z` takes it back in one step.

**The diff lays out one-line JSON.** When the response and the original are both JSON and one of them is a single line, `Shift-D` puts each member on its own line first, so one changed field is one changed line. The first row says so. See [`run compare`](/reference/cli/#run-compare) for what is left as it is.

**Send the exact HTTP/2 or HTTP/3 field list** for a request-smuggling or header-injection test the request text cannot spell: with the REQUEST pane focused, `Ctrl-P` → **Edit request as an HTTP/2 field list** opens the request in a new sub-tab as JSON, one `[name, value]` pair per line, plus its `body` (`body_base64` when it is binary). Every pair goes out as one field, in order and as written: a duplicate, late or unknown pseudo-header, a `:scheme` that differs from the target, an uppercase name, a wrong `content-length`, or a CR, LF or NUL inside a name or value, typed as `\r`, `\n` and `\u0000`. `["foo", "bar\r\nTransfer-Encoding: chunked"]` stays one field, where the same text in an ordinary HTTP/2 tab becomes two headers. `$ENV` tokens and `§…§` chains in the request are resolved when the list is opened, and nothing is resolved after that: a `$BIND` or `$GEN` token stays in the list as literal text to replace, and markers, the session slot and auto Content-Length do not apply to this tab. `Ctrl-V` switches between HTTP/2 and HTTP/3. A document that is not a field list is refused with the reason and nothing is sent. The tab is not saved with the project, and gori asks before you quit or leave the project with one open. To keep the list, copy it to a file: [`gori run repeater h2 --fields`](/reference/cli/) sends it over HTTP/2, and MCP `send_request` with `h2_fields` and `http3: true` sends its `fields` over HTTP/3. History records the send as HTTP/1.1 text, which does not reproduce it. Race, minimize, the Fuzzer and the other tools that read a request as text refuse the tab. Hex, WebSocket and gRPC tabs, and one that still holds several requests split on `%%%`, cannot be opened this way.

With a few dozen sessions the chip strip scrolls, and stepping along it with `←`/`→` is slow. Press **`f`** anywhere on the strip and every session is listed, filtered as you type by name, method, path, target host or `#tag`. A number picks the tab with that number. `Enter` jumps to the one you picked. The same list sits behind the **`⌕`** at the strip's left edge. Click it, or reach it with `←` from the first chip. Every workbench strip has both (Fuzzer, Notes, Decoder, JWT, Cookie, Comparer, Miner and Sequencer).

Sub-tabs can also be **marked** for a batch. On the strip, `t` marks the chip under you and steps right, `Shift-T` marks every chip the `/` filter shows, and `Esc` clears the marks before it leaves the strip. A marked chip has a `▌` bar. Marks change what the sub-tab actions act on, and leave the set of actions as it is. History's list follows the same rule:

> the target is **the marks if any are set, else the active chip**

`Shift-T` → `Ctrl-W` closes every open session behind one confirm, `Ctrl-R` sends the marked ones the way you pick on a card (below), `Space` → `d` duplicates them, and `Space` → `g` tags them all with what you type (`t` on the strip marks, and so does the menu's `t`, so tagging keeps its own letter). From a body pane the same rows are one level down, under `Space` → `T` (**Sub-tabs…**). The space menu opened from the strip reads `SPACE · 3 MARKED` and its entries are renamed (`Close 3 sub-tabs`, `Send 3 sub-tabs`). An action that stays single-target says `(cursor)`. The confirm and the send card call out any mark the filter is hiding. Every workbench strip marks and closes this way (Fuzzer, Notes, Decoder, JWT, Cookie, Comparer, Miner and Sequencer), and all of them but Sequencer duplicate too. Only Repeater sends.

**Send several requests together.** Mark two or more sub-tabs (up to 20) and press `Ctrl-R`. A card asks how they go out, and `Enter` takes the first way:

| Pick | What it does |
|---|---|
| `s` **Separately** | Each request goes on its own connection. |
| `o` **One connection** | One after another over one keep-alive connection, in strip order, to test connection reuse. HTTP/1.1 only. |
| `a` **At once** | A synchronized race. Over HTTP/1.1 each request has its own connection and the last bytes are released together. Over HTTP/2 or HTTP/3 they are one single-packet send. |
| `t` **Timing A vs B** | Exactly two sub-tabs: which one answers slower (below). |

Each answer opens in the tab that sent it, and its status shows beside the name on the strip (`▌1:login 200  ▌2:cart 401`) while the tab stays marked. A way the marked tabs cannot use is dimmed with the reason: all but **Separately** need one origin, transport, SNI and TLS preset, no untouched capture carrying `$` tokens beside a tab you wrote or edited, and no `§…§` markers. The card opens on your last pick until the marks change. With one tab or none marked, `Ctrl-R` sends that request with no card. Headless, a race is `gori run repeater race <id> <id>…` ([CLI Reference](/reference/cli/#run-repeater)), and over MCP `race_requests`.

A session saved earlier with several requests in one pane, split on a lone `%%%` line, offers to open each of them in its own sub-tab when you press `Ctrl-R` on it. The original stays as it is.

**Timing A vs B** is a **differential timing** test over the two marked sub-tabs: the earlier chip on the strip is A, the later one B. It asks how many pairs to send (30 by default, up to 500), discards 3 warm-up pairs, then releases A and B together each time the way a race does (HTTP/2 or HTTP/3 single-packet on one connection, HTTP/1.1 last-byte sync on two), so network and server-load noise hits both alike. The verdict is taken on **response order**, not on latency: in how many pairs A arrived after B, with a two-sided sign test that must clear p < 0.01 to name a side. The card reports `A consistently slower`, `B consistently slower`, `no measurable difference`, or `inconclusive` when fewer than 20 pairs had both responses, next to each variant's min/quartiles/max and distribution. A pair where either side errored is dropped. The pair must share one origin and transport, as a race does, and `Esc` cancels a run. Headless it is `gori run repeater timing <idA> <idB>` (`--count`, `--warmup`, `--interleaved` to send A and B one after the other, alternating which goes first, instead of racing them, `--format json`), and over MCP `timing_requests`.

<figure class="tui-shot">
  <img src="/images/tui/repeater.svg" alt="Repeater showing an HTTP/2 request to example.com with the X-Gori-Test header and a 200 response with HTML on the right" width="1206" height="520">
  <figcaption>Edit the request on the left in <strong>Repeater</strong>. Press <kbd>Ctrl-R</kbd> to send it and check the response and timing on the right.</figcaption>
</figure>

Repeater handles more than HTTP/1:

- **HTTP/2** requests are re-sent over a real h2 connection.
- **HTTP/3** requests go out over QUIC. A tab opened from a flow captured over HTTP/3 starts on it, and `Space` `P` `3` (**Protocol…** → **Toggle HTTP/3**) puts any other tab on it or takes it back to HTTP/1.1. The transport chip on the TARGET band then reads `HTTP/3`, and the choice is saved with the session. Turning HTTP/3 on turns HTTP/2 off. `Ctrl-V` still switches HTTP/1.1 ↔ HTTP/2, and pressed on an HTTP/3 tab it goes back to HTTP/1.1. QUIC is always encrypted, so an `http://` target cannot be sent over HTTP/3: the toggle says so when you turn it on, and the send is refused until the target is `https://`. A WebSocket tab refuses HTTP/3 (gori has no WebSocket-over-HTTP/3 client, RFC 9220), and so does a gRPC tab, whose transport is fixed. A send group stays HTTP/1.1 only.
- **WebSocket** repeater opens a handshake (an RFC 6455 `Upgrade:` request over HTTP/1.1, or an RFC 8441 extended `CONNECT` over HTTP/2, whichever the session holds), then replays your messages **one at a time**: each one goes out, the server's answer is drained until the socket falls quiet, and then the next goes out.
- **gRPC** repeater reuses the HTTP/2 engine for framed messages. A unary call (exactly one framed message) exposes its payload for hex editing with `^X`, and, when a descriptor set declares the rpc, for FIELD editing with `␣Pf`: pick a schema-known field, type a value, and the message is re-encoded around it with every other byte copied from the capture ([`.proto` as a lens](/guide/proxy/#proto-schema)). A compressed message (`grpc-encoding: gzip` or `deflate`) is inflated for the form and re-compressed with the same codec when you apply an edit, with the flag kept. The form's status line and the transcript (`re-compressed gzip`) say so, since the octets no longer match the captured deflate stream. `^X` still edits the compressed bytes as captured. With a descriptor set, `Ctrl-P` → **Edit gRPC message as JSON** opens the whole message as proto3 JSON in `$EDITOR` and adds any field the capture lacks. **Add gRPC field** sets or adds one from `path=value` (or removes one with `-path`), by field number when no schema is loaded, and `gori run repeater send --grpc-field` / MCP `grpc_fields` take the same spec ([adding a field](/guide/proxy/#proto-schema)). A 0- or multi-message body is re-sent verbatim. The 5-byte length prefix in front of the message is governed by the `␣Pr:FRAME` toggle on the request card. It is **on** by default in the tab, so an edited unary message goes out well-formed and the origin accepts the call. Turn it **off** to send the captured prefix in front of your edited payload. A prefix that disagrees with its payload is a standard gRPC parser test. Headless the default is the other way round: `gori run repeater send` (MCP `send_request`) sends the prefix as captured unless you pass `--reframe-grpc` / `reframe_grpc: true`.
- A **decode** mode re-encodes edited SAML / GraphQL payloads on send. (To decode or edit a JWT, send it to the [JWT](/guide/jwt/) tab. The Decoder's `jwt-decode` only reads one.) Undoing an edit in the SAML pane sends the captured parameter byte for byte.
- On a **SAML** tab, `Ctrl-P` → **SAML: signature-bypass variants** lists the [variants of `gori run saml`](/reference/cli/#run-saml) and puts the one you pick into DECODED. Type the user to forge in **NameID** first: with it empty, the forged copy names the original user and a login proves nothing. A variant that does not fit the response is dimmed and says why. Nothing is sent until `Ctrl-R`, and `Ctrl-Z` takes the pick back. The next pick starts from the original again and replaces what you changed in the last variant, so to test a user held in an attribute, edit each variant after picking it.

On WebSocket the one-at-a-time order matters. A script whose third message depends on the answer to the second replays correctly only if gori waits in between, and the transcript then reads in wire order. Three things follow from it:

- **A run costs at least one quiet gap per message** (three seconds of server silence, by default). A long script against a server that answers nothing is the slow case.
- **gori stops when the peer does.** If the server sends a `CLOSE`, or the connection ends, the rest of your script is not sent. RFC 6455 forbids data frames after a `CLOSE`. The result says how many of your messages went out.
- **A `CLOSE` *you* wrote does not stop it.** Sending data after your own `CLOSE` is a protocol test, and Repeater lets you run it, as it does an unmasked frame, a lone continuation, or a length header that disagrees with its payload.

Scripted sends can opt into `permessage-deflate`. In the TUI Repeater, choose **Toggle WebSocket compression** under **Protocol…** (this tab only). On the CLI use `gori run repeater send ID --ws-deflate` or `gori run fuzz … --ws-deflate`. On MCP pass `ws_deflate:true` to `send_websocket` or `fuzz_start`. The server must accept `server_no_context_takeover`, and each message is compressed independently. If it declines compression, messages remain plain. This option applies to scripted exchanges, not persistent live sessions. The TUI Fuzzer currently has no WebSocket message-script UI.

Plain TEXT/BINARY messages are compressed when negotiated. Explicit frame shapes (including `rsv=0`, FIN or a declared length) remain verbatim, and control frames are never compressed. Replies are reassembled and inflated for the transcript and Fuzzer matchers, with wire RSV1 retained and `compressed:true` on decoded JSON transcript rows. The handshake note reports negotiation. Decoding shares the 8 MiB WebSocket receive budget and stops after 64 DEFLATE streams per message to bound CPU as well as expanded size.

The capture proxy still disables compression by default. A Match & Replace head rule can restore the extension offer, but a session captured that way holds the extension-encoded bytes. Such shaped frames are replayed as recorded rather than automatically recompressed.

#### A live session {#websocket-live-session}

The scripted replay above re-dials for every message. To keep one socket open and talk on it the way Burp's WebSocket Repeater does, turn on **Live session (keep open)**, under `Space` → `P` **Protocol…** as **Live session** (`o`). It is a sticky toggle on the handshake. With it on, `^R` connects once and holds the socket open instead of running the script. The MESSAGES list on the left is the composer: `↵` sends the line under the cursor, and `^R` sends every line in order. Each line it sends is marked `✓ ss.mmm` at its right edge. The right-hand TRANSCRIPT streams both directions as the frames arrive, each row `ss.mmm → …` for what you sent and `← …` for what the server pushed, with `↺` on a heartbeat gori answered for you. The MESSAGES title shows `● LIVE` and the TRANSCRIPT title `● open <duration>` while the socket is up, and the status bar carries the URL, `↑sent ↓recv` and the duration. `Ctrl-P` → **Send WS message as binary (hex)** sends the cursor line as a binary frame, the line read as hex.

Toggle **Live session** off to disconnect (gori sends a `CLOSE` and hangs up), and closing the sub-tab, leaving the project or quitting all close the socket too. **Engine.IO heartbeat** (`Space` → `P`, then `b`) answers the server's Engine.IO ping (`2`) with a pong (`3`) for the duration of the session, so a long-lived socket is not timed out by a missed app-level heartbeat. It is off by default and takes effect at the next connect. The transcript is held in memory only and capped: a long session drops its oldest rows, and the transcript says how many. Like every Repeater WebSocket send, nothing of it is written to History.

Replay from the command line, optionally against a new target, or keep a WebSocket session open with `repeater ws`:

```bash
gori run repeater <flow-id> --target https://staging.example.com --diff
gori run repeater ws <repeater-id> --engine-io --for 30s
```

## Environment Variables

Outbound requests carry three kinds of token, told apart by their namespace:

| Token | Resolves from | When |
|-------|---------------|------|
| `$ENV.KEY` | env vars, global or per-project | at build time, before the request is framed |
| `$BIND.NAME` | a [session binding](/guide/proxy/#session-bindings) an extract rule filled | at send time, out of the active identity's table |
| `$GEN.NAME` | a built-in value generator | at send time, once per outbound request |

Tokens stay as literal text in the editor and expand only on the way out: in Repeater, the Fuzzer, the Miner, Intercept forwards, `gori run`, and MCP `send_request`. In a Repeater request opened from a capture, or a message held at Intercept, a token the captured bytes already carried is sent as it was. Only the ones you type expand. This holds when the request goes on to the Fuzzer, the Miner or the Sequencer, or comes from Evidence, a Fuzzer or Miner result, or a JavaScript endpoint in the Sitemap.

`GEN` provides the values commonly needed while probing a target, without a Decoder chain:

| Token | Output |
|-------|--------|
| `$GEN.UUID` | UUID v4 |
| `$GEN.RANDOM` | cryptographically secure unsigned 64-bit integer, in decimal |
| `$GEN.RANDOM_HEX` | 128 cryptographically secure random bits, as 32 lowercase hex characters |
| `$GEN.TIMESTAMP` | Unix time in seconds |
| `$GEN.TIMESTAMP_MS` | Unix time in milliseconds |
| `$GEN.ISO8601` | current UTC time in RFC 3339 form, with milliseconds |
| `$GEN.USER_AGENT` | a real desktop browser User-Agent (Chrome, Edge, Firefox, Safari), drawn at random from a list built into gori, so two sends can get the same one. On an `https`/`wss` request whose TLS preset is `chrome`, `firefox` or `safari` (the send's own, or the destination's `outbound_tls` rule), it draws only from that browser, so the header agrees with the handshake. It contains spaces, so use it in a header, not the request line |
| `$GEN.USER_AGENT_CHROME` | the same, narrowed to Chrome and Edge, to pair with the `chrome` TLS preset |
| `$GEN.USER_AGENT_FIREFOX` | the same, narrowed to Firefox, to pair with the `firefox` TLS preset |
| `$GEN.USER_AGENT_SAFARI` | the same, narrowed to Safari, to pair with the `safari` TLS preset |
| `$GEN.TOTP` | the current RFC 6238 one-time code for the secret in the env var `TOTP_SECRET` |

To draw from your own list instead, open **Settings → Variables → User-Agents** (or `Ctrl-P` → **Settings: User-Agents**) and enter one User-Agent per line, or run `gori settings user-agents --set FILE` (`-` reads stdin, `--reset` goes back to the built-in list). Your list replaces the built-in one. A family name with none of your lines, for example `$GEN.USER_AGENT_SAFARI` with no Safari line, still uses the built-in family. Under a browser TLS preset, the plain `$GEN.USER_AGENT` uses your lines of that browser, or all of your lines when you listed none of it. `gori settings user-agents` prints the list in use, and MCP `list_env` reports whether it is yours.

`$GEN.TOTP` lets a login that asks for a second factor be replayed, including a [session slot's refresh steps](/guide/authorize/#refreshing-a-slot). Set `TOTP_SECRET` to the test account's secret in one of two forms. The base32 secret an authenticator app shows (letter case and spaces do not matter, and padding may be left off) means SHA1, 6 digits and 30 seconds. The `otpauth://totp/…` URI behind the enrollment QR code applies its own `digits`, `period` and `algorithm` (SHA1, SHA256 or SHA512). Prefer the global layer, because a project export carries the project's env vars. When the var is unset or does not parse, a Repeater send, `gori run send`/`repeater`, MCP `send_request` and a refresh step whose HTTP request carries the token are refused before they dial, with a message that names the var and never its value. MCP `list_env` reports the same reason as the generator's `unavailable`. Elsewhere (the other tools, a WebSocket message, a session slot's header) the token goes out as text. A code stays the same for its period, so a server that rejects a reused code fails a second login inside one period. The code depends on this machine's clock. A wrong secret or a skewed clock fails every refresh. Automatic refresh stops after three failures in a row, but a target that locks the account sooner can lock it first, so run the refresh by hand once before arming **refresh before**. `TOTP_SECRET` itself never expands as `$ENV.TOTP_SECRET` (only `$GEN.TOTP` reads it), and MCP `list_env` never returns its value, even with `include_sensitive`.

The same generator name used more than once in one request has the same value. The next request mints again. Generators run only for operator-authored request text at the final send seam. Captured evidence and Fuzzer payload bytes remain literal.

Define env vars in two places (project wins on a key collision):

| Layer | Where |
|-------|-------|
| **Global** | Settings (`Ctrl-,`) → **Variables** → **Env**, `Ctrl-P` → **Settings: Env**, or the `env` section of `settings.json` |
| **Project** | **Project** tab → **ENV** pane (`a` add, `e` edit, `d` delete) |

The namespace is uppercase and case-sensitive. The name after the dot is `A-Z a-z _` followed by `A-Z a-z 0-9 _`. The sigil is `$` by default (changeable via **Settings → Variables → Prefix** for all projects, or `env.prefix` in settings). The namespace spelling cannot be changed.

Anything else that starts with the sigil is a byte. A GraphQL variable (`$id`), a MongoDB operator (`$ne`), an OData option (`$filter`) and a JSON Schema keyword (`$ref`) are not references and need no escape. Paste that body and send it as written. To send the text of a token, double the sigil: `$$ENV.KEY` sends `$ENV.KEY`, `$$BIND.NAME` sends `$BIND.NAME`, and a bare `$$` is two literal bytes. Each pass consumes only its own escape, so `$$BIND.NAME` survives env expansion and `$$ENV.KEY` survives the binding pass.

The rule that a bare `$NAME` is a byte covers request text (a body, a header, a payload you pasted). It does not hold in a [Match & Replace](/guide/proxy/#match-replace) replacement, which exists only to inject a value. A bare `$NAME` there that names a known env var, extract rule or claimed session binding marks a rule written for the old grammar, so gori **does not apply that rule** and writes an event naming the re-spelling. Fix it to `$ENV.NAME` / `$BIND.NAME`, or write `$$NAME` if you meant the literal text.

An unknown token stays visible as literal text wherever a request is *shown*. The editor keeps what you typed, and the highlighter marks an unregistered token differently from a registered one. An `$ENV.KEY` that resolves to nothing in a request you wrote is not sent. The Repeater, the Fuzzer, the Miner, the Sequencer, `gori run send`, `gori run repeater` and MCP `send_request` refuse it before they dial and name the token. That covers the URL of `gori run send` and `send_request{url}`, and the `-H`/`-d`/`--path` you add to a replay. Set it, or drop the token. Discover's custom headers, WebSocket messages and minimize do not check it yet. A capture replayed as captured sends its tokens as they arrived. So does a Repeater session that still holds the unedited bytes it was seeded with, on every surface that replays it (send, race, timing, minimize, the Fuzzer, retest, macros and refresh steps). A header, cookie or path you add to such a send still resolves its own tokens, unless the capture carried the same name. Once the session is edited, it is a draft. A race or timing group sends every member one way, so it is refused when it puts a draft beside an untouched capture whose bytes would change. A target or SNI is refused with any token that does not resolve, and a session slot's header never expands `$ENV` (see [Authorize](/guide/authorize/)).

A Repeater session's **target** takes tokens as well, and so does its `Host:` header, so a backend whose host or port changes between runs needs one env var instead of an edit in every tab. Set `BASE` to `127.0.0.1:41873`, point each session at `http://$ENV.BASE` with `Host: $ENV.BASE`, and change `BASE` when the server moves. The target resolves on every send, from the TUI's TARGET card, `gori run repeater` and MCP `send_request`. Saving such a target (`gori run repeater create`/`update --target`, MCP `create_repeater`/`update_repeater`) checks only the scheme and host it spells literally, so `ftp://$ENV.BASE` is refused there, but the var may stay unset, or hold a placeholder, until you send. The send then refuses a value that is not a host. In a shell, single-quote it (`--target 'http://$ENV.BASE'`) so the shell does not expand it first.

```http
GET /api/me HTTP/1.1
Host: api.example.com
Authorization: Bearer $BIND.SESSION
X-Api-Key: $ENV.API_KEY
```

Values that appear in captured traffic can be masked back to their token when copying or displaying, so secrets stay as tokens.

### Bare syntax, and the automatic upgrade

The namespaced spelling is the grammar. A project written before namespaces existed is re-spelled automatically the first time it opens, in the TUI, in a `gori run …`, or in a `gori mcp` server, whichever gets there first:

- Repeater drafts and their WebSocket frames, Fuzzer templates, Miner and Sequencer requests, rewrite-rule replacements, session-slot headers, and the tokens a masking pass wrote into issue titles and notes.
- **Captured evidence is left as it was.** A capture expands nothing, so its `$id` is a byte the origin sent.
- A backup of the database is written beside it first (`gori.db.pre-namespaced-<timestamp>`), and the run that does the work prints one line per project saying how many tokens moved and where the backup is. Global rewrite rules live in `settings.json` and are re-spelled by the same start, with a `settings.json.pre-namespaced-<timestamp>` copy. A global rule that names a *project* var or an extract rule is named for you to fix by hand, since it applies to every project and cannot be re-spelled from inside one.

```bash
gori settings env-syntax        # print the grammar in force, and where it came from
gori settings env-syntax bare   # opt out
```

That command is the only switch. No TUI key sets the grammar.
A TUI session or a `gori mcp` server
that is already running follows the switch on its own. It picks up the new grammar, re-spells
the project it has open, and says what it did (a notification and an ACTIVITY row in the TUI, a log
line for MCP).

`env.syntax = bare` is the opt-out: bare `$KEY` for an env var, bare `$NAME` for a binding, `$$` for a literal `$`. Each project re-spells itself back the next time it opens, escaping a literal `$NAME` that would otherwise start resolving. Bare is ambiguous. A GraphQL `$id` in a body collides with an env var named `id`, and the escape and `--verbatim` handle that. Generators have no bare spelling, so `$GEN.UUID` remains literal under the bare grammar. The rest of this documentation spells tokens the namespaced way. On a bare install, read ENV and BIND tokens without the namespace (`$KEY`, `$NAME`).

## Fuzzer

The Fuzzer is an Intruder-style engine: mark positions in a request, attach payload sets, and send the matrix of requests while matching on the responses.

<figure class="tui-shot">
  <img src="/images/tui/fuzzer.svg" alt="gori Fuzzer tab with a request template showing highlighted marker positions, a payload-set config pane, a results table of sent requests, and a distribution sidebar" width="1206" height="664" loading="lazy" decoding="async">
  <figcaption>The <strong>Fuzzer</strong>: <code>§…§</code> markers in the template, payload sets and mode in CONFIG, a live results table, and a status / size distribution sidebar.</figcaption>
</figure>

### Attack Modes

| Mode | Behavior |
| ------ | ---------- |
| `sniper` | One position at a time, cycling a single payload set (default) |
| `batteringram` | The same payload in every marked position |
| `pitchfork` | Parallel sets: payload *n* from each set together |
| `clusterbomb` | Every combination across all sets |

The first two take one payload set. The last two take one per marked position: the first set in CONFIG goes to the first position, and so on. `⇧K` and `⇧J` on a set move it up or down, which changes the position it feeds. Pass more sets than the mode consumes and gori says how many it will not draw from, and how to use them, before the run starts. Two wordlists under the default `sniper` sweep the first one into every position.

### Positions and Payloads

Mark positions with `§…§` markers in the request, or let gori place them automatically. To mark any other value, select it and press `Space` → **Insert marker**: `id=5001` becomes `id=§5001§`. With nothing selected it drops a single `§` at the cursor, and a second one closes the region. Payload sets can be a built-in preset (`sqli`, `xss`, `traversal`, `format-string`, `bad-strings`, `command-injection`, `cache-delimiters`) for a fast start with no file, a wordlist (a file, or the name of a list in the [catalog](#wordlist-catalog)), an explicit list, a numeric range, N empty (null) payloads, or brute-force character sets. A run whose only sets are null payloads needs no position: it sends the request as it stands N times, which is how you [read a rate](#matching) off a target whose answer varies. A preset can merge an extra file (built-in first, de-duped), and composes with any other set. Processors let you transform each payload on the way out: prefix/suffix, URL/base64/hex encoding, case folding, hashing, or a regex replace.

A marker is no use inside a gRPC message. See [Sweeping a gRPC Field](#sweeping-a-grpc-field), where the position is a schema-known field.

A single marker can also carry a Decoder chain of its own. Put the cursor inside it and press `Ctrl-Q` to open the chain editor, which previews the marker's value through each step before you send (an `exec:` step is withheld from the preview and runs only on send). Anything you [saved in the Decoder library](/guide/decoder/#building-a-chain) can be called there by name, so a saved chain is one word in a marker: `§admin¦myenc > url-encode§`. Repeater markers work the same way in the TUI tab. Only the tab renders markers on send. `gori run repeater send`, MCP `send_request` and a retest step **refuse** a session whose `§…§` the tab would render. Remove the markers before sending from there, sweep the marked request as a Fuzzer template (`gori run fuzz --request=FILE`, `fuzz_start{template}`), or pass `--verbatim` / `verbatim:true` to say the stored bytes are the message. A `§` the capture carried is untouched. The tab leaves it inert and every surface replays it byte-exact. Marking a value in that tab makes the capture's own `§` live too. If one of them would run a command (`§x¦exec:…§`), the send is refused and names the command until you open that marker's chain with `Ctrl-Q` and press `Enter`.

### Wordlist Catalog

Lists you reuse live in one place, `wordlists/` under `GORI_HOME` (`~/.gori/wordlists` by default). Every file there is a **named list**, and a name works anywhere a wordlist path does, from any working directory: `gori run fuzz -w common.txt`, `gori run mine --wordlist common.txt`, `discover --wordlist`, `cookie --crack --wordlist`, the Wordlist payload set in the Fuzzer, and the `wordlist` argument of the MCP `fuzz_start`, `mine_start`, `discover_start` and `cookie_crack`.

- **Resolution.** A value with a `/` in it is a path and is opened as given. A bare name is looked up in the current directory first, then in the catalog, so a local file wins over a saved list of the same name. A bare name found in neither place is refused as not found. `fuzz -w` and Cookie cracking also say the two places they looked.
- **Names.** Letters and digits of any script, `_`, `.`, `+`, `-` and inner spaces, at most 200 bytes, never starting with `.` or `-`. A name is a file name. Nothing that can leave the directory is accepted, and `gori` refuses to write through or over a symlink you keep there.
- **The bytes are never normalized.** A list is the raw file. A blank line and a line starting with `#` are payloads to the Fuzzer, while the Miner and Discover keep reading those two shapes as formatting, as they do for a path. Saving keeps every line as given.
- **Managing lists.** `gori run wordlist` lists, shows, saves, renames and deletes them (see the [CLI reference](/reference/cli/#run-wordlist)). In the TUI, `Ctrl-S` in the List payload editor saves the values as a list, the Wordlist type's blank-field dropdown offers your favorites, recents and the catalog (by name), and `w` on the Target → Params sub-tab saves the listed parameter names into it. Agents use `list_wordlists`, `get_wordlist`, `save_wordlist`, `rename_wordlist` and `delete_wordlist` (the [MCP guide](/guide/mcp/) lists them).
- **Safe by default.** Listings and `show` never print a list's values (a list can be a credential list). `gori run wordlist show NAME --head N` and MCP `get_wordlist{include_values:true}` print them, and both are bounded. Saved lists are owner-only (`0600` in a `0700` directory), written atomically, and never replace an existing list unless you say so (`--overwrite`, `overwrite:true`, or a second `Enter` in the TUI). Listing a multi-GB list costs a `stat`. A line count reads at most 32 MiB.
- **Not a project feature.** The catalog is global, and a project never inherits a list. A list is used only when you name it. Contents are newline-delimited text, with no descriptions or tags.

```bash
# a list saved once, used from anywhere
gori run sitemap params --host api.example.com --format names | gori run wordlist save api-params.txt
gori run mine 42 --wordlist api-params.txt
```

### Payloads from the Project

The project already holds the target's own vocabulary: the parameter names its endpoints take, the values its clients send, the paths it serves, the endpoints its JavaScript points at, the tokens your extract rules pull out. A **project payload source** turns a slice of that into a set without a wordlist file to write first. It has two parts: a [QL query](/reference/query-language/) that picks the flows, and a **projection** that turns them into values.

```bash
gori run fuzz 42 --auto --payload-from 'host:api.example.com param-values'
gori run mine 42 --payload-from 'host:api.example.com param-names'
```

| Projection | Values |
| ---------- | ------ |
| `param-names` | Parameter names of the selected requests (a JSON member contributes its leaf name) |
| `response-names` | Field names the selected flows' JSON responses return (leaf names only; an id-like key is left out) |
| `param-values` | Parameter values, decoded once (`hello%20world` is `hello world`), so a query or form position encodes them exactly once |
| `path-segments` | Request-path segments as captured (percent-encoded, which a path position takes raw) |
| `js-endpoints` | Endpoint paths found in the selected flows' JavaScript. It reads what `gori run sitemap js --scan` stored and scans nothing |
| `extracted` | Values your stored [extract rules](/guide/proxy/#session-bindings) pull out of the selected flows' stored responses (`extracted:NAME` for one rule): the rule's host glob and condition apply as they do live. Needs the sensitive opt-in |

The descriptor is `<QL> <projection>`. The last word is the projection, and everything before it is the query (quote a value containing spaces, as QL always asks). A lone projection reads every flow. It reads the project and sends nothing. A source is built unresolved, and the plan builder reads the project once, the same way on every surface, so the request count in the preflight and the confirm is the resolved size.

- **The selection is strict.** A field QL does not have (`methd:GET`), a term QL would silently drop (`status:>=oops`, which would otherwise select the whole host) and a regex that cannot compile are refused, naming the term.
- **Bounded and reproducible.** It reads the newest 2000 flows, keeps at most 10,000 distinct values within an 8 MiB budget, skips a value over 4096 bytes and counts it. The order is newest flow first and first sighting wins, so the same project and options give the same list. The report says what ended a read short. `--payload-from-max-flows` and `--payload-from-max-values` raise the first two. `js-endpoints` is one read of the stored references, so `--payload-from-max-flows` does not apply to it and its value cap tops out just under 50,000 (the report names the cap it applied).
- **Secrets stay out by default.** Only the request's own inputs (query, form, multipart, JSON) are read. Cookies and headers need `--payload-from-locations`. A value the project's redaction policy would mask (a credential-named field, a JWT or key shape, a JavaScript endpoint with a token in its path) is withheld and counted. A parameter name is never withheld. `--payload-from-sensitive` (MCP `include_sensitive`) is the opt-in. It is reported on the run, and `extracted` refuses to run without it. The live session-binding table is never read. `extracted` re-applies the stored rules to stored responses and stores nothing.
- **Values are kept as captured.** Nothing is trimmed or filtered. A value holding CR, LF or NUL is kept and counted in the report (`framing_values`), and each position handles it by its own rule: query and form positions percent-encode it, a path position takes it raw.
- **An empty source is refused.** The message says why: no flow matched, nothing of that kind was in them, or everything was withheld as sensitive.
- **Where it works.** `gori run fuzz` and `mine` take a repeatable `--payload-from`, with `--payload-from-sensitive`, `--payload-from-locations` and the two caps applying to every source. A run with no `--flow`/`--project`/`--db` has no project to read and says so. MCP `fuzz_start` takes `{"payload_from": "<QL> <projection>"}` in `payloads`, with `include_sensitive`, `locations`, `max_flows`, `max_values` beside it, and `mine_start` takes `payload_from` plus `payload_from_*`. The Fuzzer's **Project** payload type asks for the query, the projection and the opt-in (off) and reads the project when the run starts. The run says what each source read, and never returns a value: `payload_sources` in the MCP reply, one `payload-from:` line on stderr, the run-start line in the TUI.
- **In the Miner** a source must be `param-names` or `response-names`, and its names are tested in a fixed order: your explicit `--name`s, the project's names, the built-in list, then `--wordlist`, each name once at its first position. The TUI Miner popup has no text field and seeds a mine automatically: first the fields this endpoint's own JSON responses return and the request does not send, then the names its origin's other endpoints carry. Headless, `--payload-from` lets you choose the slice yourself.
- **To look for mass assignment**, mine the write request with the fields a read returns: `gori run mine 42 --payload-from 'path:/api/me response-names'`. If the server binds a field such as `role`, the mine has changed it, so use a test account.
- **Keep one for later.** `gori run wordlist save NAME --payload-from '<QL> <projection>' --project NAME` (MCP `save_wordlist{payload_from}`) saves the result as a list in the [catalog](#wordlist-catalog). It leaves out a value with a line break (a file holds one value per line) and counts it.

This first version reports provenance per source (which query and projection, how many flows and values) and not per value.

### Matching

Filter results with ffuf-style matchers and filters on status, size, words, round-trip time (`--mt`/`--ft`, in ms, for time-based blind payloads), and body regex (headless also line count with `--ml`/`--fl`, a response-head substring with `--mh`/`--fh` and gRPC status with `--mg`/`--fg`), plus auto-calibration to drop noisy baselines. Auto-calibration samples the target several times before the sweep and compares each response against every sampled shape, widened by the jitter those samples showed, so a page carrying a per-request id or timestamp calibrates out, while a target whose samples were identical is still compared exactly. Matched responses are highlighted. In the TUI, a rule you edit after a run applies to the next run. Until then the RESULTS border says `rule changed`, because the hits on screen still answer the old rule.

A response as large as a sample still stays when it says something else. A word every sample had is missing, so `Invalid password` stands out from `Invalid username`. Or it sets another cookie, adds or lacks a header, changes its `Content-Type`, redirects elsewhere, or ends a gRPC call with another status. What the samples already disagreed on is not compared. One header keeps at most five rows, because a load balancer may add it at random. `--mh` lists every row that carries it.

Auto-calibration ignores a payload the page merely echoes, with one exception. When a payload holds a `<` or a `"` and an HTML, XML or SVG response gives it back unescaped, the row stays, because that echo is the finding. An escaped echo, an echo in JSON or plain text, and a payload the page contains anyway are still dropped. Headless, the run summary says how many rows auto-calibration dropped and how many it kept for this reason (`calibrated_out` and `raw_echoes_kept` in MCP).

**One slow answer is named.** When the slowest row took at least a second longer than the run's median and at least five times as long, the headless summary ends with a line such as `slowest: #12 25.0s (median 40.0ms), payload 1 AND SLEEP(25)`. The TUI puts the same row right after the sent count in its closing notice. A send that timed out counts, and a run with fewer than five answers has no such line. It is a fact about the clock, so re-send the row before you trust it. MCP `fuzz_status` and `fuzz_results` carry the same row as `slowest`.

**A long run shows its time.** After a few seconds the RESULTS header adds how long the run has been going and about how long is left at its average pace so far, such as `running 1200/5000 · 3 hits · 12s, ~38s left`.

**A streamed LLM reply is matched as reassembled text.** A completion streamed as `text/event-stream` arrives as SSE deltas, so a word can be split across two events and never appear in the body. The body regex (match, filter and stop-on) is therefore also applied to the reassembled reply: the text, then each tool call's name and arguments, as the model wrote them. The body is still matched as it arrived, anchors included. Extractors read the body only.

**A target whose answer varies is judged by a rate.** A model can answer the same request differently each time, so one send proves little. Repeat the request with N empty payloads (`--null=20`, MCP `{"null": 20}`, a **Null** set in the TUI), set a matcher, and read hits against sends: `7 hit` in the TUI's RESULTS header, the rows marked `matched` in `gori run fuzz`, and `matched` beside `sent` in MCP `fuzz_status`. **Group by shape** shows how many distinct answers came back.

To read values out of every response, add **extractors** (**Display… › Extractors…** on the RESULTS pane). Each one is a [History column](/guide/proxy/#columns) descriptor, `[LABEL=]kind:selector` (a header, a cookie, a JSON path, a regex capture or a byte range of the response), and draws its own results column after `time`, with the full value at the top of the response detail. A saved run keeps its extractors, so reopening it shows the same columns. Headless they are `--extractor=SPEC` (repeatable) and MCP `extractors`, at most 8. The older single capture regex (`--extract`, MCP `extract`) is extractor 0, labelled `extracted`. The request side (`req:`) is refused, since a fuzz row's request is the template plus the payload. MCP shows a cookie or credential-header extractor as `[REDACTED]` unless `include_sensitive:true`.

The ADVANCED card also holds the run-shaping rows. **Stop after N hits** and **Stop on (DIM:SPEC)** end a sweep early once the matchers have hit N times or a response meets one condition. A run that stops this way ends `condition_met` rather than `stopped`. **Keep interesting only** makes a saved run keep just the matched rows and the ones carrying a fault (a send error, a marker chain that failed, a re-send, a truncated response) or the stopping row. **Max requests** caps the true wire count. Headless these are `--stop-after-matches`, `--stop-on`, `--keep` and `--max-requests`. See the [CLI Reference](/reference/cli/#run-fuzz). Every send also counts against the project's [request budget](/reference/config/#per-project-overrides) when one is set, and a run that spends it ends `budget_exhausted` (the TUI summary says `request budget exhausted — partial run`).

### Grouping Results by Response Shape

A 10,000-row sweep is usually a handful of distinct answers. **Group by shape** (`Space` → `Z` **Display…**, then **Group by shape**) turns the RESULTS list into one row per answer: its size (`▸×1204`), then a representative result (the lowest-index one) with its status and metrics. Rows share a shape when they are the same answer whatever payload produced it: a reflected payload (as sent, HTML-escaped in any of the common quote spellings, percent-encoded or JSON-escaped), numbers, ids, hashes, timestamps and whitespace are normalized away, and so are headers that change per response (`Date`, `ETag`, request ids, `Content-Length`). Identical responses stay together even when a payload such as `admin` is also a word the page always shows. The status, gRPC status, WebSocket close code, a truncated or timed-out capture, a set cookie, a redirect target and the body's words are not, so two `200`s of the same length with different bodies stay apart, and a timeout never groups with a short `200`. A failed send groups by its kind (refused, timeout, TLS, reset, blocked by scope). `→` opens a cluster to its members, `←` folds it (from a member too), **Cycle sort** (`Space` → `o`) orders clusters rare first, largest first or by first appearance, and the matched-only lens keeps the clusters holding a hit. Past 4,096 distinct shapes, new ones stay ungrouped, and the RESULTS border counts them (and the hits among them). Counts cover the whole run, including rows past the display window and every stored row of a reopened run. Grouping never changes a row, its index or its match verdict.

The same clusters are on the headless surfaces: `gori run fuzz show RUN_ID --clusters` (and `--cluster ID` for one cluster's results) for a saved run, and `fuzz_results{clusters: true}` / `get_fuzz_run{clusters: true}` over MCP. A cluster id belongs to its run. The same answer usually gets the same id in another run, but it can differ when a payload is also a word of the page, or when another version of gori made the run.

### Filing a Result as an Issue

Select a row in RESULTS, or open its detail, and choose **Link…** (`Space` `L`). The card reads `LINK RESULT #17 TO`. `+ New issue…` opens the issue form with the request line as the title, the host, and the payload in the notes. An existing issue takes the result as one more piece of evidence, and a note can link it too.

A Fuzzer result is not a History flow. gori writes its request and response to History (`src:fuzzer`) when you save the issue or pick the issue or note, and freezes a copy on an issue. Leaving the card or the form writes nothing, and linking the same row again while the run is open uses the same flow. The Fuzzer session is linked beside it.

Some rows have no exchange to keep: a request gori held back (scope, budget or a failed macro), a WebSocket session, a run that did not keep its requests, or a row too large or too old for the display window. **Link…** then attaches the session alone and says why. From the other panes, the sub-tab strip and the tab bar it always means the session.

With **Follow redirects** on, a row holds the payload's request and the last redirect's response. The issue notes and the History flow say so.

### Saving and Reopening Runs

During a TUI run, gori writes every result to a private temporary SQLite spool while the pane keeps a bounded display window: at most 5,000 rows and 64 MiB of dynamic result data. The newest rows remain interactive. An individually oversized row is shown as metrics only. If even its payload/error text exceeds the window, the display truncates and labels those fields and disables Send to Repeater/Comparer. The spool still holds the complete row. It is owner-only, cleaned in small background transactions when a run is discarded, and removed when the project closes. A spool failure never stops outbound traffic. It only makes that run unavailable for permanent saving.

After a non-empty run finishes and its spool is complete, press **`Shift-E` in READ mode** to save every spooled row permanently in the project. An uppercase `E` still types normally while you are editing. Saving uses row- and byte-bounded background batches, and the status line and Jobs panel report success or failure. Repeating the shortcut does not create a duplicate. A failed project copy retains its temporary spool for retry. Quitting or leaving the project asks first while a run with matches is unsaved.

Reopening a project restores the latest successfully saved run for its initially selected Fuzzer session. Other Fuzzer sessions restore lazily on first selection. Restore reads only the newest 5,000 rows / 64 MiB into the pane and labels it `showing N`. The complete archive remains available through paged CLI/MCP readers. Active, partially failed, and legacy incomplete snapshots are never restored automatically. Open **Run history** (type it into `Ctrl-P`) to choose an older current-format run. `Enter` loads it and `d` deletes it. The list also holds the runs an agent or `gori run fuzz save` stored, with their target. Such a run opens in a tab of its own, on the first request it sent. The sub-tab close action (`Ctrl-W`) is labelled **Delete session + runs**: it permanently deletes the session, its temporary spool and every saved run after confirmation. Cancel to keep the session and its saved history.

The headless and agent surfaces use the same permanent store:

```bash
gori run fuzz save 42 --auto --preset sqli
gori run fuzz list
gori run fuzz show RUN_ID
gori run fuzz show RUN_ID RESULT_INDEX --format json
gori run fuzz delete RUN_ID --yes
```

The ordinary `gori run fuzz …` command remains ephemeral. Over MCP, pass `save_results: true` to `fuzz_start`, then use `list_fuzz_runs`, `get_fuzz_run`, and `delete_fuzz_run`. Permanent runs are separate from History flows: `--record-history` / `record_history` still controls whether individual sends also appear in History.

### What "verbatim" turns off

`--verbatim` (MCP `verbatim: true`) means the same thing on the Repeater and the Fuzzer: the socket gets the bytes you wrote. `--no-update-content-length` (MCP `update_content_length: false`) is the Content-Length subset, the switch for a CL / CL-TE desync payload that still uses `$ENV`/`$BIND`/`$GEN`. One axis separates them, the `$VAR` row:

| What gori would otherwise do | `--verbatim` | `--no-update-content-length` |
| --- | --- | --- |
| recompute / insert `Content-Length` | off | off |
| expand `$ENV` / `$BIND` / `$GEN` (and refuse an unresolved one) | off (left literal) | on |
| promote a bare-LF head line to CRLF | off | on |
| lowercase an HTTP/2 or HTTP/3 field name | off | on |
| add `chrome` client hints | off | on |

The session slot's header overlay still applies under both, and the URL of a `send_request{url}` still expands. Those are the request's destination, not its bytes. `spec/verbatim_semantics_spec.cr` pins this table.

### Framing a Sweep

`Content-Length` is recomputed after every payload is spliced in, and one is added when the template carries a body but declares no length, so an ordinary sweep stays self-consistent. `--no-update-content-length` (MCP `update_content_length: false`, or turning off **Auto Content-Length** on the Fuzzer's ADVANCED card) turns both off for a CL / CL-TE desync test, where the length must disagree with the body. `--verbatim` (MCP `verbatim: true`) goes further, as on the Repeater: the template is sent as written, with no token expansion (`$ENV.KEY`, `$BIND.NAME` and `$GEN.*` stay literal and `$$` is not consumed), no bare-LF promotion, no client hints and no HTTP/2 or HTTP/3 field-name lowercasing, so the `§…§` splice is the only change a payload makes. The TUI Fuzzer has no such toggle yet.

The added length matters. An HTTP/1.1 request body has no close-delimited form, so the origin reads a body with neither `Content-Length` nor a chunked `Transfer-Encoding` as a **zero-length body**. The payloads go out unread while every row still reports a status. When `--verbatim` leaves a template in that shape, gori warns before the first send.

A gRPC template carries a second length declaration (the 5-byte prefix in front of each message), and it gets the opposite default: gori leaves it as the payload left it, and says so once at the end of the run (`2 of 3 requests left it stale`, `grpc_stale_prefix` in MCP `fuzz_status`). That suits a test of a wrong prefix. On an ordinary unary call, every request may be rejected at the framing layer. `--reframe-grpc` (MCP `reframe_grpc: true`, or the **gRPC reframe (unary)** toggle on the Fuzzer's ADVANCED card) recomputes it per request. It is off by default on all three surfaces and only touches a single message. A client-streaming body, a `grpc-web-text` body, and a seed whose framing was already broken are left alone and still reported.

### Sweeping a gRPC Field

Marking bytes inside a protobuf message tests the wire format, not the field. The value of an `int32`
field is the octets of a varint, so a gRPC field position is named instead of marked:
`--field role`, the MCP `fields` argument, or the **gRPC field(s)** row on the Fuzzer's
ADVANCED card:

```
gori run fuzz --flow 42 --field role --payloads ROLE_ADMIN,ROLE_USER,99
```

`SPEC` is a field name, a path into a nested message (`profile.age`), a field number, or
`tags[1]` for one occurrence of a repeated field. It needs a descriptor set that resolves the
rpc (a `protoc --descriptor_set_out` file or a `gori run grpc reflect` fetch). The field names
are the ones the Repeater's ` FIELDS ` form and the History protobuf tree already show for
the same flow.

The field has to be present on the captured message (gori replaces an occurrence and never
adds one). A proto3 field left at its default is absent from the wire and is not a position,
and the refusal lists what the message does carry. A payload for a `bytes` field is read as
hex (`de ad be ef`).

Each payload is encoded by the field's declared type in the schema:
`-3` is ten sign-extended octets as `int32`, one zigzagged octet as
`sint32`, and something else again as a `bool` or an enum. Everything outside the fuzzed field
is copied from the capture rather than re-serialized (an undeclared field number, a group, a
non-minimal varint, the unparsed tail of a truncated capture), and the 5-byte length prefix is
recomputed for the message that goes out. A compressed seed (`grpc-encoding:
gzip` or `deflate`) is inflated to resolve the field, and each request that changes the message
re-compresses it with the same codec behind the same flag. The run says so (`gRPC re-compressed
gzip` on the TUI summary row, the `gori run fuzz` note, `grpc.encoding` in MCP `fuzz_start`).

A `¦chain` on a field position, and `--encode`/`--prefix`/`--hash` and the rest of the
processor pipeline, transform the text before the declared type encodes it.
`--field name¦base64-encode` sends the base64 of the payload *as that string field*. The same
chain on an `int32` field is refused up front, because base64 text is not an integer. (Use the
steps' `|` or `>` separators inside a chain on the TUI row; the comma there separates fields.)

Three things are refused before the first request: a field the
schema does not declare, a field whose wire type the declaration contradicts (the
Repeater's form shows both read-only, and `^X` still changes those
octets), and a payload the declared type cannot hold.

One combination is reported and still runs. `--verbatim` leaves `Content-Length` at the
capture's value, and a re-encoded message is a different size, so every request declares the
wrong body length and is rejected at the HTTP framing layer before the gRPC layer is reached.
A CL desync is a real test, so the run says so and proceeds.

### Sending in Groups

A limit such as "five wrong codes and the account locks" often holds for requests that come one after another and fails for requests that arrive together. Set **Together** in the CONFIG card to send the payloads N at a time: `→` steps through the common sizes and `↵` takes any number from 2 to 100. The row at the foot of the card says what will go out, for example `200 requests · 10 groups of 20 · one packet`.

- The requests of a group reach the server at the same moment. Over HTTP/1.1 each has its own connection and the last bytes are released together. Over HTTP/2 or HTTP/3 the group shares one connection and completes in one packet, which is the tighter of the two.
- The next group goes out once every answer to the last one is in. The `group` column in RESULTS says which requests went out together, so you can compare the answers within one group.
- **Stop on** and **Stop after N hits** are judged when a group is done. A delay is the pause between groups, and a rate counts every request.
- A redirect is not followed, and a failed or rate-limited request is not sent again, because it would no longer be part of its group.
- With no position marked, or no payload set, the run is one group of N copies of the request. That is the usual test for a coupon or a transfer that must go through only once.

Two or more groups ask before they go. Headless this is `--race=N`, and `race_count` in MCP, where each row carries its `group`. To send *different endpoints* at the same moment, mark their sub-tabs in the Repeater and press `^R`.

### Fuzzing a WebSocket

A WebSocket session is swept like any other target, with one difference: **one payload is one session**. gori dials, performs the handshake the template holds (an RFC 6455 `Upgrade:` request over HTTP/1.1, or an RFC 8441 extended `CONNECT` over HTTP/2), sends your frame script with the payload spliced in, drains the origin's answer and closes, then does it again for the next payload. That ties each answer to the payload that provoked it. Concurrency is the number of simultaneous sockets.

Mark `§…§` positions in the frames, where a WebSocket app's parameters live:

```bash
gori run fuzz --repeater 7 \
  --message '{"op":"login","user":"§admin§"}' \
  --preset sqli
```

`--repeater N` on a WebSocket session seeds the handshake and the frames the session stored, so a captured exchange is swept as it was recorded. `--flow N` does the same from a captured socket. `--message` / `--message-frame` replace those frames with your own. `--message-frame` takes the same `opcode=…,fin=…,rsv=…,mask=…,len=…,hex=|b64=|text=` grammar as `gori run repeater send`, so it can send a PING, a CLOSE with a chosen code, an unmasked client frame or a length that disagrees with its payload. `--idle-ms` sets the per-session silence timeout and `--ws-keep-key` sends the template's own `Sec-WebSocket-Key` so an absent or malformed key can itself be the test (an RFC 8441 handshake has no such key, and the run says so).

The handshake takes positions too. Mark a header or a query value in the upgrade and it sweeps alongside the frames, in one run. `--ws-http-only` goes the other way: it sends the handshake as an ordinary request and reads the 101 as a response, which is how you test an origin that answers 200 to an upgrade.

Results read like any other sweep, because the inbound frames are the response body: `--mr`, `--mh`, `--extract`, size and word matching all work unchanged. A successful upgrade is `101` on every row regardless of the payload, so two extra fields carry the outcome:

```
#1     bob                       101   30B   1w   1.4ms  ws 1 frame · close 1000
#2     admin'--                  101   31B   5w   1.5ms  ws 1 frame · close 1008
```

`ws_close_code` and `ws_frames_in` appear in `--format json` and in MCP `fuzz_results` the same way, and only on WebSocket rows.

Six knobs do not apply: three are refused and three are inert. `--race` is refused (it releases the last bytes of N HTTP requests together, and a framed exchange has no such form), and so is `--record-history`, since a framed exchange is not a request/response flow. `--http2` is refused only on an `Upgrade: websocket` template. HTTP/2 has no upgrade mechanism (RFC 9113 §8.1), so a WebSocket over h2 is opened by an RFC 8441 extended `CONNECT`, and a seed that is one sweeps over HTTP/2 with no flag. `--follow-redirects`, `--timeout` and `--ac` are inert here, and the run says so once, up front. Each refusal names `--ws-http-only` where that is the way to get what you asked for. Under that flag the run is an ordinary HTTP sweep, so all three work, recording included. A WebSocket seed that carries no outbound frames is swept as plain HTTP too.

### Rotating Tokens with a Macro

Some applications hand out a new form token or nonce on every page load or API call. A sweep then gets `200` for the first candidate and `403` for every one after it, because they all carry the value captured before the run. A **macro** is a short list of saved Repeater sessions that runs before a candidate, so the value its extract rule leaves in the [session bindings](/guide/proxy/#session-bindings) is fresh when the candidate resolves its `$BIND.NAME`. The Fuzzer and the Param Miner both have one.

The steps go through the Repeater's own send path, so the [extract rule](/guide/proxy/#session-bindings) you wrote for the token works unchanged, and the candidate names the value where it belongs with `$BIND.NAME` in the template or in a header of the [active session slot](/guide/authorize/#session-slots-one-list-two-readers). A macro only decides when the steps run:

| Cadence | What it does |
| --- | --- |
| `request` (default) | The steps run before every candidate. A one-time value is never shared, so the sweep goes **one candidate at a time**: the plan says so before the first request |
| `N` | The steps run before the first candidate and then after every N. Those N share the value and may run at once. The next value is fetched only after all N have finished, so no candidate can pick up the following one's value |
| `off` | The steps stay configured and nothing runs |

Candidates are counted in the order they reach the macro, which is generation order with one worker and dispatch order in practice with several. A calibration sample counts as a candidate, since it carries the same template. A `--race` group is one unit: the steps run before the group is dialled, and every member carries that one value, which is the experiment "redeem one single-use token from N connections at once". The cadence must be at least the group size, and a shorter one is refused. Set it to the group size to run the steps before every group.

A failed macro never sends a stale or empty value. The steps fail when one errors, answers `4xx`/`5xx` or is refused by the scope, and when they answer but no extract rule rebound anything (or, with `--macro-expect NAME`, the binding you named). The candidate is **not sent**. Its row is an error row starting `macro:`, it is counted in the run's errors, and it is never retried. `--macro-on-failure skip` (default) ends the run after three failures in a row, so a broken login is not sent once per payload. `stop` ends it on the first. There is no option to send a candidate with the previous value. A run the macro ended finishes as an error on every surface.

Everything the steps send is on the record and inside the same limits as the rest of the run:

- Each step lands in History with source `macro` (`src:macro`, SRC `MACRO`, `source_ref` `macro step N`) and each failure writes an event (the first 20 of a run). The run's own status counts runs, requests and failures, and never a value.
- They are sent as the active session slot, overlay included, so a page that needs your session cookie gets it.
- They pass the surface's scope check when the run is built and again for every run of the steps, and Sandbox and explicit excludes hold for them as they do for the candidates.
- They are charged to `--max-requests` and held to `--rate`. A stop lands between two steps.

The macro is refused, before anything is sent, when a step is a session that still holds `§…§` markers or a WebSocket handshake, when the project has no extract rule the steps could rebind, and when no candidate can carry the value. A captured flow's template is sent as captured and substitutes nothing, so seed the run from a Repeater session or a draft, or put the token in a header of the active slot.

| Surface | How |
| --- | --- |
| TUI, Fuzzer | **ADVANCED**: *Macro steps* (session ids or tab names, comma-separated), *Macro cadence*, *Macro must rebind*, *Macro on failure* |
| TUI, Miner | The **MINE PARAMETERS** popup picks one saved session (*macro step*), its cadence and its failure policy |
| `gori run` | `fuzz` / `mine` `--macro=STEPS [--macro-every=request\|N\|off] [--macro-expect=NAME] [--macro-on-failure=skip\|stop]`; needs a project you named (`--project`, `--db`, `--flow` or `--repeater`) |
| MCP | `fuzz_start` / `mine_start` `macro_steps`, `macro_every`, `macro_expect`, `macro_on_failure`; the reply's `request_macro` describes the plan and `fuzz_status` / `mine_status` report what it did |

The Miner's macro runs before every request it sends, the baseline calibration included. Without a fresh token the calibration probe gets the same `403` as a candidate, and a baseline of `403`s makes every real response look like a finding. Its TUI popup takes one session. Several steps and `--macro-expect` are on the CLI and MCP.

### Event Streams

A `text/event-stream` (SSE) response stays open, so reading it to the end would cost every payload the full idle timeout. The Fuzzer and the Miner stop reading one after 50 events or 5 seconds of streaming, whichever comes first. `gori run repeater`, `gori run send` and MCP `send_request` stop after 100 events or 10 seconds. The events read so far are the response body. The send is still a success (`ok: true`), and `bounded` (`events` or `time`) says which limit stopped it. `--sse-events=N` / `--sse-time=SEC` on the CLI, and `sse_max_events` / `sse_max_ms` on MCP `send_request`, `fuzz_start` and `mine_start`, set the limits, and `0` turns one off. A compressed stream is stopped by time only. Other responses are not affected.

The TUI Repeater sets no limit. It shows the stream while it is still open, redrawn up to four times a second, and with PRETTY on (`p`) it lists each event's `event`, `id` and `data` the way History's EVENTS pane does, with its arrival time relative to the first event (`+0.412s`). `Space` → `s` (**Stop send**) ends the stream and keeps every event received so far: the send lands as a success marked `(stopped)`, and the tab keeps that response. Stop also ends a send to any other response, which then fails as a dropped connection would.

The TUI Fuzzer and Miner apply the same 50-event / 5-second limit and have no control for it yet. Run the sweep from `gori run` or MCP and pass `0` to read a stream to its end. A timing matcher at or under the time limit (for example `--mt '>=4000'`) matches every SSE row the limit stopped, since each one took about 5 seconds. Raise `--sse-time` well past the threshold for a time-based test against an event stream.

### Connection Reuse

A sweep reuses one connection across many requests, so a run pays one TCP (and, on `https`, one TLS) handshake per worker instead of one per request. Against a remote origin that is usually the largest single cost of a run.

**HTTP/3.** A session seeded from a flow captured over HTTP/3 sweeps over HTTP/3, and `Space` `P` `3` (**Protocol…** → **Toggle HTTP/3**) switches any session to it or back to HTTP/1.1. The template card is then titled `TEMPLATE (h3)`, and saved runs list as `H3`. As in the Repeater, it turns HTTP/2 off, needs an `https://` target, and cannot carry a WebSocket frame script.

**HTTP/2 too.** An h2 sweep reuses a connection serially (stream 1, then 3, then 5). A sweep seeded from a captured h2 flow (`⇧I` from History, `gori run fuzz <flow-id>`) selects h2 itself, and that covers most captured traffic from a modern target. On loopback, where the round trip is ~0 and the win is understated, 2000 requests over h2+TLS went 1.56s to 0.08s, and 2000 handshakes to 50.

Requests gori cannot prove unambiguous never share a socket, regardless of the setting. A `Content-Length` that does not match the body on the wire, `CL`+`TE`, an obfuscated framing header, `Connection: close`, or `Upgrade` each get their own connection, so a smuggling payload can never misframe the next payload's result. Turn reuse off entirely with `--no-keep-alive` (CLI), `keep_alive: false` (MCP), or the **Keep-alive** toggle in the Fuzzer's ADVANCED overlay when the target's behaviour is per-connection (a connection-scoped rate limit, a load balancer pinning by connection), or when keep-alive handling is what you are testing.

`gori run fuzz` reports the connections a run used: `connections · 50 dialed · 2950 reused`.

### When the Target Pushes Back

A `429`, or a `503` that names `Retry-After`, is the origin answering the client and not the payload. The run holds every worker for the wait the origin asks (30 s at most; half a second or less at first when it names none, and longer each time it stays shut), sends that payload again, and settles near the rate the origin lets through. It keeps going for as long as some requests get through, so a run against a slow limiter can take minutes. It gives up once five waits in a row and a full minute brought no answer. A payload that is turned away again and again while others are answered is refused for what it says: the run gives up on that one alone and does not slow down for the rest. With a single connection nobody else is answered meanwhile, so telling the two apart can take up to a minute. A payload it gave up on keeps the `429` as its row, and the run ends by counting those rows as not tested. A request-time macro step answered `429` is waited out the same way. Lower `--rate` to avoid the wait.

To test the limiter itself, turn the wait off: `--no-backoff`, MCP `backoff: false`, or **Wait out 429 and re-send** in Advanced. Each rate-limited answer is then the row. A race (`--race`) never waits.

A target that stops answering ends the run. At the start that takes `max(concurrency, 10)` connection failures or timeouts in a row; once anything has answered it takes three times as many, so one dropped burst does not end a long sweep. An HTTP status of any kind counts as an answer, and so does a timeout that your own `--mt` rule matched.

### Running Headless

```bash
gori run fuzz <flow-id> \
  --auto \
  --wordlist params.txt \
  --mode sniper \
  --mc 200,302 \
  --fs 0
```

Sources can be a captured flow (`--flow`), a saved repeater session (`--repeater`, HTTP or WebSocket), a raw request file (`--request`), or stdin. Output is `text`, `json`, or `jsonl`. This form is ephemeral and backward-compatible. Put the same arguments after `gori run fuzz save` to retain every row permanently. `fuzz list`, `fuzz show`, and `fuzz delete` manage those saved runs.

**A Repeater send from the TUI is recorded in History.** The status line names the id it wrote (`sent → 200 in 391ms · History #84`). Settings → General → *Record Repeater sends* turns it off. WebSocket sends (a socket's evidence is its frame transcript, which the session already keeps), marked sub-tabs sent on one connection or at once, and timing runs are not recorded, and the status line says so once.

Everything else stays opt-in, and the headless surfaces keep their own per-call arguments, which the setting does not change. `gori run repeater send --record-history` writes the send as a flow and prints its id (off by default). `gori run fuzz --record-history=none|matched|all` records each sent request+response (`matched` only the rows that matched, `all` every send, capped at 5000). MCP `send_request` records unless you pass `record_history:false`.

Every recorded flow says where it came from (the History **SRC** column, and `src:repeater` /
`src:fuzzer` / `src:gori` in a query), so a resend is never read back as traffic the target's
client produced. See [Where a flow came from](/guide/proxy/#flow-source).

A recorded flow, from either tool, is the request as it went on the wire. The active session slot's header overlay and any `$BIND.NAME` the send seam resolved are part of it, so replaying, comparing or scanning that flow reproduces the send. A Fuzzer row still shows the rendered template, which is what "send to Repeater" seeds a tab from, and the slot applies per send.

## Next Steps

- [Decoder](/guide/decoder/): local encode/decode/hash chains
- [Testing Multi-Step Flows](/guide/steps/): send saved requests in order, with a step changed
- [Scanning & Issues](/guide/scanning/): Probe and the Param Miner
- [CLI Reference](/reference/cli/): every `run` flag
- [MCP Server](/guide/mcp/): drive fuzzing from an agent
