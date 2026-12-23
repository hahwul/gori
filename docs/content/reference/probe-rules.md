+++
title = "Probe Scan Rules"
description = "Every built-in Probe scan rule by id: what it checks, its category, and what an active rule costs per flow."
weight = 35
+++

This page lists every built-in rule the [Probe scanner](/guide/scanning/#probe-the-scanner) ships, under the id that the rule commands take. The [Scanning guide](/guide/scanning/#probe-the-scanner) explains what the categories mean and how passive and active scanning differ. Use this page to look up a rule before turning it on or off.

The list here matches `gori run probe rules` on a fresh project. That command, the Probe tab's **Rules** sub-tab and the MCP `list_probe_rules` tool all read one catalog. They are the authority for the build you are running, and they also show your custom rules and which rules this project has switched off.

## Turning a rule on or off {#managing}

The switch is per project. Disabling a built-in stops new detections. Findings it already produced stay in the Probe list.

| Surface | How |
|---------|-----|
| TUI | Probe tab → **Rules** sub-tab: `t` toggles the rule under the cursor, `/` filters the list |
| CLI | `gori run probe rules enable <id>` / `disable <id>`; `gori run probe rules --kind active` lists one kind |
| MCP | `set_probe_rule_enabled`, and `list_probe_rules` to read the state |

```bash
gori run probe rules --kind active          # the active rules and which are armed
gori run probe rules enable sqli_time_based # arm a rule that ships off
gori run probe rules disable sri            # stop one noisy passive check
```

A rule id is not a finding code, because one rule can raise several kinds of finding: `security_headers` files `missing_hsts`, `missing_csp` and more. `gori run probe issues` prints each finding's code. `gori run probe dismiss --code` takes that code, not the rule id.

## Passive rules {#passive}

Passive rules read traffic you have already captured (History flows and Repeater send results) and send nothing. All of them ship enabled.

| ID | Name | Category | What it checks |
|----|------|----------|----------------|
| `tech` | Technology fingerprints | `tech` | Identifies server software, frameworks, and protocols (WebSocket, gRPC, GraphQL, SSE, HTTP/2, HTTP/3) from headers and bodies. |
| `secret_in_url` | Secrets in URL | `infoleak` | Flags credentials, tokens, and JWTs carried in the request URL, where they leak via logs, history, and Referer. |
| `security_headers` | Security headers | `headers` | Checks for missing or weak HSTS, CSP (incl. report-only-only and a missing base-uri), X-Frame-Options, X-Content-Type-Options, Referrer-Policy, Permissions-Policy, and Cross-Origin-Opener-Policy. |
| `mime_confusion` | MIME type confusion | `headers` | Flags responses whose body type disagrees with the Content-Type in a way that enables MIME-sniffing XSS (HTML body under a sniffable type without nosniff; JSON served as text/html). |
| `cacheable_api` | Cacheable API responses | `headers` | Flags JSON/API responses cacheable by browsers or shared caches, which may retain tokens or PII. |
| `cookies` | Cookie flags | `cookies` | Checks Set-Cookie flags, SameSite values, Partitioned, security prefixes (including `__Http-`), and parent Domain scope. |
| `cors` | CORS misconfiguration | `cors` | Flags wildcard, null-origin, and reflected-origin CORS responses. |
| `body_leaks` | Response body leaks | `infoleak` | Scans response bodies for private IPs, stack traces, secrets, mixed content, and insecure form actions. |
| `auth` | Insecure authentication | `headers` | Flags Basic authentication and Bearer token submission over cleartext http://. |
| `graphql_introspection` | GraphQL introspection | `infoleak` | Detects enabled GraphQL introspection, which exposes the full API schema. |
| `jwt` | JWT weaknesses | `headers` | Decodes JWTs carried in Authorization/Cookie/Set-Cookie and flags alg:none, non-standard algorithms, key-injection header parameters (jku/x5u/jwk), missing expiry, and sensitive claim names. |
| `sourcemap` | Source map exposure | `infoleak` | Flags production JavaScript that points at its source map, from which the original sources can be reconstructed. |
| `sri` | Missing Subresource Integrity | `headers` | Flags cross-origin scripts and stylesheets without supported integrity metadata (supply-chain exposure). Google Fonts stylesheets are not reported, since their CSS differs per browser and no single hash fits. |
| `directory_listing` | Directory listing | `infoleak` | Detects an Apache/nginx auto-generated directory index, which enumerates files for anyone who asks. |
| `exposed_config` | Exposed configuration files | `infoleak` | Detects server configuration and diagnostic artifacts served to clients: .env, .git/config, phpinfo(), .htpasswd, wp-config credentials, and Spring actuator env. |
| `serialized_object` | Serialized object exposure | `infoleak` | Detects native-serialization blobs (Java, .NET BinaryFormatter/ViewState, PHP) in cookies, parameters, and hidden fields: the insecure-deserialization attack surface. Also flags an ASP.NET ViewState that parses whole with no MAC after it (`viewstate_mac_disabled`, High). |
| `debug_mode_exposed` | Debug mode exposed | `infoleak` | Detects framework debug mode, interactive debuggers, and profilers reachable in production (Symfony, Werkzeug/Flask, Django, Laravel, Rails, ASP.NET). |
| `subdomain_takeover` | Subdomain takeover (suspected) | `infoleak` | Flags an error page in which the hosting provider says the backing resource is unclaimed (S3/GCS bucket, GitHub Pages, Heroku, Pantheon, Shopify, Fastly, Azure, Zendesk, Vercel, Tumblr): the dangling-DNS shape an attacker can claim. |
| `cleartext_credentials` | Cleartext credential submission | `headers` | Flags a password submitted in a request body over http://, and a password input served over http://. |
| `shared_cache` | Shared-cache exposure | `headers` | Flags a Set-Cookie on a publicly cacheable response, and a reflected CORS origin cached without Vary: Origin. |
| `internal_host_leak` | Internal host disclosed in a response header | `infoleak` | Scans response headers for RFC 1918 addresses and internal-only hostnames (.local, .internal, .corp, …). |
| `ws_payloads` | WebSocket payload secrets | `infoleak` | Scans WebSocket text and binary frames for exposed secrets. |
| `dom_xss` | DOM-based XSS (suspected) | `client` | Flags a DOM taint source (location.hash, document.URL, postMessage data, …) flowing into an execution sink (innerHTML, document.write, eval, …) in the same statement of a page/bundle script. A navigation sink counts only when the source can choose the scheme or host. A source inside `encodeURIComponent()` is Low in an HTML sink. |
| `dom_clobbering` | DOM clobbering (suspected) | `client` | Flags client code that trusts a clobberable global: named HTMLCollection access (document.forms[…], document.all[…]) or the window.X = window.X \|\| … fallback idiom. |
| `prototype_pollution` | Prototype pollution (suspected) | `client` | Flags client code writing to `__proto__`/`constructor.prototype` or using pollution-prone deep-merge APIs, and requests carrying `__proto__`/`constructor[prototype]` parameters. |
| `post_message` | Cross-origin messaging (postMessage) | `client` | Flags message handlers with no origin check, postMessage(...) to a wildcard target origin, and document.domain relaxation. |
| `cspt` | Client-side path traversal (suspected) | `client` | Flags a URL-controlled value (location.hash, a router param, …) placed unencoded in the URL argument of a request call (fetch, XMLHttpRequest, axios, jQuery.ajax) in a page/bundle script. |
| `api_docs_exposed` | API documentation exposed | `infoleak` | Detects Swagger UI, OpenAPI/Swagger specs, and interactive GraphQL IDEs (GraphiQL, Playground, ReDoc) reachable in production. |
| `session_id_in_url` | Session identifier in URL | `infoleak` | Flags a known framework session identifier (PHPSESSID, JSESSIONID, ASP.NET_SessionId, …) carried in the request URL, where it leaks via logs, history, and Referer. |
| `open_cross_domain_policy` | Permissive cross-domain policy | `cors` | Flags a Flash/Silverlight cross-domain policy that grants access to all origins (`domain="*"`). |
| `bare_lf_response` | Bare-LF response head | `headers` | Flags a response head that ends lines with a bare LF instead of CRLF, where parsers can disagree on the message's framing (a response desync / splitting precondition). |
| `oauth` | Weak OAuth/OIDC authorization request | `headers` | Flags an OAuth 2.0 / OIDC authorization request using the implicit grant, the PKCE plain method, no PKCE, or no CSRF protection (no PKCE, state or nonce), per RFC 9700. |
| `llm_prompt_injection` | Prompt injection aimed at an LLM agent | `client` | Flags a response body carrying instructions aimed at an LLM: an override phrase (ignore previous instructions, NOTE TO SYSTEM), an imperative naming one of gori's action tools, or an MCP tool description that hides itself from the user. Detect only. The body is never altered. |
| `jsonp` | JSONP data exposure | `cors` | Flags a JSONP response to a cookie-bearing request: any site can load it as a script and read the data. |
| `cloud_bucket_listing` | Public cloud bucket listing | `infoleak` | Flags an S3, GCS or Azure Blob bucket that lists its objects to an anonymous request. |
| `password_hash_exposed` | Password hash in response | `infoleak` | Flags a bcrypt, argon2, crypt(3), PBKDF2 or scrypt password hash returned as a JSON value. |
| `graphql_suggestions` | GraphQL field suggestions | `infoleak` | Flags GraphQL errors that suggest valid field, argument or type names ("Did you mean …"), which recover the schema even with introspection disabled. |
| `vulnerable_js_library` | Outdated JavaScript library | `client` | Flags a page that loads a jQuery, AngularJS, Bootstrap, lodash or DOMPurify version with a published advisory, read from its script URL or banner. |
| `ntlm_info_leak` | NTLM challenge discloses internal names | `infoleak` | Decodes an NTLM type-2 challenge in WWW-Authenticate and reports the Windows domain, computer and forest names it discloses. |
| `https_downgrade_redirect` | HTTPS to HTTP redirect | `headers` | Flags an https response that redirects the browser to a cleartext http:// URL. |
| `sql_in_param` | SQL statement in request parameter | `infoleak` | Flags a query, form or JSON parameter whose value is a complete SQL statement the client wrote for the server to run. |
| `ops_endpoint_exposed` | Operations endpoint exposed | `infoleak` | Detects operations and diagnostics output served to clients by its machine format: Prometheus metrics, Go pprof and expvar, nginx stub_status, PHP-FPM status, Apache server-status, a Spring Boot Actuator index, and JVM heap dumps. |
| `source_code_disclosed` | Server-side source code disclosed | `infoleak` | Detects PHP, JSP and ASP.NET source served instead of executed: a body that opens with the language's open tag or page directive, or a raw PHP tag in an HTML page. |
| `weak_signing_secret` | Weak token signing secret | `headers` | Verifies HMAC-signed JWTs and Flask, Django and Rack session cookies against a short list of well-known default secrets. |
| `second_order_reflection` | Second-order reflection | `active` | Flags a marker an active check sent earlier when it comes back in the response to a request that did not carry it (stored XSS, second-order injection). |

## Active rules {#active}

Active rules send requests of their own. The automatic pipeline runs them only once the project's scan mode is `active` or `aggressive`. A per-flow **Run active scan** and `gori run probe --active` run them in any mode. By default they re-send only safe methods (`GET` / `HEAD`), and each unique surface is tested once. Three rules are exceptions: `graphql_introspection_active` and `graphql_batching` keep a `POST` endpoint a `POST` (a fixed read-only query in place of the captured body), and `insecure_http_methods` sends its own `OPTIONS` and `TRACE`.

The injection rules read parameters from the query, form and `multipart/form-data` fields (not files), and JSON bodies, nested values included. Of a JSON array they take the first element. A rule that changes every parameter in one request leaves JSON numbers as they are and sends nested values in a second request; a rule that asks one parameter at a time tests numbers too, sent as strings. The members that carry a GraphQL or JSON-RPC call (`query`, `method` and the like) stay as captured. When there are more parameters than a rule tests, paging and display settings (`page`, `limit`, `lang`) come after the rest.

On a script, stylesheet, image, font or media file, cache-busting and campaign parameters (`v`, `_`, `utm_*` and similar) are not probed, except in AGGRESSIVE mode.

**Cost** is the number of requests the rule sends for one flow, the same figure the Rules sub-tab shows beside the row. With a range, the rule stops as soon as the answers so far decide the result. A JSON body with nested values can double the cost of a rule that changes every parameter in one request. **Notes** marks the rules that do not run on the defaults alone:

- **off by default**: the rule ships disabled. Enable it yourself (see [above](#managing)).
- **needs unsafe**: every probe the rule sends uses an unsafe method, so it builds nothing until unsafe methods are allowed (the popup's **unsafe methods** box, `--unsafe`, or AGGRESSIVE mode).
- **needs OAST**: the rule is enabled but inert until the project has a registered [OAST](/guide/oast/) listener to mint a payload from. Its cost stays out of the estimate until then.

| ID | Name | Category | Cost | Notes | What it checks |
|----|------|----------|------|-------|----------------|
| `reflected_param` | Reflected parameter | `active` | 1 |  | Sends a canary in query, form and JSON parameters and flags unencoded reflection (potential XSS). |
| `cors_reflection` | CORS arbitrary origin | `cors` | 1-2 |  | Re-sends a request to an endpoint that does CORS with a foreign Origin, then (only if refused) a look-alike built around the front-end origin the capture shows the server trusts, or else the target's host (`https://<host>.gori-cors-<base domain>`). Flags exactly that origin echoed with `Allow-Credentials: true`: High on a 2xx, Medium on a 4xx/5xx, where the authenticated response is not observed. Drops `If-None-Match`/`If-Modified-Since`; a `*` or an echo without credentials ends the run. Recorded under `cors_arbitrary_origin` or `cors_lookalike_origin`. |
| `cors_null_active` | CORS null origin (active) | `cors` | 1 |  | Once per host, re-sends a request to an endpoint that does CORS with `Origin: null` and flags `null` echoed with `Allow-Credentials: true`. Recorded under `cors_null_origin`. |
| `forbidden_bypass` | Access-control bypass (IP headers) | `active` | 1-2 |  | Re-sends a denied (401/403) request with spoofed client-IP headers and flags a 2xx bypass. |
| `nginx_alias_traversal` | NGINX alias traversal | `active` | 1-3 |  | Re-fetches a static asset through a folded `..` (/static../static/…) and flags a byte-identical hit that a path which cannot traverse does not return. |
| `backslash_powered` | Backslash-powered scanning | `active` | 4-11 |  | Appends `\` and `\\` to each query, form or JSON parameter; flags a parameter where the lone backslash perturbs the response but the doubled one does not (server-side string interpretation). Repeats the lone backslash before reporting, and ignores digits when it compares lengths. |
| `sqli_error_based` | Error-based SQL and XPath injection | `active` | 3-5 |  | Appends a quote-breaking payload to each query, form or JSON parameter; flags a parameter where a database or XPath error signature appears in the probe response but not in the clean baseline. An XPath engine's error is recorded under `xpath_injection_error`, from the same responses. |
| `sqli_boolean_based` | Boolean-based blind SQL injection | `active` | 4-14 |  | Appends an always-true and an always-false SQL predicate to each parameter; flags a parameter whose true leg matches the baseline while its false leg diverges (blind injection with no error and no reflection). A page that repeats itself exactly is compared down to a single missing row. More than 8 requests only to confirm a candidate; `aggressive` adds the numeric and `LIKE '%…%'` contexts. |
| `sqli_time_based` | Time-based blind SQL injection | `active` | 6-10 | off by default | Injects a server-side delay (SLEEP/pg_sleep/WAITFOR) into each parameter and confirms it in the response latency across a baseline and two increasing delays. Ships off by default because every probe waits for its delay. |
| `graphql_introspection_active` | GraphQL introspection (active) | `infoleak` | 1 |  | Sends an introspection query to a GraphQL endpoint and confirms the schema is exposed. |
| `graphql_batching` | GraphQL array batching (active) | `infoleak` | 1 |  | On a captured GraphQL `POST` endpoint, sends two `__typename` queries with fresh aliases as one JSON array and flags a server that answers each in its own result: one request can then carry many login or OTP attempts past a per-request rate limit. A `GET` endpoint is not probed, since an array batch has no `GET` form. |
| `lfi_param_traversal` | Parameter path traversal | `active` | 2-5 |  | Re-fetches a file parameter through a folded `..` (file=docs/../docs/a.pdf) and flags the same content coming back. AGGRESSIVE also asks for `/etc/passwd`. Per-request tokens such as a CSRF value or a timestamp do not count as a difference. |
| `open_redirect` | Open redirect | `active` | 1-2 |  | Replaces a redirect parameter with an external host, absolute then scheme-relative, and flags a Location that follows it. |
| `host_header_injection` | Host header injection | `active` | 1 |  | Sends a synthetic X-Forwarded-Host and flags it reflected as an absolute-URL authority. A fresh query parameter keeps the probe out of shared caches. |
| `crlf_injection` | CRLF header injection | `active` | 1 |  | Injects an encoded CRLF + header in request parameters (query/form/JSON) and flags a reflected response header. |
| `path_normalization_bypass` | Access-control bypass (path normalization) | `active` | 5-10 |  | Re-requests a denied (401/403) path through normalization tricks and flags a 2xx bypass that differs from the page an unknown path gets through the same trick. Sends those controls only when a trick was served. |
| `url_rewrite_bypass` | Access-control bypass (URL-rewrite headers) | `active` | 1-3 |  | For a path that answered 401/403/404, requests / with X-Original-URL/X-Rewrite-URL naming it and flags a served 2xx. |
| `ssti` | Server-side template injection | `active` | 1-2 |  | Injects a template arithmetic polyglot (Jinja2, Twig, FreeMarker, ERB, Razor and others) and flags a parameter whose value is evaluated. |
| `nextjs_action_no_auth` | Next.js server action missing authorization | `active` | 1 | needs unsafe | Re-sends a Next.js server action (Next-Action) with the session cookie/Authorization stripped and flags a still-successful 2xx. A request whose only cookies are analytics or CDN ones is not probed. |
| `nextjs_middleware_bypass` | Next.js middleware bypass (CVE-2025-29927) | `active` | 1-3 |  | For a GET that middleware refused (a 401 or 403, or a redirect to a sign-in path or carrying the request's path back), re-sends it as captured, then with `x-middleware-subrequest` set to the middleware names (`middleware`, `src/middleware`, five times each, and `pages/_middleware`), then set to a random value. Flags a 2xx that is not the refusal page while the random value, sent after it, is still refused; stops early when the refusal does not reproduce or the names do not get through. |
| `request_smuggling` | HTTP request smuggling / desync (CL.TE/TE.CL/TE.TE, 0.CL-by-Expect, CL.0, H2.CL/H2.TE) | `active` | 6-17 | off by default · needs unsafe | Sends incomplete CL.TE/TE.CL/TE.TE or complete Expect: 100-continue framing probes (h1), or H2.CL/H2.TE downgrade probes (h2), and flags a front-end/back-end desync by a timing hang; CL.0 and the differential confirm run under aggressive+unsafe. Off by default; sends POST bodies. |
| `ssrf_oast` | Blind SSRF (out-of-band) | `active` | 1 | needs OAST | Points one query, form, or JSON URL parameter at an OAST payload and flags the finding when the server calls back. |
| `cmd_injection` | OS command injection | `active` | 1-2 |  | Appends a shell arithmetic polyglot (`;`, `\|`, newline, double- and single-quote breaks, and a cmd.exe `set /a` form) to every parameter, and asks again with different operands once a product came back; flags a parameter whose own product appears between its canaries in each. |
| `cmd_injection_time_based` | Time-based blind OS command injection | `active` | 4-6 | off by default | Appends a shell `sleep` that runs once in an unquoted, double-quoted or single-quoted argument to up to two parameters and confirms it in the response latency across two baselines and two increasing delays. Ships off by default because it deliberately waits. |
| `cmd_injection_oast` | Blind OS command injection (out-of-band) | `active` | 1 | needs OAST | Appends a shell-breakout OAST payload to a command/diagnostic parameter and flags the finding when the server's shell calls back. |
| `xxe_oast` | XML external entity (out-of-band) | `active` | 1 | needs OAST · needs unsafe | Adds one external parameter entity to an XML body; an OAST callback confirms resolution. Needs unsafe opt-in. |
| `rfi_oast` | Remote file inclusion (out-of-band) | `active` | 1 | needs OAST | Points one include-shaped parameter at a language-marked OAST resource and flags the finding when the server calls back. |
| `ratelimit_bypass` | Rate-limit bypass (spoofed client IP) | `active` | 1-5 |  | Re-sends a rate-limited (429) request as captured, then with spoofed client-IP headers, and flags it when the spoofed request is served twice while the clean one stays limited before and after. |
| `forbidden_method_bypass` | Access-control bypass (HTTP method) | `active` | 1-5 |  | Re-requests a denied (401/403) resource with a method case variant (and, under unsafe, alternate methods and method-override headers), flagging a 2xx bypass. A plain `POST` or `PUT` that is served is Low, since it may be a different, public action; an override counts only when the same method without the header is not served. |
| `insecure_http_methods` | Insecure HTTP methods | `active` | 2 |  | Sends OPTIONS and TRACE to flag Cross-Site Tracing (TRACE) and dangerous methods advertised in the Allow header. |
| `jwt_signature_not_verified` | JWT signature not verified | `active` | 1-5 |  | Re-sends a JWT-authenticated request with a corrupted signature and with alg:none; flags a tampered token served like the original while a token-less control is rejected. |
| `nosql_operator_injection` | NoSQL operator injection | `active` | 4-14 |  | Rewrites each query, form or JSON parameter as an equal / not-equal operator pair (`name[$eq]` / `name[$ne]`); flags a parameter whose equal leg matches the baseline while its not-equal leg diverges. More than 8 requests only to confirm a candidate. |
| `exposed_files_active` | Exposed configuration files (active) | `infoleak` | 8 |  | Once per origin, seeded by any captured request, sends anonymous GETs for `.git/config`, `.env`, `.DS_Store`, `server-status`, `actuator/env`, `.htpasswd` and `phpinfo.php`; confirms each by its own signature against a random-path control. Recorded under `exposed_config`, or `ops_endpoint_exposed` for `server-status`. |
| `ops_endpoints_active` | Operations endpoints (active) | `infoleak` | 4 |  | Once per origin, seeded by any captured request, sends anonymous GETs for `/metrics`, `/actuator` and `/debug/pprof/`; confirms each by its output format against a random-path control. Recorded under `ops_endpoint_exposed`. |
| `log4shell_oast` | Log4Shell JNDI lookup (out-of-band) | `active` | 1 | needs OAST | Once per origin, puts an obfuscated JNDI lookup of an OAST host in User-Agent, Referer and X-Api-Version; flags the finding when the server resolves it. |
| `java_deserialization_oast` | Java deserialization (out-of-band) | `active` | 1 | needs OAST | Replaces the first query, form or JSON field, or cookie whose value is a Java serialization stream (base64 or hex, as passive `serialized_object` recognises it, and decoding to one) with a URLDNS object graph naming the OAST host, in the same encoding; flags the finding when the server resolves the host while deserializing it. Needs a provider that sees DNS (interactsh, BOAST); with an HTTP-URL provider it plans nothing. |
| `api_docs_active` | API documentation exposed (active) | `infoleak` | 6 |  | Once per origin, seeded by any captured request, sends anonymous GETs for `/openapi.json`, `/swagger.json`, `/v3/api-docs`, `/v2/api-docs` and `/swagger/v1/swagger.json`; confirms each as a JSON document with a top-level OpenAPI 3 or Swagger 2 version key and a `paths` object, against a random-path control. Recorded under `api_docs_exposed`. |
| `websocket_origin_active` | Cross-site WebSocket hijacking (active) | `headers` | 2 |  | Re-sends an accepted, cookie-bearing HTTP/1.1 WebSocket handshake from a foreign Origin built to pass prefix, substring and undotted-suffix allowlists (`https://<host>.gori-ws-<base domain>`), once with the cookies and once without; skips a handshake that carries a secret-named URL value or a credential-shaped subprotocol; flags it when the cookie handshake is upgraded and the cookie-less one is refused outright (a 3xx, or a 4xx other than 408/429). No frames are sent. Recorded under `ws_cross_site_cookie`. |
| `oauth_redirect_uri` | OAuth redirect_uri not validated | `active` | 1-2 |  | Re-sends a captured authorization request whose answer redirected to the registered `redirect_uri`'s host, changing only `redirect_uri`: its host becomes a foreign one, then (only if refused) a look-alike that contains the registered host. Flags a redirect whose `Location`, read as a browser reads it, goes to that host, High as `open_redirect` rates a followed redirect; the title says whether a code or token went with it. Once per endpoint and `client_id`; skips PAR, JAR, `form_post` and a POST without unsafe methods. Recorded under `oauth_redirect_unchecked`. |
| `verbose_error` | Verbose error on malformed input | `infoleak` | 1 |  | Sends every query, form and JSON parameter as an array instead of a scalar in one request (`name[]=value`, `["value"]`; anti-CSRF tokens stay as sent) and flags a server stack trace or framework debug page that the captured response did not show, a trace only on a 4xx/5xx answer. No payload is sent. |
| `sourcemap_active` | Source map served (active) | `infoleak` | 1 |  | On a 2xx JavaScript response to a GET, fetches the same-origin source map the script references (or `<script>.map` when it names none) with the captured session, and confirms a version-3 map by its `version`, `sources` / `mappings` / `sections` keys. One fetch per script directory. |

## Custom rules {#custom}

Your own match rules live in the same catalog under the `custom` category, with ids like `custom_p_7`. Each one tests a string, a regex or a command against one region of every captured flow. Add them from the Rules sub-tab (`a`), with `gori run probe rules add`, or with the MCP `create_probe_rule` tool. See [Probe: the Scanner](/guide/scanning/#probe-the-scanner) for the fields, and [Process hooks](/guide/scripting/#process-hooks) for the command form.
