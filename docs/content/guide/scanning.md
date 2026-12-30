+++
title = "Web Security Scanning and Issues"
description = "The Probe scanner, the Param Miner, and triaging results into Issues."
weight = 30

[extra]
group = "Core"
shot = "probe"
+++

gori includes automated analysis that runs alongside your manual testing. **Probe** watches traffic for issues, **DOM** records what pages do with input in the browser, the **Param Miner** discovers hidden inputs, and **Issues** is where results get triaged.

## Probe: the Scanner

**Probe** groups security issues by type and severity. Its passive checks run as you browse (with no extra requests), inspecting **History** flows and **Repeater** send results.

Its **active** checks are light-touch: a handful of safe, low-volume probes over traffic you've already captured. By default only safe methods (`GET` / `HEAD`) are probed ([four rules](/reference/probe-rules/#active) send a fixed harmless request of another method), each unique surface is tested once, and the automatic pipeline sends nothing until you arm active mode: press `m` on the Probe tab (**Set mode**), or run `gori run probe mode active`. A new project starts in `passive`. A per-flow *Run active scan* is a one-off that runs in any mode and re-tests a surface already seen. Use it to confirm a quick hunch (a parameter reflects, an origin is honored) with a small footprint.

Re-sending an unsafe method (`POST` / `PUT` / `PATCH` / `DELETE`) can mutate server state, so it is always opt-in. Tick **unsafe methods** in the per-flow *Run active scan* popup for a single re-send, or switch Probe to **AGGRESSIVE** mode, which also probes unsafe methods automatically and raises the per-rule caps (wider param sets, a wider forbidden-bypass header set, and for the SQL injection rules a numeric-context true/false pair and PostgreSQL and MSSQL delays alongside MySQL's). AGGRESSIVE stays inside your project scope, so its automatic pipeline never touches an out-of-scope host. The per-flow popup acts on the flow you picked and is not limited to scope-included hosts, but the sandbox and exclude rules still block it.

<figure class="tui-shot">
  <img src="/images/tui/probe.svg" alt="gori Probe scanner listing passive issues grouped by severity and category: permissive CORS, missing CSP and HSTS, cookie flag issues, and cacheable responses, each with an affected host" width="1206" height="520">
  <figcaption><strong>Probe</strong> surfaces passive issues as you browse (CORS, cookie hygiene, missing security headers, info leaks), grouped by severity and category.</figcaption>
</figure>

| Category | What it covers |
|----------|----------------|
| `headers` | Security headers (HSTS, CSP incl. report-only-only, XFO, Permissions-Policy, …), cleartext Basic auth, a password submitted or a login form served over http://, mixed content, cacheable API responses, a Set-Cookie a shared cache may store, MIME-type confusion (an HTML body under a sniffable type with no `nosniff`, JSON served as `text/html`), JWT weaknesses (`alg:none`, non-standard alg, no `exp`, a key-injection `jku`/`x5u`/`jwk` header), a JWT or a Flask, Django or Rack session cookie signed with a well-known default secret, cross-origin subresources without `integrity`, a response head with bare-LF line endings (a desync precondition), a weak OAuth/OIDC authorization request (implicit grant, PKCE `plain` or no PKCE, no `state`/`nonce`) |
| `cookies` | `Secure` / `HttpOnly` / `SameSite` and related cookie hygiene |
| `tech` | Technology and protocol fingerprints (also surface on the Project tab) |
| `infoleak` | Body disclosures, secrets in URLs / WS frames, GraphQL introspection, source maps shipped with production scripts (the active `sourcemap_active` fetches the map to confirm it is served), directory listings, sensitive JWT claims, exposed configuration and diagnostic artifacts (`.env`, `.git/config`, `phpinfo()`, `.htpasswd`, `wp-config` credentials, Spring actuator env; also requested once per origin by the active `exposed_files_active`, against a random-path control), operations and diagnostics endpoints recognised by their output format (Prometheus metrics, Go pprof and expvar, nginx stub_status, PHP-FPM status, Apache server-status, a Spring Boot Actuator index, a JVM heap dump; the active `ops_endpoints_active` asks for `/metrics`, `/actuator` and `/debug/pprof/` once per origin), PHP, JSP and ASP.NET source served instead of executed, framework debug mode and interactive debuggers reachable in production (Symfony, Werkzeug/Flask, Django, Laravel, Rails, ASP.NET), a stack trace or debug page that the active `verbose_error` draws out by sending the parameters as arrays, a suspected subdomain takeover, an internal hostname or RFC 1918 address in a response header, and native-serialization blobs in cookies / parameters / hidden fields (Java, .NET `BinaryFormatter`/ViewState, PHP), the insecure-deserialization surface, and an ASP.NET ViewState sent without a MAC, exposed API documentation / schema and interactive GraphQL IDEs (Swagger UI, OpenAPI/Swagger specs, GraphiQL, GraphQL Playground, ReDoc; the spec paths are also requested once per origin by the active `api_docs_active`), a known framework session identifier carried in the request URL, a cloud storage bucket (S3, GCS, Azure Blob) that lists its objects anonymously, a password hash returned in a JSON response, and GraphQL errors that suggest schema names ("Did you mean …") |
| `cors` | Wildcard / null origin / credentialed misconfigurations; a reflected origin cached without `Vary: Origin`; active origin probes (a foreign origin, then a look-alike only when it was refused, and the null origin once per host); a permissive Flash/Silverlight cross-domain policy (`domain="*"`); a JSONP endpoint answering a cookie-bearing request, also where only an added callback parameter turns the JSON into one (`jsonp_active`) |
| `client` | Client-side suspicions in page and bundle scripts: DOM-based XSS (source into sink), DOM clobbering, prototype pollution, postMessage weaknesses, and client-side path traversal (a URL-controlled value placed unencoded in a `fetch`/XHR/axios URL); plus a response body that tries to steer an LLM agent (`llm_prompt_injection`, detect only). Heuristic, so treat as leads to confirm |
| `active` | Confirmed by a light-touch probe: reflected parameters, backslash-powered injection points, open redirect, an OAuth authorization endpoint that redirects to an unregistered `redirect_uri`, CRLF/response-header & host-header injection, access-control bypass (spoofed client-IP / path normalization / URL-rewrite headers), NGINX alias, parameter & URL segment path traversal, server-side and client-side (AngularJS, Vue) template injection, OS command injection (a shell arithmetic polyglot whose two different products must each appear between the parameter's canaries), a Next.js middleware bypass (CVE-2025-29927: a GET that middleware refused is re-sent with `x-middleware-subrequest` naming the middleware, against a random-value control), error-based SQL injection (a syntax-breaking payload per parameter, flagged when a database-error signature appears in the probe but not in the clean baseline; an XPath engine's error in the same responses is reported as XPath injection), boolean-based blind SQL injection (an always-true and an always-false breakout per parameter, flagged when the true leg matches the baseline and the false leg does not), time-based blind SQL injection (off by default; see below), and blind SSRF confirmed **out of band**: a URL parameter is pointed at an [OAST](/guide/oast/) payload and the finding is raised when the server calls back. Blind OS command injection is confirmed the same way: a shell-breakout payload is appended to a command/diagnostic parameter (`cmd`, `ping`, `host`, …) and the finding is raised when the server's shell calls the OAST listener back. Remote file inclusion is probed the same way on include-shaped file, page, template and locale parameters, with a language-marked OAST resource and a callback as confirmation. XML external entities (`xxe_oast`) are confirmed by callback too (see below). A **Log4Shell** check (`log4shell_oast`) puts an obfuscated JNDI lookup (`${jndi:ldap://…}`) in request headers and is confirmed when the server resolves the OAST host. **Java deserialization** (`java_deserialization_oast`) replaces a parameter or cookie that carries a Java serialization stream with a URLDNS object graph, in the same encoding, and is confirmed when the server resolves the OAST host while reading it. GraphQL introspection is confirmed actively too, and so is array batching (`graphql_batching`, one request carrying several operations), both recorded under `infoleak`. **GraphQL CSRF** (`graphql_csrf`) sends a mutation that changes nothing the way a page of another site could, and flags a server that runs it. Under the unsafe opt-in, a **CSRF token check** (`csrf_token_unchecked`) repeats a `POST` from another origin without its token and flags a server that answers as before. Two more rules do that for a `POST` that has no token (`csrf_unprotected`) and for one that also works as a link (`csrf_as_get`). Access-control bypass also covers HTTP-method tricks: a method case variant (`gET`) by default, plus method-override headers (`X-HTTP-Method-Override`) and alternate verbs under the unsafe opt-in. A **rate-limit bypass** re-sends a `429` request with a spoofed client-IP header and flags it when the request is then served while a clean control is still rate-limited. **Insecure HTTP methods** sends `OPTIONS` and `TRACE` to flag Cross-Site Tracing (TRACE echoing the request) and dangerous methods advertised in `Allow`. A **JWT signature check** re-sends a JWT-authenticated request with a corrupted signature and with `alg: none`, and flags it when the tampered token is served like the original while the same request without the token is rejected. **JWT key confusion** (`jwt_key_confusion`) signs the token with a key anyone can know, such as the server's own public key as an HS256 secret, and flags it when that is served and the same token under a random key is not. **Backend request injection** (`backend_request_injection`) finds a value that is pasted unencoded into a request to an internal service, by an encoded `&`, `#`, `?` or `/.` that acts as part of the URL. **Reflection in context** (`reflected_context`) finds XSS that escaping does not stop: a `javascript:` link, a quote behind a backslash in a script string, an attribute without quotes, a value decoded after escaping. **Identity headers** (`identity_header_bypass`), an **older API version** (`api_version_bypass`) and a **signed URL with a changed signature** (`signed_url_unchecked`) test access control that is enforced in one place only. A failed DNS lookup in the answer gives away **SSRF without an OAST listener** (`ssrf_error`). **NoSQL operator injection** rewrites a parameter as `name[$eq]=value` and `name[$ne]=value`, and flags it when the first matches the baseline and the second does not |

Every built-in rule is listed by id, with its category and its request cost, in the [Probe rules reference](/reference/probe-rules/). Those ids are what `gori run probe rules enable`/`disable` take.

Some active rules do not behave like the rest, and the Rules sub-tab says so on the row:

- **HTTP request smuggling** (CL.TE / TE.CL / TE.TE, 0.CL-by-Expect, CL.0, and the H2.CL / H2.TE downgrade desync) ships **disabled**. It sends incomplete framing probes — or a complete `Expect: 100-continue` POST — with POST bodies and flags a front-end/back-end desync by a timing hang, which is heavier on a target than any other rule here. The row is badged `opt-in`. Arm it with `gori run probe rules enable request_smuggling`, and read the differential confirm as an `--aggressive --unsafe` step. Even enabled, it builds no probe without unsafe methods (the popup's opt-in, `--unsafe`, or AGGRESSIVE), because every probe is a POST. To see whether a finding reaches other users, run the [confirm check](#request-smuggling) on it.
- **Time-based blind SQL injection** (`sqli_time_based`) also ships **disabled**, because each confirming leg waits several seconds of wall-clock time. Enable it from the Rules sub-tab or with `gori run probe rules enable sqli_time_based`. It sends two clean baselines, then a 2-second and a 4-second injected delay (MySQL `SLEEP` by default; AGGRESSIVE adds `pg_sleep` and `WAITFOR DELAY`), and fires only when the response time grows with the requested delay, so an endpoint that is merely slow does not trip it. A delay that worked is sent once more before it is reported. An endpoint whose two baselines already disagree by as much as the signal is skipped.
- **Time-based blind OS command injection** (`cmd_injection_time_based`) ships **disabled** for the same reason and reads the same timing oracle. It appends a shell `sleep` that runs once in an unquoted, double-quoted or single-quoted argument to up to two parameters, at the same 2-second and 4-second delays.
- **Out-of-band rules** (blind SSRF, blind OS command injection, XML external entities, remote file inclusion, Log4Shell JNDI lookup) ship **enabled but inert**. They send only once the project has a registered OAST listener to mint a payload from. Until then the row is badged `needs OAST` and its request cost stays out of the estimate.

Blind SSRF tests only the first URL-shaped value across the query, form fields and JSON strings, nested ones after the top level, using one request. RFI uses the same one-slot budget for the first path/URL/filename-shaped value or conventional include parameter, and carries PHP/JSP/ASP marker variants in the OAST URL. Unsafe methods still need opt-in. The `xxe_oast` rule also needs unsafe opt-in and sends one XML request containing an external parameter entity reference. It reports only after an OAST callback. It preserves the original document and skips existing DTDs, compressed or chunked requests, truncated bodies, bodies over 64 KiB, and unsupported encodings. These checks do not try payload lists or send confirmation retries.

**Parameter path traversal** (`lfi_param_traversal`) folds a file parameter back onto itself (`docs/../docs/a.pdf`), which needs a directory of its own that exists. A bare file name such as `a.pdf` has none, so against a server that opens the path directly the fold proves nothing. AGGRESSIVE also asks for `/etc/passwd` in several ways, and a hit is reported as critical.

An active scan works on several hosts at once, four by default, and sends each of them one request at a time. A host is one machine whatever the port, and names that a host override sends to the same address count as one. Change the number under **Settings › Network** (**Probe hosts at once**), or for one scan with `gori run probe --active --concurrency=N` or MCP `concurrency`, from 1 to 16. Hosts behind one CDN or WAF add up there, so lower it if a shared front end starts to throttle you. The check for request smuggling runs alone, since what it leaves behind could change another host's answer.

A host that stops answering does not hold up the rest. After three checks in a row with no answer, Probe sends the captured request as it was, if that is a `GET` or `HEAD`. If that gets no answer either, it leaves the endpoint, and after three such endpoints it leaves the host. Active mode tries the host again after a minute, then less often, up to every ten minutes. `gori run probe --active` and MCP `probe_scan` go back to it once, at the end of the scan.

Some filters drop a request that carries a payload instead of refusing it, while the host answers everything else. After three such drops, Probe waits for the next answers of that host only four times as long as its slowest one took, and never less than three seconds. Checks that read the response time keep the full timeout.

A scan that finds nothing also says what it did not test. `gori run probe --active` prints it to STDERR, MCP `probe_scan` returns it as `coverage`, and in the TUI a manual scan says it on the status line when it ends (unless **notify** is `off` in the popup) and in Activity. It names the checks that are off by default or that you switched off, the ones that need unsafe methods, a check that covered only part of a request (the first few parameters, a number tested only as a string), endpoints outside the project scope, probes that got no answer to judge, and endpoints it skipped because their host stopped answering. When no probe got an answer at all, `gori run probe --active` exits `1` and `probe_scan` returns `active_tested: false`.

Each saved finding from an active check keeps its **proof**: the request that triggered it and the response it got, filed in History as `src:probe`. The detail pane, `o` and Send to Repeater open that proof, and promoting the finding puts it on the issue with the captured flow linked beside it. A rescan adds no second copy, and Probe never scans a proof.

**Second-order reflection** (`second_order_reflection`) follows the markers that active checks send. gori records each canary that `reflected_param`, `ssti`, `crlf_injection`, `cmd_injection` and `insecure_http_methods` put in a request, with its parameter and the flow the request was built from. When a later captured response contains one of them and its own request did not carry it, the application stored the value and rendered it on another request. Probe then raises a finding under `active` on the rendering flow: Medium when an HTML page prints the `"'<>` sent with the marker unescaped, Low otherwise. The evidence names the parameter, the check and the flow that planted it, and promoting the finding links both flows to the issue. The rule is passive and sends nothing. It reads the response head and the first 64 KiB of the decoded body (256 KiB for HTML and JavaScript). A project keeps its newest 20,000 markers for 30 days. A page that renders a marker while the probe that planted it is still in flight is not reported until it is captured again.

**Custom rules** add your own checks under the `custom` category: a string, a regex, or a command tested against one region (request or response; whole, header or body) of every captured flow, raising a finding on a hit. On the Rules sub-tab `a` adds one, `e` or `↵` edits it, `d` deletes it, `t` toggles any rule and `/` filters the list. Headless it is `gori run probe rules add`, `delete`, `enable` and `disable`.

Severities run `info`, `low`, `medium`, `high`, `critical`. Headless, `gori run probe` runs passive checks by default. Pass `--active` to also run active checks.

Findings are grouped by check and host, so one row can stand for dozens of hits. A check that fired on several hosts folds once more into a single row with its host count (`10 hosts`), which `Enter` or `→` expands to one indented row per host and `←` folds again. `c` on that row dismisses the hosts it shows (or re-opens them when all are dismissed), and the actions that need one finding ask you to expand it and pick a host first. **Display…** → **Group by** (`Space` `Z` `C`) changes what folds, from **check** to **site** to off, for the flat list. By site, every host is one row with its severity counts (`H:1 M:4  5 findings`), the worst site first, and expands to its findings; `c` dismisses the ones it shows, and the drill-in steps through one site before the next. A site is the exact host, so `api.example.com` and `www.example.com` stay apart. Open a host row to see the evidence in the **AFFECTED URLS** list. `↑`/`↓` walk it and `Enter` opens the flow that URL was captured on, in the same detail view History uses. `s` goes to the source (the finding's sample flow, in History), `r` sends it to the Repeater, and `y` copies the selected URLs (or all of them).

Run analysis headless. By default it reads what's already captured (History + Repeater responses) and sends nothing. Pass `--active` to send probe requests:

```bash
gori run probe                       # passive issues
gori run probe --active              # include active checks (sends probe requests)
gori run probe --active --unsafe     # also re-send unsafe methods (may mutate server data)
gori run probe --active --aggressive # wider caps + unsafe methods (authorized targets only)
gori run probe --severity high       # high and critical (a floor)
gori run probe --category cors       # a single category
gori run probe -q 'host:example.com' # filter History with QL (Repeater still scanned)
gori run probe --persist             # also write the findings into the triage list
```

### Request smuggling: who can be hit {#request-smuggling}

A smuggling finding says that two servers disagree about where a request ends. Whether that hurts anyone else depends on whether they share one connection for every client. **Confirm smuggling…** answers that. Select the finding on the Probe tab and choose it from the space menu, or run `gori run probe confirm <id>` (MCP `probe_confirm`).

It hides a request for a page that does not exist inside a normal one, then watches which later request gets that page's `404`. It sends the same requests without the hidden one first, and again after the hits, so a site whose answers change on their own is not taken for a flaw. An answer that names the hidden page settles it at once.

| Verdict | Meaning | Finding becomes |
| --- | --- | --- |
| `CONFIRMED` | A request on another connection got the answer. Other users can be hit | Critical |
| `YOUR CONNECTION ONLY` | Only the sender's own connection is affected | Medium |
| `PIPELINING` | The server read the bytes as a second request of yours. Not a flaw | Info |
| `NOT REPRODUCED` | No request got a wrong answer. This does not prove the target is safe | Unchanged |
| `INCONCLUSIVE` | The site's answers were not steady enough to compare, or gori refused a send (the request budget, the Sandbox or an exclude rule). The result says why | Unchanged |

The check asks every time, because when the flaw is real a visitor may get the `404` meant for the test. It sends up to 48 requests and stops at the second hit. The card shows the comparison: `Enter` saves the verdict to the finding, with the attack and the misplaced answer as its proof, and `r` opens both requests in the Repeater. The CLI and MCP save the verdict unless you pass `--no-save` or `save:false`. A later scan of the same origin does not change a saved verdict.

It covers CL.TE, TE.CL, TE.TE, CL.0, H2.CL and H2.TE. A 0.CL finding from the `Expect` probe has no check. The CLI and MCP can test a path other than `/` with `--path` and `path`, which helps when only one route reaches the vulnerable server.

### Web cache deception

`gori run cache-deception <flow-id>…` (MCP `cache_deception_check`) checks whether a private response can be served to someone else from a cache. For each flow it replays the request as its captured, logged-in identity to prime any cache, requests the same URL again with `Cookie` and `Authorization` removed, and, only when that anonymous response matched and came from a cache hit, sends an anonymous control with a cache-busting query. The verdict is `cached` when the anonymous request got the authenticated content from a cache hit and the control was refused (401/403) or redirected. That is a likely deception, so confirm the body was private. It is `served` when the content matched without a cache hit or the control matched too without one (the content looks public). It is `review` when the answer was only similar, the control was a cache hit too (the buster may have been ignored), or the control failed some other way, such as a 404 or 5xx caused by the buster. It is `protected` when the anonymous request did not get the authenticated response. `blocked` and `errored` mean nothing was measured. Only `GET`/`HEAD`/`OPTIONS` are checked unless you pass `--unsafe-methods`. To find the crafted paths worth checking, sweep a path with the Fuzzer's `cache-delimiters` preset, and filter History with the [`cache:` QL field](/reference/query-language/#fields).

In the TUI, select the flow in History, press `Ctrl-P`, and run **Check cache for a session leak**. The check runs in the background, and the verdict arrives as a notification whose full form lists each request. A `cached` verdict is also recorded as a Probe finding, which you can promote to an issue. The TUI checks safe methods only. Use the CLI for `--unsafe-methods`.

### Web cache poisoning

`gori run cache-poisoning <flow-id>… --header NAME --param NAME` (MCP `cache_poisoning_check`) checks whether an input the cache leaves out of its key changes a response the cache then serves to others. Name the candidates, usually from the [Param Miner](#param-miner). A value defaults to `{canary}`, and one you write as `NAME:VALUE` or `NAME=VALUE` must contain it. For each input gori sends the flow with a unique canary under a fresh cache-busting query, then requests the same buster without the input, then a new buster without it. The verdict is `poisoned` when the canary came back on the second request but not the third. It is `reflected` when only the first response carried it (the input is keyed, or nothing was cached), `clean` when no response carried it, and `review` when the third request carried it too. Two preflights first request fresh busters with no input. If either one is a cache hit, the buster is not part of the cache key, so gori injects nothing and every input reads `review`. A cache hit on a later fresh buster stops the remaining inputs the same way. When no response carries a cache signal, `buster_keyed` is unknown, because an ignored buster cannot be ruled out. Every send drops the request's `Cache-Control` and `Pragma`. When the capture carries `Cookie` or `Authorization`, gori re-requests the poisoned buster without them, and an entry only the captured session receives reads `review`. Only `GET`/`HEAD`/`OPTIONS` are checked unless you pass `--unsafe-methods`.

In the TUI, select a header or query finding in a Miner session that was mined from a History flow, press `Ctrl-P`, and run **Check cache poisoning**. The finding's name is the input, and the check runs against the mined flow in the background. The verdict arrives as a notification, and a `poisoned` verdict is also recorded as a Probe finding to promote. The TUI checks safe methods only. Use the CLI for `--unsafe-methods`.

## DOM: What Pages Do With Input {#dom}

Some bugs never show in a response: a page reads the URL or a message in the browser and writes it into its own HTML. The **DOM** tab records those writes while you browse. It also lists the `message` listeners a page registers and how each one checks the sender.

1. In **Project → Scope**, add an include rule for the app. Only pages in scope are touched.
2. Press `0`, type `dom`, and open the tab. Press `m` to turn the hooks on. The top bar shows `dom:hooks` while they are on.
3. Browse the app through gori. Reload pages that were already open.

The hooks are off each time you open a project. For a headless capture, start it with `gori run capture --dom-hooks`.

**Events** has one row for each sink, page, source and script position. `SEEN` counts how often it ran.

| Column | What it says |
|--------|--------------|
| **SINK** | `innerHTML`, `outerHTML`, `insertAdjacentHTML`, `setHTMLUnsafe`, `createContextualFragment`, `document.write`, `document.writeln`, `iframe.srcdoc`, `script.src`, `script.text`, or `setTimeout` / `setInterval` given a string |
| **FROM** | Where the value came from: `query:name`, `hash:name`, `message`, `window.name` or `referrer` |
| **VALUE** · **AT** · **PAGE** | What was written, the script position, and the page |

The list holds only writes whose value was found in something the page received. Press `u` to list the others too.

**Listeners** has one row for each handler. `ORIGIN CHECK` is read from the handler's source: `none seen`, `origin !==`, `origin.indexOf()` and so on. A handler that passes the event to another function reads `none seen` even if that function checks, so read the code before you report it.

In either list, `p` opens the page's flow, `s` opens the script's, and `⇧F` files an issue. A row says that a value reached a sink. It does not say the value runs, and a page can send false rows, so confirm it in a browser.

```bash
gori run capture --dom-hooks --project acme   # record while the capture runs
gori run dom --project acme                   # writes whose value came from outside
gori run dom listeners --project acme --format json
gori run dom show 12 --project acme           # the value, the call stack and the flows
```

MCP reads the same rows with `list_dom_events`. No MCP tool turns the hooks on.

While the hooks are on, the Sitemap also gains the screens of a single-page app that asked the server for nothing, as [`route` rows](/guide/proxy/#page-routes).

### What the hooks change {#dom-hooks}

The hooks change the pages your browser receives, so turn them off when you test caching or the Content-Security-Policy itself.

- gori adds one inline script to the HTML page, and allows it and its reports in the page's Content-Security-Policy.
- The page is requested uncompressed and without `If-None-Match` or `If-Modified-Since`, and the browser is told not to cache it.
- The script listens for navigation inside the page. It replaces no history function, and reports the path and the hash route but no query. A browser older than Chrome 102, Firefox 147 or Safari 26.2 does not tell it of a `pushState`, so those screens are missed.
- The script reports to a path under `/__gori_dom/` on the same origin. gori answers it. Nothing is sent to the server or kept in History.
- History keeps the response the server sent. A note on the flow says that the browser got a hooked page, or why it did not.

Not hooked: XHTML and UTF-16 pages, a page the server compresses anyway, a response over 16 MiB, one with no declared length that has not ended after 5 seconds, a page from the browser's cache or a service worker, and `srcdoc` frames. On HTTP/2, a response held in Intercept is not hooked. On any version, a page you edit there is sent exactly as you wrote it. `eval` and assignments to `location` are not recorded.

## Param Miner

The **Miner** discovers parameters a server accepts but doesn't advertise. Point it at a flow and it probes candidate names across locations: query string, form body, multipart/form-data, JSON (including nested objects and array roots), headers, and cookies. It tests guesses in buckets and reports the ones that change the response. Multipart is applicable but off by default, because a captured file part would be re-sent on every request. Enable it with `--locations multipart` or its checkbox. A `--wordlist` (MCP `wordlist`) is a file, or the name of a list in the [wordlist catalog](/guide/repeater-and-fuzzer/#wordlist-catalog). Names you already have go first: `--name` (repeatable; MCP `mine_start` `names`) tests them ahead of the wordlists, and `m` (**Mine parameters**) on the Target → Params sub-tab mines the selected endpoint with the names seen on its origin's other endpoints first.

No list has an application's own names, so the Miner also reads them from the page it is about to mine: the parameters it complains of (`Missing required parameter: reportKind`), the fields of its forms, hidden and commented-out ones too, the queries of its links, and the keys in its inline scripts or its JSON. They are tested right after the names you gave, 200 at most, and the run says how many it added. A name that says it takes something away (`delete`, `remove`, `logout`, `cancel`) is not taken from a page. Test one with `--name` if you mean to. Script files that the page loads are not fetched.

When the request keeps its fields inside another one, as in `user[name]=bob` or `Input.Email=x`, every name is also tried there, and a finding shows the whole name: `user[role]`. This covers the query string and form bodies, for the two such places with the most fields in the request, and each adds about as many requests as the names cost beside them. A place that refuses unknown names without listing them takes a request for each name (see below), and the run says so when it gets there. In JSON a name goes into every object anyway. A `GET` that checks a cached copy (`If-None-Match`, `If-Modified-Since`) is mined without those headers, since an empty `304` would hide every difference; the run says so.

A target that reads names in any case takes `id` for the `Id` your request already has. gori notices because a third spelling (`ID`) does the same, and does not report it.

```bash
gori run mine <flow-id> \
  --locations query,headers \
  --wordlist params.txt \
  --bucket 50
```

Each finding names its evidence. `reflection` is the sent value coming back more often than for an unknown name, also when the page changed its case. `status`, `length`, `words` and `lines` are the usual counts. `response_headers` is a header or cookie that appears, disappears or changes its value. `content` is a page that says something else at the same size, such as `Invalid sort key` on a long page, a list in another order, or a list of ignored names with one missing. Before gori believes a difference in size, headers or text, it sends a made-up name and learns from the answer what the page changes by itself. An error status that comes and goes is asked again before it counts.

Every name goes out with a random value first, which a switch such as `debug=1` ignores. So the names that were not found are sent again with `1`, and then with `true`, and such a finding shows the value it was found with (`debug=1`). Last, a name that suggests a value of its own is sent with that one: `format=json`, `role=admin`, `lang=fr`, `page=2`, `cache=false`. About a quarter of the built-in names do. A name of what the page shows, such as `tab`, takes a value from the page's own links (`?tab=reviews`): the one they have least often, since the others tend to repeat what is shown already. `sort` takes a field that the page's JSON list is not in the order of. A site that remembers such a value, for example the language, may keep it for your session. In a JSON body a number or a boolean goes as itself. Together the passes make a clean run about two and a half times as many requests. A request that writes (`POST`, `PUT`, `PATCH`, `DELETE`) gets no extra pass unless you ask for it, because an accepted field would really be switched on. Choose with the **values** row of the mine popup: `random` turns the extra passes off, `+1, true` leaves out the values the names suggest (`+likely`), and `+0, false` also looks for switches that something is turned off with. `--values` (MCP `values`) takes any list, such as `--values beta,superuser`, or `none`. `@likely` in it stands for the value each name suggests, so the default is `1,true,@likely`. Where a target refuses unknown names without listing them, each name takes a request of its own (see below). There the extra passes run only if you choose the values yourself, and the run says when it left them out. In the popup, a row that still says `(auto)` is not a choice: move it away and back.

Some endpoints refuse every name they do not know, such as an API with a strict schema that answers `400`. There gori looks for the names that are not refused, and says so when the run starts. If the refusal lists all the unknown names, buckets still work. If it names one or none, gori asks each name by itself, which takes about one request per name (over 1,000 with the built-in list). `--max-requests` limits that.

If the target changes while the run is going (the session expires, a WAF starts to block, the server begins to answer with errors or stops answering), its answers no longer say anything about a name. gori notices because the untouched request is answered differently too. It waits and asks the affected names again. If the target does not come back, the run stops, says so and leaves the rest untested. If the same status starts to carry another page, gori calibrates again. A name that changes the target each time it is sent, as `logout` can, is left out, and the run names it.

A mine is latency-bound (it sends a bucket, waits, bisects, waits), so it mostly costs round trips. Two things keep that count down. The run reuses one connection across its probes (one TCP, and on https one TLS, handshake per worker instead of one per probe). Turn it off with the **reuse connections** checkbox, `--no-keep-alive`, or `keep_alive: false` when the target behaves per-connection. Every location is mined through one shared pool of workers, so three locations do not cost three times one location and the tail of a bisection does not run alone.

A target that rotates a CSRF token or nonce per request rejects every probe that carries a stale one, the baseline first, so the mine reports nothing or everything. Give the run a [request-time macro](/guide/repeater-and-fuzzer/#rotating-tokens-with-a-macro) (`--macro`, MCP `macro_steps`, or the **macro step** row of the mine popup): saved Repeater sessions that run before each request and leave a fresh value in the session bindings.

Mining a `POST`, `PUT`, `PATCH` or `DELETE` writes to the target on every probe, and gori says so when the run starts. When it ends, gori sends a `GET` to the same URL and looks for the values it sent. If one is there, it writes one made-up field and reads again, to rule out an endpoint that keeps anything. A field that was stored without being echoed, as in mass assignment, is reported with `stored` evidence, and the result names the fields that still hold gori's value so you can restore them. An endpoint that replaces the whole object on each write keeps only the last probe's fields, so earlier ones can be missed.

> The Miner tab is off the bar by default. Press `0` to open it, or give it a slot in `settings:tabs`.

## Discover: Spider & Brute-Force

Where the Miner finds hidden inputs, **Discover** finds hidden endpoints. It spiders a target (following links you never clicked) and brute-forces unlinked directories and paths (`/admin`, `.git/config`, `/api/v2`). It is a sub-tab under the **Target** tab, next to the Sitemap, and every endpoint it finds goes into that Sitemap.

Start a run from where you already are: on a **Sitemap** node or a **History** flow, press `Space` `>` `D` (**Send flow to…** → **Discover here** on the Sitemap, **Discover from flow** in History). A small popup lets you choose the exploration style (spider, brute-force, or both, the default), a max depth, the crawl scope, and concurrency. For a target gori has not captured, press `n` in the Discover sub-tab and type its URL. The run happens in the background. Watch the bottom bar, pause or stop it from the Discover sub-tab (`^X` stop, `p` pause), and jump to the results from the completion notification.

Every finding is stored with the request Discover framed and the response the origin sent back, so in the FINDINGS table `Enter` (or `o`) opens that exchange in the same detail view History uses: headers, body, pretty-printed JSON, and from there `^R` to the Repeater. Headless runs and MCP runs store the same bytes, so a finding is openable with `gori run show` or `get_flow` too.

Discover is tuned to keep false positives and false negatives low on real sites:

- **It reads what the target says about itself.** Every spider run fetches the well-known documents at the origin (`robots.txt`, `sitemap.xml` and `sitemap_index.xml`, the `.well-known/` registry (`openid-configuration`, `oauth-authorization-server`, `oauth-protected-resource`, `security.txt`, `apple-app-site-association`, `assetlinks.json`, `host-meta`, `change-password`), and the API's own description (`openapi.json`, `swagger/v1/swagger.json`, `v3/api-docs`, `v2/api-docs`)) and crawls the endpoints they declare. An OIDC discovery document alone hands over the authorize, token, userinfo, JWKS, revocation and registration endpoints. An OpenAPI document enumerates every route the service exposes, including the ones behind auth. These are guesses at fixed paths, so they go through the same soft-404 baseline a wordlist hit does.
- **It reads your JavaScript.** The spider follows `<script src>` like any other link, and parses the bundle it gets back: quoted root-relative paths and absolute URLs become crawl targets. On an SPA the API routes are reachable only from JS, so link crawling and brute force alone miss them. The same pass runs over inline `<script>` blocks, JSON responses and source maps.
- **It reads what the brute-forcer finds.** A wordlist hit's body is parsed for endpoints too, so finding `swagger.json` or an autoindex page starts a crawl. Only hits are read, so the soft-404s a sweep sends cost nothing.
- **It reads the response headers.** `Link` (where a paginated API names its next page), `Content-Location`, `Refresh`, and the `Path` a `Set-Cookie` scopes itself to (the subtree the application is mounted under).
- **A `405` counts as an endpoint.** A form target, a JSON API that only takes `POST` or a WebDAV collection answers a `GET` with `405`, and a crawler that reads `4xx` as absent drops it. Discover keeps it.
- **Soft-404 calibration.** Before brute-forcing a directory it sends a few known-bad paths to learn how that server answers a miss. It handles a custom-designed error page on a real `404`, a server that returns `200` for everything, one that quotes the requested path back into its error page, and one that redirects every unknown path to `/login`, so a wordlist hit counts only when it diverges from that baseline. The run tells you which one it found (`wildcard-200 (echoes path)`, and so on).
- **The baseline is re-measured when the target starts answering differently.** A baseline is taken once per directory, and a rate limiter, a WAF block page or a `5xx` meltdown partway through a sweep makes every remaining probe look like a discovery. Discover watches for a run of probes that all clear the baseline *and* all look identical, holds those results back, and re-measures the directory. What it dropped is reported as `drift` in the run summary, so an unmeasured directory does not read as an empty one.
- **No runaway crawls.** Two independent guards stop a crawl from exploding: URL-shape folding collapses `/user/1`, `/user/2`, `/user/3`… into one template, and a content fingerprint collapses near-duplicate listing pages into one cluster. A depth cap, a page cap, and a hard request budget bound the rest.
- **Scope-aware by default.** A run stays on the seed origin unless you've set Scope include rules, in which case it follows them. Scope excludes and the sandbox are always respected. Launch on a path (not a host) to confine the run to that subtree.
- **It doesn't download the pictures.** A page names dozens of images, fonts, tracks and archives, and each costs a request and a full body download for bytes no extractor can read. Discover records their *directory* (`/uploads/` is still swept because `/uploads/photo.jpg` was linked) and skips the download, reporting the count as `assets` in the headless run summary (`assets_skipped` over MCP). `--assets`, `crawl_assets: true`, or the **fetch images/fonts/media** checkbox turns them back on.
- **Connections are reused.** A brute-force pass is one request per wordlist entry per directory. Discover keeps a keep-alive connection per origin, so the run pays one TCP (and on https one TLS) handshake per worker instead of one per request. Turn it off with the **reuse connections** checkbox, `--no-keep-alive`, or `keep_alive: false` when the target behaves per-connection (a connection-scoped rate limit, a load balancer pinning by connection).

Each run reports its FP/FN figures: how many probes the calibrator suppressed, how much exploration the trap guards cut, and the confidence spread of what it kept.

Headless, it's `gori run discover`, and it's exposed to agents over MCP (`discover_start` / `discover_status` / `discover_results` / `discover_stop`):

```bash
gori run discover --target https://target.example \
  --max-depth 3 \
  --extensions php,json,bak \
  --format jsonl
```

Discover sends real, unsolicited traffic to the target. Only run it against systems you are authorized to test.

> From the Sitemap, `Space` also offers **Send to Repeater**, which opens the selected endpoint's captured request in the Repeater workbench.

## Issues

**Issues** is your triage list. Promote anything worth tracking (from Probe, the Fuzzer, the Miner, or your own inspection) into an issue with a severity and a status, and jump straight back to the evidence flow. Issues can be exported for reporting:

```bash
gori run issues --format markdown --export report.md
gori run issues --format sarif --export issues.sarif   # for GitHub code scanning / a CI dashboard
gori run issues -status:fp --format markdown --export report.md   # leave false positives out
```

Headless, `gori run issues` takes the same query as the tab's `/` bar (`status:open sev:>=high`, `-status:fp`, `host:api`), positionally or with `-q`, and it narrows every format and `--export`. `--count` prints only the number. A field or value the bar does not know is refused. `gori run issues show <id>` prints one issue in full, and `update` and `delete` take several ids (`gori run issues update 3 7 --status confirmed`). MCP `list_issues` takes the same `query`.

In the TUI, `⇧E` asks for the format and then the destination path. See [Export the report](/playbooks/triage-and-report/#5-export-the-report) for what a SARIF result carries.

`⇧X` (or `Space` → `X`) clears the tab: every issue in the project, with its notes, CVSS score and related links (frozen copies stay in the Evidence archive). It asks first and names the total, which covers the whole project. It is the only issues key that ignores both the filter and the marks. `⇧X` is the same clear-all key in History, Probe, Authorize and the ACTIVITY feed, each for its own tab.

### Marking issues (multi-select)

The list marks the same way History does. Press `t` to **mark** the issue under the cursor and step down, so a run of `t` marks consecutive rows. `Shift-↑` / `Shift-↓` extend a contiguous range from where you started, `Shift-T` marks everything the current filter shows, and `Esc` clears the marks. Marked rows get a full bar in the gutter and the list's top border shows a live `3 marked` count.

Letting go of `Shift` ends the range: a plain `↑` / `↓` (or `PgUp` / `PgDn`, or a click on another row) drops the range and moves on. Marks you placed with `t` or `Shift-T` stay, so you can build a discontiguous set. The mouse wheel only scrolls, so it never drops a mark.

Marks change what the space menu acts on, not which actions it offers:

> the effective target is **the marks if any are set, else the cursor row**

`/ status:open severity:low` → `Shift-T` → `Space` → `C` → `false-positive` re-triages the batch in one pick. The menu title reads `SPACE · 3 MARKED` and the entries are renamed (`Delete 3 issues`).

| Action | Key | Over marks |
|--------|-----|-----------|
| Set severity | `Space` `s` | One pick, written to every marked issue |
| Set status | `Space` `C` | One pick: the bulk `false-positive` / `resolved` pass |
| Delete | `Space` `d` | One confirm for the whole set |

Marks survive a filter change, a re-sort (including the one your own severity edit causes), and leaving the tab and coming back. The count chip tells you how many are currently off-screen. Opening an issue pins the actions to that one issue, since marks apply only in the list. Export always writes the full report, so its menu entry says `(all)` while marks are set.

## Notes & Comparer

Two more tools support analysis:

- **Notes**: free-form, per-project Markdown documents (multiple notes per project). Create, edit, and close notes from the Notes tab. Headless, `gori run notes` / `gori run notes --all` list or dump them and `gori run notes create` / `update` / `append` / `delete` write them. Agents can manage notes over MCP (`list_notes`, `get_note`, `create_note`, …).
- **Comparer**: load two messages into slots A and B for a side-by-side diff, useful for spotting how a response changed between requests. One-line JSON bodies are laid out one member per line first, and the footer says so. The tab is off the bar by default: press **`0`** and type "comparer", or send a flow to it.

  A slot is filled from anywhere that holds a request and a response: `Space` `>` `c` (**Send flow to…** → **Send to Comparer**) from History, the Sitemap, a Repeater tab (its last send) or a Fuzzer result row, or `a` / `b` on the Comparer tab itself to pick a captured flow. That picker follows the active Scope lens, like History and the Sitemap, so turn the lens off to reach an out-of-scope flow. A Repeater send and a fuzz row leave no capture behind, so this is the only route those two have into a diff.

  Each column header carries that side's `status · size · time`, and the divider between them states the A→B delta.

  Inside the diff:

  | Key | Action |
  |-----|--------|
  | `←` / `→` | Diff the requests or the responses |
  | `⇧N` / `⇧P` | Jump to the next / previous **changed** row (wraps; the footer shows `3/8`) |
  | `Space` `Z` `z` | Fold the unchanged runs to `⋯ N unchanged lines ⋯`, keeping 3 lines of context (**Display…** → **Fold unchanged**) |
  | `↑` / `↓`, `⇧↑` / `⇧↓` | Move the row cursor · grow a whole-row selection |
  | `y` | Copy the selection, or the whole diff, as unified text |
  | `⇧←` / `⇧→` | Scroll both columns sideways together |
  | `w` | Swap A ⇄ B |

  On a changed row only the parts that differ are lit red/green, and what both sides share is dimmed. A re-signed token or one flipped JSON value stands out without reading the line.

## Diff: what changed since last time

The Comparer diffs two messages. The **Diff** sub-tab under **Target** diffs two projects (*what changed since the last engagement?*), keyed on the Sitemap's folding.

Slots hold projects, not flows: `a` picks the baseline (the earlier engagement), `b` defaults to the project you have open, `w` swaps them, and `Ctrl-R` re-runs the read. Nothing is sent. Both sides are captured traffic. Rows are endpoints, and `↵` (or `→`) hands the selected endpoint's capture from *each* side to the Comparer for a byte-level diff.

Two engagements never capture the same identifiers, so a diff keyed on literal paths would report every row twice (once removed, once added). Endpoints are keyed by the same folded template the Sitemap draws: `/users/{uuid}`, `/items/{n}`, `/search` with its query variants folded on. The fold runs over the union of both sides, so a route that met the fold threshold on only one side still matches itself on the other.

There are five verdicts:

| Verdict | Meaning |
|---------|---------|
| `added` | Captured in B, never captured in A |
| `gone` | Captured in both, and every answer B got was `404`/`410` where A was reachable |
| `changed` | Captured in both; status class, auth, content type, or size moved beyond tolerance |
| `same` | Captured in both, equivalent |
| `not seen` | In A, and B captured no request to it: a coverage gap, not evidence of removal |

A thinner retest visits fewer endpoints, so `not seen` and `gone` are separate verdicts, and the caveat stays on the header. Both sides' flow, endpoint and host counts print beside the numbers.

`changed` is judged by a tolerance band (the same calibration the Repeater's minimizer and the Miner use), not byte equality, so a page whose length wanders between captures reads as unchanged. Status is compared by class, so a `200` that became a `201` is not a finding while a `200` that became a `403` is (the `auth` axis names it, ahead of the status move).

`v` cycles the verdict lens. The counts cover all five regardless of the lens. Headless, it is [`gori run diff`](/reference/cli/#run-diff) (with `--format md` the report is a section you paste into the deliverable), and over MCP it is `diff_projects`.

`⇧F` files the selected endpoint as an **Issue** and `n` records it as a **Note**. The text is the same, one of them skips the form, and neither moves you off the list. Both carry which two projects were compared and where their databases are, what each side answered, and which axis moved. The capture from your open project's side is linked as evidence, not copied. The other side's flow is named with its database, because `entity_links` do not cross projects. A `not seen` row files as `info` and says that the newer capture never requested the endpoint, without claiming a removal. The same sentence is on every row of `--format json`.

Issues, notes, repeaters, and fuzz/miner sessions can be linked so you jump from an issue straight back to the evidence flow or the session that produced it. Issues record an optional CVSS vector or numeric score, and the severity follows from it, visible in the Issues list, in `cvss:>=7` filters, and in every export. `Space` → **Set CVSS** on an issue (or `↵` on the `cvss` row of the issue form) opens the calculator: type or paste a vector (or a bare score like `8.8`) into its `vector:` row, or build one from the base metrics with `←/→`, and the two stay in step. The `version:` row picks **3.1** or **4.0**. Each keeps its own selections, since the two versions ask different questions (v4.0 adds Attack Requirements and splits impact into Vulnerable/Subsequent systems) and are not convertible. A pasted vector opens on its own version, and any version the parser knows, including v2, is stored and scored as typed even though the builder only writes 3.1 and 4.0. `Space` → **Link…** from History, the Repeater, the Fuzzer, or the Miner opens one card holding every issue *and* every note, with `+ New issue…` / `+ New note…` pinned above them, so filing a new, already-linked issue takes the same keystroke as attaching to an existing one. Type to filter by title, host, status, or the words `issue` / `note`. What you typed becomes the new issue's title if you land on the create row.

A link is a pointer, and what it points at can change: a Repeater tab's next send replaces its response, and a retention sweep can turn a History flow into `(gone)`. **Link…** keeps the bytes. `↵` on an issue row links the ref and **freezes** its current exchange (request, response, status, timing, protocol, error and truncation flags) in one transaction, and `+ New issue…` files the issue and freezes in one go. The picker's hint says which before you press it (`↵ link & freeze` / `↵ link`).

What `↵` does depends on what you are attaching and where:

| ref | → Issue | → Note |
|-----|---------|--------|
| flow / Repeater tab with a response | link + freeze | link only |
| pending flow / never-sent Repeater tab | link only; the toast says `not frozen: …` and why | link only |
| result selected in the Fuzzer | recorded in History, then link + freeze; the session is linked too | recorded in History, then link to it and the session |
| fuzz / miner session | link only (no single exchange) | link only |

A note owns no evidence, so it always takes the pointer alone. A missing exchange never blocks the link, and a toast names why no copy was taken (`linked to issue #3 · not frozen: repeater #2 has never been sent…`). The drift and byte-cost questions still come first, and answering "no" to either still files the link. `⇧F` (**Add issue**) from History freezes the same way: the marked flows are copied as the form opens.

On an issue that is already linked, `f` on a live row of its RELATED card (or `f` in `Space` → **Manage links**) freezes that link. Use it for older links, links filed while the source had no exchange, and links added headless. RELATED lists **LIVE** and **FROZEN** rows apart. A frozen row names its source (`hist #12`, `repeater #3`), the time of the copy, its status and size.

**RELATED** holds everything that backs the issue, and its first row is the flow the issue was filed from. There is no separate evidence or flow line above the card. An issue relates to traffic four ways (the flow it was filed from, its other links, the frozen copies, the retest steps), and the first three are this one list, in that order. The first row is live-badged like any other pointer, so `s` opens it in History, `↵` shows its bytes, and `f` freezes them. `o` is no longer a second key for that jump. `r` sends the row under the cursor to the Repeater (a live flow's capture, or a FROZEN row's frozen request, neither of them sent) and falls back to the first flow row when the cursor is on a session. An issue filed from a flow this project no longer has shows the row as `(gone)`. Deleting the flow itself clears the issue's pointer with it.

In RELATED, `↵` opens the selected row's exchange in a read-only viewer over the detail: the frozen bytes on a FROZEN row, and on a LIVE one the source *as it is now* (`↹` swaps request/response, `y` copies the shown pane, `esc` lands back on the row you pressed it from). A live view says so in its title (`LIVE hist #12`) and on its provenance line (`as it is now · not frozen`), because retention or the next send can still change what it shows. `f` inside it freezes what is on screen and the card becomes `FROZEN EVIDENCE #N` without closing. `s` opens the row's source in its own tab: History for a flow, the Repeater/Fuzzer/Miner tab for a session, and for a frozen row the original it was copied from when that is still the same object. On a fuzz or miner row `↵` opens the session instead, and the hint says so (`↵ open session`), since a session is a template plus a run with no single exchange to show. A row whose source is gone, or a Repeater tab that has never been sent, says so instead.

After the first snapshot exists, you can enable the optional **Evidence** tab in the tab settings. It lists the whole project archive and filters on `issue:`, `host:`, `method:`, `status:`, `confirmation:`, `source:` and `date:`. Open the linked Issue or the original History/Repeater row when it still exists, or select two snapshots with `c` to send a before/after pair to Comparer. Copy and JSON export follow the project's body-redaction policy. `r` duplicates the frozen request into a new Repeater tab but does not send it. Issue links are many-to-many and mutable. Unlinking the last Issue, or deleting an Issue, leaves an orphaned snapshot in the archive. Deleting the snapshot itself requires confirmation and lists every affected Issue link. Headless, `gori run evidence` and MCP `list_evidence` with no Issue named list that same archive, orphans included.

Each snapshot has a SHA-256 of its stored request and response. It is never pruned or replaced, and only its explicit delete removes it. A Repeater tab that has never been sent is refused rather than frozen request-only, as is a flow whose response has not landed yet. A copy over 1 MB shows its byte cost first, and a project's evidence is bounded at 256 MB. A Repeater copy pairs the tab's *saved* request (bindings unexpanded) with the last successful response the store holds. Freeze right after the send that proved the finding, when those two agree. A WebSocket copy contains its handshake, not its frame transcript. The History detail's stats line and the Repeater's RESPONSE border read `frozen ×N`. The source remains editable and its next send can still replace its response.

### Retest: the check a finding carries

Frozen evidence keeps what proved a finding. A **retest** runs it again. It is a small ordered list of Repeater sends on the Issue, each with a role and at most one expected result. For example: "send #4 first to log in, then #5 should answer 403, and #6 is the control".

Press `⇧R` (**Retest…**) on the Issue detail. `a` picks any Repeater session (it does not have to be linked to the issue), its **role** (`setup` establishes the precondition, `baseline` is the anchor a body comparison is made against, `variant` is the case under test, `control` the negative case, `cleanup` the undo), and the one result you expect: a status (`status:403`, `status:2xx`, `status:200-299`), a JSON field (`json:data.role=admin`, `json-absent:data.token`), or a comparison with the baseline (`body:same`, `body:diff`). A JSON path reads the way `--jsonpath` and session bindings read it (`data.role`, `$.items[0].id`, `items.0`, `["a.b"]`), and a path gori cannot read (`..`, `*`, a filter, an unclosed bracket) is refused when you add the step, so a `json-absent:` cannot pass on a path gori never read. Leave it empty to record the outcome and assert nothing, which suits a login step or a cleanup. `⇧J` / `⇧K` reorder, `e` edits, `d` removes, `r` runs, and `⇧R` runs while permitting the cleanup steps after a refused send.

`↹` swaps the card between the plan and the last run's result table: role, session, what was expected, what happened, and pass or fail per step. `↵` on a result row opens the History flow that step's send recorded, which holds the response the row reports. It stays openable after the Repeater tab has moved on, and a retest never overwrites the tab's stored response. The Issue detail carries a one-line summary (`retest 3 steps · last FAIL …`) once an issue has one, and nothing when it does not.

A step sends whatever its Repeater tab holds at the moment of the run. Frozen evidence keeps the request as it was, while a retest sends the current one.

Every send goes through the project's scope and Sandbox gates and is recorded in History as `src:retest`, carrying the issue and step number. Before a batch that contains a state-changing method, gori names the request count and asks first, since each of those re-runs its side effect on the target. Once gori **refuses** a send, the rest of the run is skipped, cleanup steps included, unless the operator permitted them (`⇧R` here, `--allow-cleanup` / `allow_cleanup` headless). Skipped rows say why, so a partial run never reads as a pass. A `setup` step that fails halts the measurement steps but still lets cleanup run. A `body:` comparison is `inconclusive` when no baseline is behind it or when the last `baseline` step missed its own expected result. The verdict is `pass` only when every step ran and every assertion was decided. The newest 20 runs per Issue are kept.

Headless it is [`gori run retest`](/reference/cli/#run-retest) (`run` exits `0` only on `pass`, so a fix's CI job can gate on it), and over MCP `list_retest_steps` / `add_retest_step` / `run_retest` / `list_retest_runs` / `get_retest_run`.

## Next Steps

- [MCP Server](/guide/mcp/): let an agent run scans and read issues
- [CLI Reference](/reference/cli/): `probe`, `mine`, `issues`, and `notes` flags
- [Probe Rules](/reference/probe-rules/): every built-in scan rule by id
- [Query Language](/reference/query-language/): scope your scans
