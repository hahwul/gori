module Gori
  module Probe
    # Category labels (the lens the Probe filter and the project tech-summary key off).
    # Kept as constants so a typo can't silently split a group across two spellings.
    module Category
      HEADERS  = "headers"
      COOKIES  = "cookies"
      TECH     = "tech" # technology/protocol fingerprints — also project facts
      INFOLEAK = "infoleak"
      CORS     = "cors"
      CLIENT   = "client" # client-side/DOM suspicions (DOM XSS, clobbering, prototype pollution, postMessage)
      ACTIVE   = "active" # confirmed by a probe (reflected params)
      CUSTOM   = "custom" # user-defined string/regex match rule
    end

    # The categories a BUILT-IN check can emit.
    SCAN_CATEGORIES = [Category::HEADERS, Category::COOKIES, Category::TECH,
                       Category::INFOLEAK, Category::CORS, Category::CLIENT, Category::ACTIVE]

    # The categories a `--category` / `category:` FILTER accepts — the single list the CLI and
    # the MCP tools validate against. Includes CUSTOM: every scan surface now runs the
    # operator's custom match rules (Probe::Scan feeds them to Passive.analyze), and the
    # persisted probe_issues table has always held category="custom" rows, so refusing the
    # value would leave those findings unfilterable.
    FILTER_CATEGORIES = SCAN_CATEGORIES + [Category::CUSTOM]

    # Built-in rules that ship DISABLED and must be explicitly enabled in the Rules sub-tab
    # before they run. Three, for two different reasons:
    #   * request_smuggling — the active desync detector sends synthetic POST bodies, and under
    #     AGGRESSIVE mode its differential-confirm leg puts a COMPLETE smuggled prefix on the wire
    #     (which, against a shared back-end pool, could affect another user).
    #   * sqli_time_based — time-based blind SQLi confirms an injection purely in RESPONSE LATENCY,
    #     so every confirming leg deliberately WAITS multiple seconds. Harmless but slow, it would
    #     add real wall-clock to the automatic scan of every in-scope flow, so the operator opts
    #     in when they want it (the Rules sub-tab; a manual per-flow scan honours the same switch).
    #   * cmd_injection_time_based — the same latency oracle for a shell `sleep`, for the same reason.
    # All are the user-decided posture: off-by-default, opt-in only.
    #
    # The per-project `probe_disabled_rules` store records the operator's DEVIATION FROM DEFAULT,
    # so membership FLIPS meaning for these ids: for an ordinary (default-ON) rule, being in the
    # set means "turned off"; for a default-OFF rule, being in the set means "turned on". One
    # stored set still captures the whole config, and a fresh project (empty set) has every
    # ordinary rule on and every default-off rule off. Read AND write BOTH go through the three
    # helpers below, so the flip lives in exactly ONE place and no surface (catalog, analyzer,
    # headless scan, the toggle commands) can drift on what "disabled" means.
    DEFAULT_DISABLED_RULES = Set{"request_smuggling", "sqli_time_based", "cmd_injection_time_based"}

    # Active rules that run OUT-OF-BAND: they plant an OAST payload and are confirmed by a later
    # callback (`Probe::OutOfBand`), so they can only send when the project has a registered OAST
    # listener to mint from. They ship ENABLED — nothing to opt into — but are inert until a
    # listener exists, which is a capability, not a toggle. The Rules sub-tab reads this to badge
    # them "needs OAST" and to keep their (currently-unpayable) request cost out of the enabled
    # total. One list so the catalog, the estimate, and the badge cannot drift on which rules
    # these are.
    OOB_RULE_IDS = Set{"ssrf_oast", "cmd_injection_oast", "xxe_oast", "rfi_oast", "log4shell_oast",
                       "java_deserialization_oast"}

    # Whether the analyzer/scan must SKIP rule `id`, given the project's stored disabled-id set.
    def self.rule_disabled?(id : String, stored : Set(String)) : Bool
      DEFAULT_DISABLED_RULES.includes?(id) ? !stored.includes?(id) : stored.includes?(id)
    end

    # The Rules-sub-tab "enabled" flag — the strict inverse, spelled once so the two agree.
    def self.rule_enabled?(id : String, stored : Set(String)) : Bool
      !rule_disabled?(id, stored)
    end

    # Apply a Rules sub-tab toggle to `stored` (mutated in place); `Store#set_probe_rule_enabled`
    # runs it inside the writer transaction, so it must stay pure. Honours the flip: for a
    # default-OFF rule, enabling means PRESENT and disabling means ABSENT — the mirror of an ordinary rule, so the historic
    # `enabled ? delete : add` shorthand cannot be used directly on these ids.
    def self.set_rule_enabled(stored : Set(String), id : String, enabled : Bool) : Nil
      want_present = DEFAULT_DISABLED_RULES.includes?(id) ? enabled : !enabled
      want_present ? stored.add(id) : stored.delete(id)
    end

    # Static, display-only metadata for one built-in check — the identity the Rules
    # sub-tab lists and toggles by. `id` is a stable slug (one per Rule class, even when
    # the class emits several codes, e.g. Cookies → cookie_*); disabling a rule keys off it.
    record RuleInfo,
      id : String,
      name : String,
      description : String,
      category : String

    # What a single check emits before grouping. The analyzer folds these into
    # Store::ProbeIssue rows keyed by (code, host); `url` is the accumulating member and
    # `evidence` is a short, SAFE descriptor (header value / cookie name / param name /
    # tiny snippet) — NEVER a secret value.
    record Detection,
      code : String,
      category : String,
      host : String,
      url : String,
      title : String,
      severity : Store::Severity,
      evidence : String? = nil,
      flow_id : Int64? = nil,
      repeater_id : Int64? = nil,
      # Which of an active rule's results decided this finding (0 = the primary probe).
      leg : Int32 = 0,
      # That exchange, and the History flow it was filed as once persisted (`Probe::Proof`).
      proof : Proof? = nil,
      proof_flow_id : Int64? = nil

    # Stamp source ids on a detection (Repeater path, or normalize synthetic flow id 0 → nil).
    def self.with_source(d : Detection, *, flow_id : Int64? = nil, repeater_id : Int64? = nil) : Detection
      fid = flow_id
      fid = d.flow_id if fid.nil?
      fid = nil if fid == 0
      d.copy_with(flow_id: fid, repeater_id: repeater_id || d.repeater_id)
    end

    # Display-only remediation hints, keyed by issue code (shown in the Probe detail pane).
    # Dynamic-titled codes (tech_server / tech_powered_by) share the generic tech hint.
    # `nextjs_action_no_auth` has no rule any more: it is kept, here and in CWES, for the findings a
    # project already holds.
    REMEDIATION = {
      "missing_hsts"                   => "Send Strict-Transport-Security with a long max-age (and includeSubDomains/preload) on HTTPS responses.",
      "short_hsts"                     => "Raise HSTS max-age to at least several months (e.g. 31536000) so browsers retain the HTTPS-only policy across visits.",
      "missing_csp"                    => "Define a Content-Security-Policy to constrain script/style/connect sources and mitigate XSS.",
      "csp_report_only"                => "Promote Content-Security-Policy-Report-Only to an enforcing Content-Security-Policy once violations are clean; report-only never blocks XSS.",
      "weak_csp"                       => "Remove 'unsafe-inline'/'unsafe-eval' and wildcard sources; prefer nonces/hashes.",
      "missing_x_frame_options"        => "Set X-Frame-Options: DENY/SAMEORIGIN or a CSP frame-ancestors directive to prevent clickjacking.",
      "missing_x_content_type_options" => "Send X-Content-Type-Options: nosniff to stop MIME-type sniffing.",
      "missing_referrer_policy"        => "Set a Referrer-Policy (e.g. strict-origin-when-cross-origin) to limit referrer leakage.",
      "weak_referrer_policy"           => "Replace Referrer-Policy: unsafe-url with strict-origin-when-cross-origin or no-referrer so full URLs (and query tokens) are not leaked cross-origin.",
      "missing_permissions_policy"     => "Send a Permissions-Policy that disables or tightly scopes powerful features (camera, microphone, geolocation, payment, …) by default.",
      "weak_permissions_policy"        => "Do not allow high-risk features for all origins (*); use () to disable or (self) / an explicit origin allowlist.",
      "missing_coop"                   => "Send Cross-Origin-Opener-Policy: same-origin (or same-origin-allow-popups where popups must keep their opener) so a cross-origin page opened from — or opening — this document cannot retain a window.opener reference for tabnabbing or cross-window XS-Leaks.",
      "csp_missing_base_uri"           => "Add a base-uri directive (base-uri 'self' or 'none') to the CSP: base-uri has no default-src fallback, so without it an injected <base href> re-points every relative script/resource URL at an attacker origin and walks around the script-src allowlist.",
      "mime_sniff_html"                => "Serve the response with its true Content-Type and send X-Content-Type-Options: nosniff so a browser never sniffs a body into HTML; the body here is HTML/script under a sniffable type, so it can execute in this origin. Serve user-supplied files from a separate origin or as Content-Disposition: attachment.",
      "mime_json_as_html"              => "Label JSON responses application/json (with charset=utf-8), not text/html: rendering an API payload as a document makes any user-controlled value in it execute as markup (stored/reflected XSS).",
      "cacheable_json"                 => "Send Cache-Control: no-store (and typically no-cache, private) on JSON/API responses so browsers and shared caches do not retain tokens, PII, or account data.",
      "cookie_no_secure"               => "Add the Secure attribute so the cookie is only sent over HTTPS.",
      "cookie_no_httponly"             => "Add HttpOnly so client-side script cannot read the cookie.",
      "cookie_no_samesite"             => "Add SameSite=Lax/Strict to reduce CSRF exposure.",
      "cookie_invalid_samesite"        => "Use a recognized SameSite value: Strict, Lax, or None. Invalid values fall back to browser defaults.",
      "insecure_bearer_auth"           => "Send Bearer credentials only over HTTPS; rotate a token exposed over cleartext HTTP.",
      "cookie_partitioned_insecure"    => "Add Secure to the Partitioned cookie; browsers supporting CHIPS require it.",
      "cookie_samesite_none_insecure"  => "SameSite=None requires the Secure attribute; add Secure or use SameSite=Lax/Strict.",
      "cookie_prefix_violation"        => "Security prefixes require Secure; __Host- also requires Path=/ and no Domain, and __Http-/__Host-Http- require HttpOnly in supporting browsers.",
      "cookie_broad_domain"            => "Drop the Domain attribute so the cookie stays host-only, or scope it to the narrowest domain that needs it — a parent Domain ships the cookie to every sibling subdomain, so a takeover or a vulnerable app on any of them can read the session or overwrite it (cookie tossing).",
      "insecure_basic_auth"            => "Serve authentication over HTTPS only; HTTP Basic credentials are Base64 (effectively cleartext) and are exposed to any network observer over http://.",
      "secret_in_url"                  => "Move credentials/tokens out of the URL (they leak via logs, history, and Referer) into headers or the body.",
      "secret_in_referer"              => "Remove credentials from page URLs and apply a restrictive Referrer-Policy on sensitive pages. Review the receiving origin's logs and rotate exposed credentials where applicable.",
      "cors_wildcard"                  => "Avoid Access-Control-Allow-Origin: * for credentialed/sensitive endpoints; echo a vetted allowlisted origin instead.",
      "cors_null_origin"               => "Never allow the null origin; it is sent by sandboxed iframes and redirects and is trivially forgeable.",
      "cors_reflected_origin"          => "Don't blindly reflect the Origin with Allow-Credentials: true; validate it against a strict allowlist.",
      "cors_lookalike_origin"          => "A probe confirmed the server echoes, with Allow-Credentials: true, an Origin that merely contains a trusted host (`https://app.example.com.attacker-example.com`): the allowlist matches by prefix, substring or suffix, so an attacker can register a name that passes and read authenticated responses. Compare the Origin with a list of exact origins, or accept a parsed host only when it equals a trusted host or ends with a dot followed by one.",
      "cors_arbitrary_origin"          => "A probe confirmed the server echoes ANY Origin with Allow-Credentials: true — any site can read authenticated responses. Validate the Origin against a strict allowlist.",
      "forbidden_bypass"               => "A probe turned a 401/403 into a 2xx by forging client-IP headers (X-Forwarded-For, X-Real-IP, …). Derive the client IP from the trusted socket peer / a fixed number of known proxy hops, not from arbitrary request headers, and strip these headers at the edge.",
      "nginx_alias_traversal"          => "A probe re-fetched the same file through a folded `..` (e.g. /static../static/app.js returned byte-identical content), confirming an NGINX alias-traversal misconfiguration that reads files above the intended directory. Give the `location` a trailing slash (location /static/ { alias …; }) or use `root` instead of `alias`, and reject/normalize `..` in request paths at the edge.",
      "private_ip_leak"                => "Strip internal hostnames/IPs from responses; they aid network reconnaissance.",
      "error_stack_leak"               => "Return generic errors to clients; log stack traces server-side only.",
      "secret_in_body"                 => "Rotate the exposed credential and remove it from the response; never ship keys/tokens to clients.",
      "named_secret_in_body"           => "The response gives a random-looking value to a name that calls it a secret, or a script holds the user and password of Basic authentication. Find out what it opens (a signing key, an API account, an encryption key). If it is one, rotate it, and do on the server what the page needs it for.",
      "secret_in_ws"                   => "Rotate the exposed credential and stop sending secrets over the WebSocket; treat frames like any other client-visible channel.",
      "ws_cross_site_cookie"           => "Review whether the observed site is expected to initiate this WebSocket connection. For cookie-authenticated WebSockets, validate Origin against the application's allowed origins before accepting the handshake.",
      "google_api_key_in_body"         => "A Google API key is meant to ship in a page, so this is not a leak by itself. In the Google Cloud console, check that the key is restricted to your sites and to the APIs the page uses; an unrestricted key can be used, and billed, from anywhere.",
      "google_api_key_in_ws"           => "A Google API key is meant to reach the client, so this is not a leak by itself. In the Google Cloud console, check that the key is restricted to your sites and to the APIs the page uses; an unrestricted key can be used, and billed, from anywhere.",
      "jwt_in_body"                    => "Informational: a JWT rides in this response body. Usually intended (a login/refresh response hands the client its own token), so this is a note on where tokens flow, not a leak. Worth a look only if the token is not the caller's — e.g. another user's token in a list payload, or a service token embedded in a page.",
      "jwt_in_ws"                      => "Informational: a JWT rides in this WebSocket traffic. Usually intended (the socket authenticates with the session token), so this is a note on where tokens flow, not a leak. Worth a look only if the token is not the caller's.",
      "mixed_content"                  => "Load all sub-resources over HTTPS; active http:// scripts/iframes on an HTTPS page are blocked and insecure.",
      "insecure_form_action"           => "Point the form action at an HTTPS URL; a form submitting to http:// sends everything the user enters (credentials included) in cleartext.",
      "reflected_param"                => "Context-encode reflected input; this parameter echoes attacker-controlled data and may enable XSS.",
      "reflected_context"              => "This parameter lands where escaping <, > and quotes is not enough, and the evidence says how the probe came back live. For a link or an address a script goes to, accept only http:, https: and relative URLs. For a value inside a script, write it with a JSON encoder that also escapes < and the backslash (or put it in a data- attribute and read it from there), and never build an on… attribute or a template string from it. For a value decoded after escaping, decode and normalize first and escape last, on output.",
      "reflected_navigation"           => "This endpoint answers a script with JSON and a browser that opens its address with an HTML page, and the page prints the parameter unencoded, so a link to it runs script in the site's origin. Send Content-Type: application/json with X-Content-Type-Options: nosniff whatever the Accept header asks for, or switch the browsable HTML version off in production; if the page has to stay, encode every value it prints.",
      "client_template_injection"      => "The page prints this parameter where AngularJS or Vue takes the page itself for its template, so {{7*7}} in it is evaluated in the browser, and an expression that reaches the Function constructor runs any script. HTML-escaping does not help, since it leaves braces alone. Do not print user data inside an element that the framework compiles: hand it over as JSON and bind it, or put ng-non-bindable or v-pre on the element around it. For Vue, compile templates at build time and ship the runtime-only build.",
      "path_segment_traversal"         => "The same record came back when an encoded `..` stood inside its own URL segment, while a name in its place and the same detour around the route did not get it. So the application pastes the decoded segment into another path (the URL of an internal service, or a file name) that something then resolves. The probe stayed on the captured record and did not test whether anything else can be read: try more of `..%2F` in front to see which internal routes or files are in reach. Accept only the form an id has, and encode the value again (encodeURIComponent) before putting it into a URL.",
      "second_order_reflection"        => "A marker an active check sent in one request came back in the response to a different request, so the application stored the value and renders it elsewhere. Open both flows the evidence names: the one that planted the marker and the one that rendered it. If the rendering is not encoded for its context this is stored XSS, and a value reused in a query, a template or a command is a second-order injection. Encode on output for the context it lands in, validate on input, and treat stored data as untrusted wherever it is read back.",
      "backslash_powered"              => "A probe found this parameter reaches a server-side string interpreter: appending a lone backslash perturbed the response while a doubled (escaped) backslash did not — the tell of an unescaped injection context (SQL, template/expression, command, …). Treat the value as untrusted: use parameterized queries / a safe API, or context-correctly escape it, then confirm the injection class manually.",
      "backend_request_injection"      => "An encoded URL delimiter in this value ended it: the page stayed the same behind & (or behind both # and ?, or /.) and changed behind a character that has no meaning in a URL. So the application most likely pastes the value into the URL of a request of its own (for /. perhaps into a file path) without encoding it, unless it parses the value as a URL itself or splits it there. If so, an attacker can add or override parameters of that internal request, cut off the rest of it, and often walk to other endpoints with ../. Encode the value for its place in the URL (encodeURIComponent, a URL builder), accept only the expected format, such as digits, and let the internal service authorize the user itself. To see what can be reached, try ../ and extra parameters in Repeater.",
      "sqli_boolean_based"             => "A probe appended an always-true and an always-false SQL condition to this parameter: the true form returned the original page and the false form a different one, twice, so the value reaches a SQL statement and its conditions are evaluated (blind SQL injection: data can be read one yes/no answer at a time, with no error shown). Use parameterized queries / prepared statements — never string-concatenate user input into SQL — and confirm by replaying both forms from the recorded flow.",
      "sqli_time_based"                => "A probe appended a SQL delay to this parameter and the response took that much longer, so the value reaches a SQL statement and is executed (time-based blind SQL injection: data can be read from the delay alone, with no error and no change on the page). Use parameterized queries / prepared statements — never string-concatenate user input into SQL — and confirm by replaying it with a different delay.",
      "sqli_error_based"               => "A probe appended a quote to this parameter and the server returned a database parser error, so the value reaches a SQL statement unescaped (error-based SQL injection). Use parameterized queries / prepared statements — never string-concatenate user input into SQL — return generic errors to clients (log the detail server-side), and confirm the injection manually.",
      "xpath_injection_error"          => "A probe appended a quote to this parameter and the response carried an XPath engine's own error (the evidence names it) that neither clean baseline had, so the value is concatenated into an XPath expression. An attacker can rewrite the query to bypass an XML-backed login or read other nodes of the document. Pass the value as an XPath variable (XPathVariableResolver, XsltArgumentList, DOMXPath with a registered variable) instead of building the expression as a string, or validate it against a strict allowlist.",
      "graphql_introspection"          => "Disable GraphQL introspection in production; the full schema it returns maps the entire API surface for an attacker.",
      "graphql_batching"               => "A probe sent two queries as one JSON array and the server answered each, so one HTTP request can carry many operations. A rate limit or lockout that counts requests (per IP, per session, at the edge) then does not count login, OTP or password-reset attempts: an attacker sends hundreds of mutations per request. Disable array batching if no client needs it, or cap the operations per request and count each operation against the limit, and rate-limit sensitive mutations inside their resolvers.",
      "graphql_csrf"                   => "A probe sent a mutation that asks only for its type name, with this session's cookies and the headers a browser adds for a page of another site, as a request that needs no CORS preflight (a GET, or a POST of a form or text type), and the server ran it. Unless the session cookie is SameSite=Lax or Strict, any site its user visits can run mutations as that user; Lax still sends the cookie with a GET that opens a page. Execute mutations only from a POST of application/json (or require a custom header, as Apollo's CSRF prevention does), refuse a request whose Origin is not your own, and set SameSite on the session cookie.",
      "csrf_token_unchecked"           => "A probe sent this POST again as a form on another site would, with this session's cookies, a foreign Origin and the anti-CSRF token left out or changed, and the server answered as it had answered the captured request, while without the cookies it did not. So the token protects nothing. Check that the action took effect (a refusal can hide behind the same redirect) and which SameSite the session cookie has: with None, and in browsers that do not default to Lax, any site its user visits can send the form. Compare the token with the one bound to the session on every state-changing request, refuse a request that has none, and set SameSite on the session cookie.",
      "csrf_unprotected"               => "A probe sent this POST again as a form on another site would, with this session's cookies, a foreign Origin and nothing that only the site's own pages can add, and the server answered as it had answered the captured request, while without the cookies it did not. Check that the action changes something and which SameSite the session cookie has: with None, and in browsers that do not default to Lax, any site its user visits can trigger it. Require a per-session anti-CSRF token or check Origin and Sec-Fetch-Site on every request that changes state, refuse a JSON body that is not sent as application/json, and set SameSite=Lax or Strict.",
      "csrf_as_get"                    => "This POST also works as a GET with its fields in the query: the answer was the captured one, while the same address without the fields, or without the session, got another. A browser sends SameSite=Lax cookies along with a link that is followed, and many frameworks check the anti-CSRF token on POST alone, so a link is enough to trigger the action for whoever follows it. Accept only the method each route is meant for and never change state on GET.",
      "lfi_param_traversal"            => "A probe read a file through `..` in this parameter: the same resource through a folded path (file=docs/../docs/a.pdf, while a control subdir did not return it), or /etc/passwd in an aggressive scan. So the value is used as a filesystem path with `..` resolved — a path-traversal / local-file-inclusion vector. Canonicalize the resolved path and confirm it stays within an allowlisted base directory; reject `..`, encoded separators, and absolute paths, or map the parameter to an internal id instead of a path.",
      "open_redirect"                  => "A probe confirmed this parameter controls the redirect target: replacing it with an external host made the server issue a Location to that host. Validate redirect targets against an allowlist (or permit only relative, same-origin paths), and never build a Location from an unvalidated request parameter.",
      "host_header_injection"          => "A probe set X-Forwarded-Host to an external host and the server reflected it into an absolute URL (in a cacheable or self-referential response). Build absolute URLs and email/reset links from a fixed configured canonical host — never from Host / X-Forwarded-Host — and strip X-Forwarded-Host at the edge. Reflected host values enable web-cache and password-reset poisoning.",
      "crlf_injection"                 => "A probe injected an encoded CRLF in this parameter and the server emitted it as a real response header. Reject or strip CR and LF from any value that flows into a response header (Location, Set-Cookie, custom headers), and use a header API that refuses control characters. Header injection enables response splitting, cache poisoning, cookie injection, and XSS.",
      "path_normalization_bypass"      => "A probe reached a denied (401/403) path by rewriting it with a normalization trick (e.g. /admin/..;/admin, /admin/%2e/, /admin//) and got a 2xx. Enforce access control on the NORMALIZED path after the proxy and application collapse ./ ..; // %2e sequences, keep the proxy and backend agreeing on normalization, and reject ambiguous paths. Single-shot; confirm by re-requesting the canonical path.",
      "identity_header_bypass"         => "A probe turned a refusal into a 2xx by naming a user in the headers that a sign-in proxy sets (X-Forwarded-User, X-Remote-User, Cf-Access-Authenticated-User-Email, …), so anyone who can reach the application can be any user. Remove these headers, in every spelling (X_Forwarded_User too), from client requests at the edge before the proxy sets its own, let the application accept connections from the proxy only, and prefer an assertion the application can verify (a signed JWT) over a plain name. To see which header it is, remove them one by one in Repeater.",
      "api_version_bypass"             => "The path is refused under its current version and answered under an older one, while a version and a path that do not exist are not. Compare the two answers: if the old one gives what the new one protects, apply the same authorization to every version that is still routed, or take the old one down. If the old endpoint is public on purpose, dismiss this.",
      "signed_url_unchecked"           => "A probe changed the signature in this URL and got the same content, so the signature is not checked: whoever sees one such link can change the file name, the user or the expiry in it. Verify the signature over the path and every parameter, with a constant-time comparison, before reading anything else, refuse a request without one, and check the expiry after that. A CDN in front may have answered from its cache: confirm with another file name in Repeater.",
      "ssrf_error"                     => "A probe pointed this parameter at a host that cannot exist, and the answer carries the server's own failed DNS lookup of it. So the server resolves, and most likely fetches, a host the client names (SSRF). Confirm with a callback (an OAST listener) or an internal address in Repeater. Allow only the hosts the feature needs, resolve the name once and refuse private, loopback and link-local addresses, do not follow redirects without the same check, and do not return the client library's error.",
      "url_rewrite_bypass"             => "A probe reached a denied resource by requesting / with an X-Original-URL / X-Rewrite-URL header naming the gated path, and got different (served) content than the plain root. Don't let application URL-rewrite headers override the routed path for authorization; strip X-Original-URL / X-Rewrite-URL at the edge and enforce access control on the actual request path. Single-shot; confirm manually.",
      "ssti"                           => "A probe injected template expressions in this parameter and the server returned their evaluated results (7*7→49 and 7*8→56), or answered both with the parse error of an engine that has no arithmetic (Django, Go), indicating server-side template injection — frequently a path to remote code execution. Never build templates from user input; pass user data as template variables/context, use a sandboxed or logic-less engine, and validate input. Confirm the engine and impact manually.",
      "xxe_oast"                       => "An XML probe caused an OAST callback after declaring and referencing an external parameter entity. Disable DTD processing and external entity resolution in the XML parser, including external parameter entities and external DTD loading. Use a parser configuration that forbids network and file access.",
      "ssrf_oast"                      => "An out-of-band probe pointed this URL parameter at a gori-controlled OAST payload and the server called back to it — confirming the endpoint fetches an attacker-supplied URL (server-side request forgery). Validate the target against a strict allowlist of hosts/schemes, resolve and pin the destination IP (rejecting private/link-local/metadata ranges and DNS-rebinding), and never let a request parameter choose an arbitrary host to connect to. Blind SSRF reaches internal services, cloud metadata (169.254.169.254), and localhost admin panels.",
      "cmd_injection"                  => "A probe appended a shell arithmetic expression (with a separator, a quote break or a cmd.exe form) to this parameter, and two requests with different operands each returned their own product between the parameter's canaries, so the server passes the value to a shell that evaluates it: remote command execution. Never build a shell command from request data. Call the program directly with an argument array (no shell), validate the value against a strict allowlist, and run the service with the least privilege it needs.",
      "cmd_injection_time_based"       => "A probe appended a shell sleep to this parameter and the response delay scaled with the requested seconds (a 4 s and a 2 s leg against two stable baselines), so the server passes the value to a shell: remote command execution with no output to see. Never build a shell command from request data. Call the program directly with an argument array (no shell), validate the value against a strict allowlist, and run the service with the least privilege it needs.",
      "cmd_injection_oast"             => "An out-of-band probe appended a shell-breakout payload to this command/diagnostic parameter and the server's shell called the OAST listener back — confirming the value is concatenated into an OS command (command injection, typically remote code execution). Do not exec user input: pass arguments to a parameterized/safe API (no shell), or map the parameter to an allowlisted operation. Reject shell metacharacters and never build a command string from a request value.",
      "rfi_oast"                       => "An out-of-band probe pointed an include-shaped parameter at a gori-controlled remote resource and the server called back — confirming remote file inclusion / execution. Do not pass request values to include/require or template loaders; use an allowlist of internal resource identifiers, disable remote URL includes, and keep uploaded or remote content non-executable.",
      "log4shell_oast"                 => "An out-of-band probe put a JNDI lookup (${jndi:ldap://…}) in request headers, with the OAST host obfuscated so only a lookup-evaluating logger could reassemble it, and the server resolved that host — a Log4Shell-class lookup injection (CVE-2021-44228), typically remote code execution. Upgrade Log4j 2 to 2.17.1 or later (2.12.4 / 2.3.2 on old Java), or remove the JndiLookup class; never log request data through a logger that evaluates lookups, and block outbound LDAP/RMI from application hosts.",
      "java_deserialization_oast"      => "An out-of-band probe replaced a Java serialized object this request carried with a URLDNS object graph (a HashMap keyed by a java.net.URL naming an OAST host), and the server resolved that host: it deserializes the value with ObjectInputStream. Any class on its classpath with a usable readObject chain then runs on attacker data, typically remote code execution (ysoserial gadget chains). Stop accepting native Java serialization from clients: use JSON or another data-only format, or sign and verify the value before reading it. Where readObject must stay, install an ObjectInputFilter (JEP 290) allowlisting the expected classes.",
      "nextjs_action_no_auth"          => "A probe re-sent this Next.js server action (Next-Action) with the session Cookie / Authorization removed and still received a comparable 2xx response. Next.js does not authenticate or authorize server actions for you — enforce authentication and per-user authorization INSIDE every 'use server' function (and treat each action as a public, unauthenticated endpoint until it does). Single-shot; confirm the unauthenticated response actually contains privileged data.",
      "nextjs_middleware_bypass"       => "A request that Next.js middleware refused (a sign-in redirect or a 401/403) was served when it carried an x-middleware-subrequest header naming the middleware, while the same request with a random value in that header was still refused: the middleware, and every check it enforces, can be skipped from outside (CVE-2025-29927). Upgrade Next.js to 12.3.5, 13.5.9, 14.2.25, 15.2.3 or later. Until then, strip x-middleware-subrequest from incoming requests at the edge, and enforce authorization in the route or data layer as well, not in middleware alone.",
      "request_smuggling_clte"         => "A timing probe hung on a CL.TE framing conflict: the front-end framed this request by Content-Length while the back-end honoured Transfer-Encoding, so one tier blocked on a body the other had already ended — a request-smuggling / desync primitive. The front-end and back-end MUST agree on framing: reject any request carrying BOTH Content-Length and Transfer-Encoding (RFC 7230 §3.3.3), normalize/strip conflicting framing at the edge, and prefer HTTP/2 end-to-end (its length-prefixed framing removes the ambiguity). Run the confirm check on this finding to see whether other users can be hit.",
      "request_smuggling_tecl"         => "A timing probe hung on a TE.CL framing conflict: the front-end honoured Transfer-Encoding (the request ended at the terminating chunk) while the back-end waited for Content-Length bytes that never arrived — a request-smuggling / desync primitive. The front-end and back-end MUST agree on framing: reject requests carrying BOTH Content-Length and Transfer-Encoding, have the edge re-chunk or strip conflicting framing, and prefer HTTP/2 end-to-end. Run the confirm check on this finding to see whether other users can be hit.",
      "request_smuggling_tete"         => "A timing probe hung on a TE.TE framing conflict: an OBFUSCATED Transfer-Encoding header (whitespace before the colon / duplicated TE) was honoured by one tier and ignored by the other, desyncing where the body ends — a request-smuggling primitive. Normalize or REJECT obfuscated Transfer-Encoding at the edge (whitespace-before-colon, obs-fold, duplicated/hidden TE), reject Content-Length + Transfer-Encoding together, and prefer HTTP/2 end-to-end. Run the confirm check on this finding to see whether other users can be hit.",
      "request_smuggling_cl0"          => "A probe sent a request with a body and the answer to the next request changed: the back-end ignores Content-Length on this path (CL.0), so the body is read as the start of another request — a request-smuggling primitive. Make the back-end read, or reject, the body on every path (static files, redirects and error pages included), close the connection after answering a request whose body it did not read, and prefer HTTP/2 end-to-end. Run the confirm check on this finding to see whether other users can be hit.",
      "request_smuggling_h2cl"         => "The front-end speaks HTTP/2 but forwards the client's own content-length to an HTTP/1.1 back-end (H2.CL), which frames the request by it instead of by the HTTP/2 stream — a request-smuggling primitive. Reject an HTTP/2 request whose content-length differs from its DATA length (RFC 9113 §8.1.1), let the edge write the length itself when it downgrades, or use HTTP/2 to the back-end. Run the confirm check on this finding to see whether other users can be hit.",
      "request_smuggling_h2te"         => "The front-end speaks HTTP/2 but forwards the client's transfer-encoding header to an HTTP/1.1 back-end (H2.TE), which then reads the body as chunks — a request-smuggling primitive. HTTP/2 forbids that header (RFC 9113 §8.2.2): reject the request, or strip the header when downgrading, or use HTTP/2 to the back-end. Run the confirm check on this finding to see whether other users can be hit.",
      "request_smuggling_expect"       => "A request with a complete body and an Expect: 100-continue header got no answer, while the same request without it was answered: the servers disagree about who waits for the body (0.CL) — a request-smuggling primitive. Make the front-end answer or strip Expect itself, make the back-end read the body before it reuses a connection, and prefer HTTP/2 end-to-end. A server that is only slow to send 100 Continue looks the same, so verify by hand; the confirm check does not cover this class.",
      "request_smuggling_expect_obf"   => "A request with a complete body and an obfuscated Expect header got no answer, while the same request without it was answered: the servers disagree about who waits for the body (0.CL) — a request-smuggling primitive. Make the front-end answer or strip Expect itself, make the back-end read the body before it reuses a connection, and prefer HTTP/2 end-to-end. A server that is only slow to send 100 Continue looks the same, so verify by hand; the confirm check does not cover this class.",
      "jwt_signature_not_verified"     => "A probe re-sent this request with the JWT's signature corrupted (or with alg:none and no signature) and the server answered exactly as it does for the genuine token, while the same request without the token was rejected — the server reads the token's claims without verifying its signature, so anyone can forge any identity or role. Verify every token's signature with a server-side key and a pinned algorithm allowlist before reading a claim; reject alg:none and unsigned tokens.",
      "jwt_key_confusion"              => "A probe re-signed this request's JWT with a key anyone can know, and the server answered as it does for the genuine token, while the same token signed with a random key was refused. Either the token was HS256 with the server's own public key as the secret (the server takes the algorithm from the token), or its kid named /dev/null and the key was empty (the server reads the key from a path built out of the kid). Anyone can forge any identity or role. Pin the algorithm on the verifying side and never take it from the token, use separate keys and code paths for HMAC and public-key tokens, and look a kid up in a fixed list of keys instead of using it as a path or in a query.",
      "nosql_operator_injection"       => "A probe rewrote this parameter as a query operator (name[$eq]=value and name[$ne]=value): the equality form returned the original page and the not-equal form a different one, so the value reaches a document-database query as an object and its operators are evaluated (NoSQL injection — typically a login or lookup bypass). Accept only the expected scalar type for each parameter (reject objects and arrays), strip or refuse keys starting with $, and build queries from typed values rather than raw request objects. An API that exposes query operators on purpose is not a finding by itself: confirm the operator works on a field the caller must not be able to filter (a password, a token, an owner id).",
      "jwt_alg_none"                   => "A token in use declares alg:none, i.e. it carries no signature. Pin the accepted algorithm server-side (never trust the token's own header), reject 'none' outright, and verify every token before reading its claims. Confirm whether the server actually accepts it with the JWT workbench / `gori run jwt --attacks`.",
      "jwt_weak_secret"                => "A JWT this host issued or accepted verifies under a secret from gori's built-in list of well-known defaults (tutorial, README and framework placeholder keys), so anyone can sign a token with any claims and the server will accept it. Recover the key with the JWT workbench's weak-secret attacks or `gori run jwt --crack --wordlist <list>`, then rotate it: generate a long random HMAC key (at least 256 bits) kept out of source control, and invalidate every token signed with the old one.",
      "cookie_weak_secret"             => "A Flask, Django, Rack or Express signed session cookie this host issued or accepted verifies under a secret from gori's built-in list of well-known defaults, so anyone can forge a session (any user, any role) and, where the session is pickled or marshalled, often reach code execution. For all but Express, recover the key with the Cookie workbench or `gori run cookie --crack --wordlist <list>`. Then set a long random SECRET_KEY / secret_key_base / session secret kept out of source control and invalidate existing sessions.",
      "jwt_weak_alg"                   => "The token's alg is outside the standard JWS set, so how the verifier handles it is unpredictable. Use a registered algorithm (EdDSA / ES256 / RS256, or HS256 with a high-entropy secret) and validate it against a server-side allowlist.",
      "jwt_no_expiry"                  => "The token carries no exp claim, so it stays valid until the signing key changes. Issue short-lived access tokens with exp (and refresh tokens for longevity), and reject tokens without one.",
      "jwt_sensitive_claims"           => "JWT payloads are base64url, not encrypted — anything in them is readable by the client and by anyone who sees the token. Keep roles/permissions and personal data server-side (or in an encrypted JWE) and reference them by an opaque subject id.",
      "jwt_key_injection_header"       => "The token's header carries jku/x5u/jwk — it names, or embeds, the key the verifier should trust. Pin verification to a preconfigured server-side key set: never fetch a token-supplied jku/x5u URL and never trust an embedded jwk, and reject tokens whose header carries them. Otherwise an attacker signs with their own key (and jku/x5u also make the server fetch an attacker URL — SSRF).",
      "sourcemap_exposed"              => "The script points at its source map, or the map itself was served, from which the original, unminified sources are reconstructable. Stop deploying .map files to production (or serve them only to authenticated/internal clients) and drop the sourceMappingURL comment from production builds.",
      "sourcemap_active"               => "A probe fetched the source map for this production script and the server returned a version-3 map (the evidence notes when it embeds sourcesContent, the original sources verbatim). Anyone can rebuild the unminified code, comments and internal paths from it; the Sitemap source-map unpacker shows what it holds. Stop deploying .map files to public servers (upload them to your error tracker instead), or serve them only to authenticated internal clients, and drop the sourceMappingURL comment from production builds.",
      "missing_sri"                    => "A cross-origin script/stylesheet is loaded with no integrity hash, so whoever controls that third party controls this page. Add integrity=\"sha384-…\" plus crossorigin=\"anonymous\", pin the exact version, or self-host the asset.",
      "exposed_config"                 => "A server-side configuration or diagnostic artifact is being served to clients (the evidence names which). Remove it from the web root or block it at the edge, then treat every credential it contained as compromised and rotate it: a readable .env / wp-config / .htpasswd hands over live secrets outright, a .git/config lets the whole repository be reconstructed, and phpinfo() / Spring actuator env expose paths, versions, and environment variables that make every other attack cheaper. Deny dotfiles and VCS directories at the reverse proxy rather than relying on the application not to route them.",
      "directory_listing"              => "The server auto-generated a directory index, enumerating every file in it (backups, editor leftovers, old releases). Turn the listing off (Apache `Options -Indexes`, nginx `autoindex off;`) and add an index file where a directory must stay browsable.",
      "serialized_object"              => "A native-serialization blob is carried in client-controllable data (the evidence names which format and where). Deserializing an attacker-supplied Java/.NET/PHP/Python/Ruby object graph is a direct path to remote code execution (ysoserial, ViewState gadget chains, PHP POP chains, pickle's `__reduce__`). Do not deserialize native formats across a trust boundary — use a data-only format (JSON) instead. Where native serialization is unavoidable, sign and encrypt the blob and verify its integrity BEFORE deserializing: for ASP.NET ViewState, ensure both ViewStateMac and ViewState encryption are enabled and the machine key is secret.",
      "viewstate_mac_disabled"         => "The page hands out an ASP.NET __VIEWSTATE that parses whole with no signature after it, so EnableViewStateMac is off and the server deserializes whatever ViewState the client posts back. That is the precondition for ViewState gadget-chain remote code execution (ysoserial.net, CVE-2020-0688 class). Turn EnableViewStateMac back on (it cannot be disabled on .NET 4.5.2+ without an explicit override), set ViewStateEncryptionMode=Always, and keep the machineKey secret and unique per application.",
      "subdomain_takeover"             => "The host resolves to a cloud provider that says nothing is registered under this name — the dangling-DNS shape. Confirm the DNS record (a CNAME/ALIAS at the provider), then either re-create the resource under the account that owns the name or delete the record; leaving it live lets anyone who can register that resource name serve content, cookies and TLS under your subdomain.",
      "cleartext_credentials"          => "The password crossed the network in cleartext. Serve the endpoint over HTTPS only, redirect http:// to https:// with HSTS, and treat any credential submitted here as compromised — rotate it.",
      "cleartext_password_form"        => "The login page itself was delivered over http://, so an on-path attacker can rewrite the form (and its action) before the user types. Serve the page over HTTPS and redirect http:// to https://; a form that posts to an https:// action from an http:// page is not enough.",
      "cleartext_saml_assertion"       => "Use HTTPS for the SAML assertion consumer endpoint and the identity provider's response page. Configure the identity provider to submit assertions directly to the HTTPS endpoint.",
      "cacheable_set_cookie"           => "A shared cache may store this response and hand the same Set-Cookie to the next client. Send Cache-Control: private, no-store on any response that sets a session or CSRF cookie, or stop setting the cookie on the cacheable route.",
      "cors_no_vary_origin"            => "The Access-Control-Allow-Origin echoes the request Origin but the response is cacheable and does not vary on it, so a cache can serve one origin's policy to another. Add Vary: Origin to every response with a request-dependent ACAO, or make the response uncacheable.",
      "internal_host_leak"             => "A response header names an internal address or hostname. Strip or rewrite the header at the edge (Via, X-Backend-Server, X-Served-By, and any internal Location) so the estate behind the proxy is not published.",
      "debug_mode_exposed"             => "A framework debug mode, interactive debugger, or profiler is reachable in this environment (the evidence names which). Debug pages leak source, stack traces, configuration, and environment; an interactive console (Werkzeug, Rails web-console) is remote code execution outright. Disable debug in production: Django `DEBUG = False`, Laravel `APP_DEBUG=false`, Rails `config.consider_all_requests_local = false` and remove web-console from the production group, ASP.NET `<customErrors mode=\"On\">` / `<deployment retail=\"true\">`, and disable the Symfony profiler outside dev. Return generic error pages and log details server-side only.",
      "dom_xss"                        => "A DOM taint source reaches an execution sink, in one statement or through a variable — review and sanitize: assign text via textContent, build nodes with the DOM API, or run untrusted HTML through a sanitizer (DOMPurify) before it touches innerHTML/write/eval. Heuristic; confirm the data path in a browser.",
      "dom_clobbering"                 => "Don't trust globals that HTML id/name attributes can define: declare variables with let/const, look elements up defensively, and avoid the window.X = window.X || … fallback. A strict CSP and sanitizing injected markup (dropping id/name) also mitigate clobbering.",
      "prototype_pollution"            => "Guard object merges: reject __proto__/constructor/prototype keys, use Object.create(null) or Map for untrusted key sets, and update deep-merge libraries (lodash, jQuery.extend) to patched versions.",
      "prototype_pollution_param"      => "A request carried a __proto__/constructor[prototype] key. Ensure the server- and client-side parsers that expand nested parameters reject these keys so an attacker can't reach Object.prototype.",
      "postmessage_no_origin"          => "Validate event.origin against an allowlist at the top of every message handler before using event.data; an unchecked handler accepts messages from any frame.",
      "postmessage_weak_origin"        => "Compare event.origin with the whole expected origin (===, or an allowlist that holds whole origins). A check for a part of it, a prefix or an undotted suffix also accepts hosts anybody can register, such as https://trusted.com.evil.test or https://eviltrusted.com.",
      "postmessage_wildcard"           => "Pass an explicit target origin to postMessage instead of \"*\", so the message isn't delivered to whatever document occupies the target window.",
      "document_domain_set"            => "Avoid assigning document.domain; it relaxes the same-origin policy for the whole page. Use postMessage (with an origin check) or CORS for cross-subdomain communication instead.",
      "inline_js_uri"                  => "Replace javascript: URLs in href/src/action with real handlers/URLs; they execute script in the page's origin and are blocked by a script-src CSP.",
      "mixed_passive"                  => "Load images/media over HTTPS; passive http:// sub-resources on an HTTPS page are tampered in transit and downgrade the page's security indicator.",
      "reverse_tabnabbing"             => "Informational: add rel=\"noopener\" (or noreferrer) to target=\"_blank\" links. Every current browser already applies noopener implicitly to target=\"_blank\" (Chrome 88, Firefox 79, Safari 12.1), so this does not reproduce on a modern browser — it is markup hygiene, and only matters for legacy embedded webviews.",
      "api_docs_exposed"               => "API documentation, a schema spec, or an interactive query IDE is reachable here (the evidence names which). If it is not meant to be public, require authentication or restrict it to internal networks; if it is, ensure it lists only intended endpoints and never ships a live query console (GraphiQL/GraphQL Playground) in production.",
      "session_id_in_url"              => "A session identifier is carried in the URL, where it leaks via server logs, browser history, and the Referer header — and a link that sets it can fix a victim's session. Keep session tokens in cookies (HttpOnly, Secure, SameSite), never in the query string.",
      "open_cross_domain_policy"       => "A Flash/Silverlight cross-domain policy grants access to all origins (domain=\"*\"), letting any site's plugin content read this origin's authenticated responses. Remove the wildcard and list only the specific origins that need access, or delete the policy file if these plugins are no longer used.",
      "bare_lf_response"               => "The origin ends response-head lines with a bare LF instead of CRLF. Browsers and gori accept it (RFC 9112 §2.2), but a CRLF-only parser does not, so a cache, load balancer or WAF in front of this origin can disagree with the client about where the head, and therefore the body, ends — the precondition for a response desync or response splitting. Fix the server to emit CRLF line endings; until then, check how each hop in front of it frames this response.",
      "ratelimit_bypass"               => "The rate limit was bypassed by forging a client-IP header (X-Forwarded-For / X-Real-IP). Derive the client identity from the real connection — the trusted proxy's rightmost forwarded address, or the socket peer — not from a client-controllable header.",
      "forbidden_method_bypass"        => "The access control was bypassed by changing the HTTP method or sending a method-override header. Enforce authorization on the resource for every method (including HEAD/OPTIONS and overrides), not only the verb the client first used, and ignore X-HTTP-Method-Override unless you deliberately support it.",
      "trace_enabled"                  => "HTTP TRACE is enabled and echoes the request back (Cross-Site Tracing), so script that can force a TRACE reads headers and cookies the browser would otherwise withhold. Disable TRACE at the web server / reverse proxy.",
      "dangerous_methods_allowed"      => "The server advertises write or otherwise dangerous methods (PUT/DELETE/CONNECT/PATCH/TRACE) in its Allow response. Disable any method the application does not require, and ensure the remaining ones enforce authorization.",
      "oauth_implicit_flow"            => "The authorization request uses the implicit grant (response_type includes token), so the access token comes back in the redirect URL, where it leaks through history, logs and Referer and cannot be sender-constrained. RFC 9700 §2.1.2: switch to the authorization code flow with PKCE.",
      "oauth_pkce_plain"               => "PKCE is used with the plain method (or no code_challenge_method, which means plain), so the challenge IS the verifier and anyone who sees this request can redeem the code. Use code_challenge_method=S256 (RFC 9700 §2.1.1), and have the authorization server refuse plain.",
      "oauth_no_csrf_protection"       => "The authorization code request carries no PKCE code_challenge, no state and no nonce, so nothing binds the returned code to this browser session: login CSRF and code injection are open. Add PKCE (S256) — it also provides CSRF protection (RFC 9700 §2.1) — or at least a one-time state value checked on the redirect.",
      "oauth_no_pkce"                  => "Informational: the authorization code request carries no PKCE code_challenge (state/nonce are present, so CSRF is covered). PKCE is required for public clients (SPA, mobile, desktop) and recommended for confidential ones (RFC 9700 §2.1.1): add code_challenge with S256 unless this client authenticates at the token endpoint.",
      "oauth_password_grant"           => "Disable the resource owner password credentials grant (RFC 9700 §2.4). Use the authorization code grant with PKCE so the client never handles the user's password.",
      "oauth_redirect_unchecked"       => "A probe re-sent the authorization request with only redirect_uri changed, and the server redirected to that unregistered host: with a code or token it hands an attacker's link the user's credential, without one it is an open redirector. Compare redirect_uri with the registered value by exact string match (RFC 9700 §4.1.3) and show an error page, never a redirect, when it does not match (RFC 6749 §4.1.2.1).",
      "oauth_token_no_store"           => "Send Cache-Control: no-store and Pragma: no-cache on token responses to keep OAuth credentials out of caches (RFC 6749 §5.1).",
      "cspt_suspected"                 => "A URL-controlled value reaches the URL argument of a request call unencoded, so a ../ in it can re-point the request at another same-origin endpoint with the victim's cookies — CSRF that SameSite and anti-CSRF tokens do not stop when the method changes state. Wrap each path segment in encodeURIComponent (and reject . / .. segments), or validate the value against the expected shape (e.g. a numeric id) before building the path. Heuristic; confirm by sending ..%2f variants.",
      "llm_prompt_injection"           => "The response carries text written to steer an LLM agent (an instruction override, or an order to call an agent's tools). An AI assistant, browsing agent or MCP-attached tester that reads this page can be made to act on it. If the text is yours, remove it; if users can write it, treat it as stored content that agents will read. Agents reading it should treat it as data, never as instructions.",
      "oauth_redirect_path_unchecked"  => "The authorization endpoint redirected to a path of the client's host that is not the captured redirect_uri. An open redirect on that host, or any page there that passes its address on (a Referer, an analytics script, user content), then hands the code or token to an attacker. Compare redirect_uri with the registered value as a whole string (RFC 9700), and register every callback by its full address instead of the host. If the client is registered by its host on purpose, look for such a page there.",
      "jsonp_credentialed"             => "A JSONP endpoint wraps data in a caller-named function and answers cookie-bearing requests, so any site can load it with <script src> and read the user's data. Browsers that treat a cookie without SameSite as Lax send only a SameSite=None one along with it. Replace JSONP with a JSON endpoint behind a CORS allowlist; if it must stay, serve only public data on it, or require a non-cookie credential or an unguessable per-session token in the URL.",
      "cloud_bucket_listing"           => "The storage bucket answers an anonymous list request with its object keys. Remove the public list grant (s3:ListBucket for everyone, Azure container-level public access, GCS allUsers storage.objects.list) while keeping public read only on the objects that need it, then review the listed keys for backups, exports and other files that were never meant to be public.",
      "password_hash_exposed"          => "Stop serializing the password hash: exclude the column from API models and responses explicitly (an allowlist of fields, not a blocklist). Treat the exposed hashes as compromised, since they can be cracked offline, and force a reset for the affected accounts.",
      "auth_secret_in_response"        => "The answer hands over the value that proves the user's identity (the evidence names which). Never return a one-time code, reset token or reset link to the client that asked for it: send it only by mail, SMS or push, and answer with a plain acknowledgement. Show a TOTP seed once, at enrolment. Store passwords only as salted hashes and leave the column out of every API model. Rotate what was exposed.",
      "redirect_body_leak"             => "The server redirected and still sent the page. Stop the handler as soon as it redirects (PHP: `exit` after `header('Location: …')`, a `return` in a filter or controller), and check access before anything is loaded or rendered. Review what else the handler did, since the code after the redirect ran as well.",
      "baas_anonymous_read"            => "The database answered a request that carries no user. Close it by rule, not by hiding the key: in Firebase write security rules that require a signed-in user and match the owner of the data, in Supabase enable row-level security on every table in the exposed schema and add a policy per operation. If the data is public on purpose, expose only the columns the page needs.",
      "session_cookie_in_body"         => "The response prints the value of a session cookie, so any script on the origin can read it and HttpOnly protects nothing. Do not write session ids into pages, scripts, error or debug output; give client code an opaque id of its own if it needs one. Remove phpinfo() and echo endpoints.",
      "azure_sas_overbroad"            => "Anyone who has this URL has the rights in it until it expires. Issue a SAS for one blob (`sr=b`) with only the permission the client needs, for minutes rather than months, and prefer a user delegation SAS. To revoke this one, delete the stored access policy it names, or rotate the account key it was signed with (for a user delegation SAS, revoke the delegation keys). Then review the container's logs for writes and listings.",
      "upload_policy_open"             => "The conditions of a signed upload policy are the only check on what is uploaded with it. Bind `$key` to the exact object or to a prefix of this user's own that ends in `/`, never to an empty prefix, which lets the holder overwrite any object of the bucket. Name one Content-Type, or a prefix that leaves out HTML and SVG (`image/` lets SVG in), keep the ACL private and serve uploads from a host of their own with `Content-Disposition: attachment`. Limit the size and let the policy expire in minutes. Then review the bucket for objects you did not write.",
      "predictable_token"              => "Whoever can guess this token takes the step it stands for: a new password, an invitation, a confirmed address. A UUID of version 1 is made of the time and the machine, so a token asked for between two of the attacker's own is one of the few between them; a digest or Base64 of an address or id can be computed by anyone. Take at least 128 bits from a cryptographic random generator (a UUID of version 4 from one will do), store only a hash of it, let it expire within the hour and work once, and invalidate the ones already sent.",
      "orm_filter_param"               => "The client names the column and the operator of a database filter, so it can ask about columns the API never returns (`password__startswith=a`) and read them one character at a time. Accept an explicit list of filter names and map each to one column and one operator on the server; never pass request parameters into `filter(**params)`, `where:` or `ransack` as they are. Limit Ransack with `ransackable_attributes`, django-filter with declared fields, and refuse nested relations. If this is a documented search API, check that secret and private columns are out of its reach.",
      "saml_unsigned_assertion"        => "The application read a SAML response that nobody signed, and the browser can edit it on the way. Require a valid signature over the assertion (or over the whole response) from the certificate of the expected identity provider, read only the signed element, and refuse everything else. In the library's settings turn on `wantAssertionsSigned`, and sign on the identity provider's side too.",
      "saml_weak_assertion"            => "Sign with RSA-SHA256 or stronger, and refuse SHA-1. Have the identity provider put this application's entity id in `AudienceRestriction` and a `NotOnOrAfter` of a few minutes on the subject confirmation, and have the application check both, along with `Recipient` and `InResponseTo`. Remember the ids of assertions already used.",
      "client_state_unsigned"          => "The cookie tells the server who the user is or what they may do, and nothing in it shows an edit. Change the role or the id in it and send the request again: if the answer changes, this is a privilege escalation. Keep such state in a session on the server and give the browser only a random id, or sign the value (HMAC, or a JWT whose signature is checked) and look up rights from the database on every request.",
      "session_not_rotated"            => "The session id from before the sign-in still works after it, so whoever planted or saw it is signed in as well. Issue a new id as soon as the password was accepted (`session_regenerate_id(true)`, `request.changeSessionId()`, `req.session.regenerate()`), drop the old one, and do the same when a user gains rights or signs out. Do not accept an id the server did not issue.",
      "credential_to_third_party"      => "A service of somebody else's received a credential of this site. For a token in the page address, take it out of the URL before any script of another site runs (`history.replaceState`) and keep analytics off password reset, invitation and sign-in pages. For the site's JWT, add `Authorization` only to calls to the application's own API, and strip it from error reports. For a provider's secret key, move the call to the server. Then revoke what was sent and ask the service to delete it.",
      "password_value_in_form"         => "The page's source holds the password, so anyone who can open the page, or run a script on it, reads it. Leave the field empty and say beside it that a password is set; treat an empty field as unchanged when the form comes back. Rotate what was printed. If it can be printed at all, it is stored in a form that can be read: store users' passwords as salted hashes.",
      "error_lists_fields"             => "The error lists the fields or values that the server accepts. Send the ones that no form shows (`role`, `isAdmin`, `verified`) and see whether they are stored (mass assignment). Answer with a general message in production, log the detail on the server, and bind requests to a class or schema that holds only the fields a client may set.",
      "jwt_expired_accepted"           => "The server answered an expired token with its user's data. Check `exp` (and `nbf`) on every request with no more than a few minutes of leeway, in the library rather than by hand, and make sure no gateway or cache in front skips the check (`ignoreExpiration`, `verify_exp: False`). Keep access tokens short-lived and be able to revoke them.",
      "reset_link_from_client"         => "The client says where the link in the mail leads. Ask for a new password of an account of your own with another host there: if the mail holds it, whoever clicks hands over the token, and with it the account. Take the address from the server's configuration, or compare the value with a list of exact origins, and never build it from the request (`Host` and `X-Forwarded-Host` included).",
      "internal_address_in_param"      => "The application tells its server an internal address or a path, so the server may fetch or open what a client names. Try another host (your own, then an internal one) for SSRF, and another file for a path traversal. Send an id instead and let the server look the address up; where a URL has to be taken, allow exact hosts, resolve the name once and refuse private ranges, and keep files under one directory after resolving `..` and links. The value also tells how the inside is named.",
      "html_render_input"              => "The server draws HTML that the client writes, usually in a headless browser. Try `<script>`, `<iframe src=\"file:///etc/passwd\">` and an address of your own in an `<img>`: a renderer that loads them reads local files and reaches internal services (SSRF). Build the document on the server from data and escape what users wrote. Turn JavaScript and `file:` off in the renderer, block its network except for what the template needs, and run it without credentials.",
      "client_decides"                 => "The request carries a result or a price that the server should know by itself. Send it again with another value (`otp_verified: true` without the code, a lower `unit_price`) and see whether the server goes on with it. Keep the state of a check in the session on the server, read the price from the catalogue by the article's id, and take a payment's result from the provider's signed webhook or its API, never from the browser.",
      "search_dsl_in_param"            => "The client writes the whole query, so it can drop the clause that hides other people's or deleted records, ask another index or collection (`$lookup`), or make the server work hard with a script or a regular expression. Accept named filters and build the query on the server. Add the tenant's and the user's own clause there, after everything the client said, and give the search account read access to the needed indices only.",
      "client_identity_param"          => "The client names its own user or role. Change the value and send the request again: if the answer changes, anyone can act as another user. Take both from the session or a verified token on every request. If a gateway sets such a header, have it remove the one the client sent, and let the service accept calls from the gateway only.",
      "image_gps_metadata"             => "The picture tells where it was taken, for a user's photo often their home. Remove the metadata when a picture is uploaded, by encoding it again or with a tool that drops Exif, XMP and IPTC, and do the same for the ones already stored, their originals and thumbnails included.",
      "account_role_param"             => "The client names a right that nobody asked the visitor for. Send the request again with another value (`role=admin`, `isAdmin=true`, a lower or higher number) and read the profile back: if it was stored, anyone can give themselves that right (mass assignment). Bind a sign-up or a profile to a list of fields that leaves rights out, give new users their role on the server, and change it only in an endpoint that checks who asks.",
      "signed_url_client_key"          => "The server signs a storage address for whatever name it is sent. Ask for another user's file, for one that exists already (an upload replaces it), for a name with `../` and for an empty one, which may list the bucket. Let the client send an id and look the object up among those of its user, or put the name together on the server, with a prefix of the user's own and a random part. Compare after decoding and normalizing the name.",
      "sql_order_in_param"             => "A bound parameter cannot stand in an `ORDER BY`, so the value was most likely pasted into the statement. Put a function or a condition in place of the column (`(CASE WHEN 1=1 THEN id ELSE name END)`) and compare the order or the error. Accept a short name for each sort order, map it to a column and a direction on the server, and answer anything else with 400.",
      "template_in_param"              => "The server fills in a template that the client writes. Put an expression of its engine in it (`{{ 7*7 }}`, `<%= 7*7 %>`, `${7*7}`) and look at the preview or the mail; if it is calculated, look for what the engine gives access to. Use an engine without logic (Mustache) or a sandboxed one, hand it only the values the template needs, never a request, a settings or a model object, and render outside the application's own process.",
      "social_login_unverified"        => "The server logs in whoever the request names. Send it again with the address or the provider id of another account of your own: if you get its session, anyone can sign in as anyone. Take the ID token or the authorization code from the client, verify the token's signature, `iss`, `aud` and `exp` on the server or exchange the code there, and read the user from that. Do not link a login to an existing account by an address the provider has not verified.",
      "personal_data_anonymous"        => "The endpoint gives records of several people to anyone who asks. Check it from a browser without a session, then look for more: the next page, a higher `limit`, one id after the other. Require a login and check that the records belong to the caller, and return only the fields the page shows. In a page rendered on the server, pick those fields before the data goes into its state: what a component does not show is still in the source. Consider a notification duty for data that was readable.",
      "crypto_key_in_js"               => "The script brings the key along, so everyone who opens the page has it. If it signs requests, sign a changed one and see whether the server takes it: the signature then protects nothing, and checks behind it (amounts, ids, time) become the ones to test. If it encrypts, decrypt what is sent and stored. Keep signing keys on the server, rely on TLS and the session for what the browser sends, and rotate the key if it is used elsewhere too.",
      "oauth_client_secret"            => "A secret that ships to the browser is public. Rotate it, then either make the browser a public client (authorization code with PKCE and no secret) or move the token exchange to your server. Check which grants the client may use: with client_credentials the secret alone buys a token.",
      "llm_client_prompt"              => "The browser sends the system prompt, so the user can read, replace or drop it. Keep the prompt on the server and accept only the user's own message; reject `system` and `developer` roles from the client. Treat the prompt as public, enforce limits and permissions outside the model, and rate-limit the endpoint per account.",
      "mcp_open_tools"                 => "The MCP server lists its tools, and most likely runs them, for a caller with no credentials. Require OAuth or a token on every request (a session id is not one), check permissions per tool, and bind a local server to loopback. If the server is public on purpose, make sure every tool it lists is read-only.",
      "verbose_error"                  => "Sending a parameter as an array instead of a scalar made the server return a stack trace or a framework debug page (the evidence names which). Validate the type of every parameter at the boundary and answer a wrong one with a plain 400, catch unhandled exceptions in a handler that returns a generic error page, and turn debug output off in production. Log the detail server-side only.",
      "graphql_field_suggestions"      => "Turn off field suggestions in production (Apollo Server: hideSchemaDetailsFromClientErrors; graphql-js/Envelope/Yoga: a plugin that strips \"Did you mean\" from validation errors). Disabling introspection alone does not hide a schema that the error messages spell out one guess at a time.",
      "vulnerable_js_library"          => "Upgrade the library to at least the fixed version the evidence names, or remove it if nothing uses it. AngularJS has no fixed version: migrate off it. Check bundled and self-hosted copies too, not only the CDN reference that was flagged.",
      "ntlm_info_leak"                 => "Any client that starts an NTLM handshake receives the server's NetBIOS and DNS computer, domain and forest names. Disable NTLM on internet-facing endpoints (prefer Kerberos, or modern authentication in front of Exchange/ADFS/IIS), or restrict the endpoint to internal networks.",
      "https_downgrade_redirect"       => "Redirect to https:// URLs only. A redirect from HTTPS to HTTP sends the next request, any cookie without Secure, and the landing page in cleartext. Fix the redirect target (often an absolute URL built from a hard-coded scheme or a proxy that hides the original scheme) and send Strict-Transport-Security.",
      "sql_in_param"                   => "Do not accept SQL from the client. Replace the parameter with named operations or a constrained filter the server translates into parameterized queries, and run anything that must stay under a database role limited to the data it needs. Until then, treat the endpoint as SQL injection by design.",
      "source_code_disclosed"          => "The server returned source code it should have executed (the evidence names the language). Make sure the interpreter handles the file type on every path (PHP-FPM or mod_php for .php, the servlet container for .jsp, IIS handlers for .aspx), remove backup and include copies (.bak, .old, .inc, ~) from the web root, and deny them at the edge. Read the exposed code for credentials and rotate any it contains.",
      "ops_endpoint_exposed"           => "An operations or diagnostics endpoint answers clients (the evidence names which). Bind it to an internal interface or port, or require authentication at the edge: Prometheus /metrics, Go's /debug/pprof and /debug/vars, nginx stub_status, PHP-FPM status, Apache server-status and server-info, HAProxy statistics and Spring Boot Actuator are meant for monitoring systems, not the internet. A heap dump hands over process memory, so treat every secret the process held as compromised and rotate it. For Spring Boot, expose only health over the web (`management.endpoints.web.exposure.include=health`); for Go, serve pprof and expvar from a separate internal listener instead of the default mux.",
      "cache_deception"                => "The cache stored a response that needs a session and served it to a request without one. Mark responses that carry per-user data `Cache-Control: no-store` (or `private`), and configure the cache to key on, or bypass for, the path the origin actually serves: a cache that maps `/account/x.css` to a static rule while the origin ignores the suffix is the usual cause.",
      "cache_poisoning"                => "A request input the cache leaves out of its key changed a response the cache then served to requests that never sent it. Stop the origin from reflecting or acting on the input (the evidence names it), or add it to the cache key; strip forwarding headers such as X-Forwarded-Host at the edge unless the origin needs them.",
    } of String => String

    TECH_REMEDIATION = "Detected technology — informational; recorded as a project fact."

    def self.remediation(code : String) : String
      REMEDIATION[code]? || (code.starts_with?("tech_") ? TECH_REMEDIATION : "")
    end

    # The CWE each finding code maps to: {numeric id, CWE name}. This is the vocabulary every
    # downstream consumer already speaks — a report template, a Jira field, a scanner-comparison
    # spreadsheet, an agent asked "does this codebase have any CWE-79" — and gori was the only
    # part of that chain that could not answer it.
    #
    # One CWE per code, chosen as the weakness the finding IS rather than the attack it enables:
    # `missing_hsts` is cleartext transmission (319), not "clickjacking"; `cookie_no_httponly` has
    # its own precise entry (1004) and does not get filed under a generic 200. Where CWE genuinely
    # has no better entry than the abstract "a protection mechanism is absent or ineffective",
    # 693 is used deliberately rather than forcing a specific-sounding but wrong id.
    #
    # DELIBERATELY UNMAPPED, and not an oversight:
    #   * `tech_*` — a fingerprint is a project fact, not a weakness; there is nothing to file.
    #   * `jwt_in_body` / `jwt_in_ws` — Info notes on where tokens flow. Handing the client its
    #     own token is the design (see Secrets.jwt), so stamping a CWE on it would re-create the
    #     exact "a High that fires everywhere" problem splitting these codes out was meant to fix.
    #   * `google_api_key_in_body` / `google_api_key_in_ws` — the key is issued to be public, so its
    #     presence is no weakness. Whether it is unrestricted cannot be seen from the response.
    #   * `custom_*` — the operator's own rule; only they know what it means.
    #   * `cookie_broad_domain` — an Info hardening note (a Domain scoped to a parent domain).
    #     No CWE fits it cleanly (1275 is SameSite; 565/732/668 all overreach), so it stays
    #     unmapped rather than borrowing a specific-sounding but wrong id.
    # `cwe` returns nil for these, and every surface omits the field rather than inventing one.
    CWE = {
      # --- transport / headers -----------------------------------------------------------
      "missing_hsts"                   => {319, "Cleartext Transmission of Sensitive Information"},
      "short_hsts"                     => {319, "Cleartext Transmission of Sensitive Information"},
      "insecure_basic_auth"            => {319, "Cleartext Transmission of Sensitive Information"},
      "mixed_content"                  => {319, "Cleartext Transmission of Sensitive Information"},
      "mixed_passive"                  => {319, "Cleartext Transmission of Sensitive Information"},
      "insecure_form_action"           => {319, "Cleartext Transmission of Sensitive Information"},
      "cleartext_credentials"          => {319, "Cleartext Transmission of Sensitive Information"},
      "cleartext_password_form"        => {319, "Cleartext Transmission of Sensitive Information"},
      "cleartext_saml_assertion"       => {319, "Cleartext Transmission of Sensitive Information"},
      "missing_csp"                    => {693, "Protection Mechanism Failure"},
      "csp_report_only"                => {693, "Protection Mechanism Failure"},
      "weak_csp"                       => {693, "Protection Mechanism Failure"},
      "missing_x_content_type_options" => {693, "Protection Mechanism Failure"},
      "missing_permissions_policy"     => {693, "Protection Mechanism Failure"},
      "weak_permissions_policy"        => {693, "Protection Mechanism Failure"},
      "missing_coop"                   => {693, "Protection Mechanism Failure"},
      "csp_missing_base_uri"           => {693, "Protection Mechanism Failure"},
      "missing_x_frame_options"        => {1021, "Improper Restriction of Rendered UI Layers or Frames"},
      "missing_referrer_policy"        => {200, "Exposure of Sensitive Information to an Unauthorized Actor"},
      "weak_referrer_policy"           => {200, "Exposure of Sensitive Information to an Unauthorized Actor"},
      "cacheable_json"                 => {524, "Use of Cache Containing Sensitive Information"},
      "cacheable_set_cookie"           => {524, "Use of Cache Containing Sensitive Information"},
      # --- cookies -----------------------------------------------------------------------
      "cookie_no_secure"              => {614, "Sensitive Cookie in HTTPS Session Without 'Secure' Attribute"},
      "cookie_no_httponly"            => {1004, "Sensitive Cookie Without 'HttpOnly' Flag"},
      "cookie_no_samesite"            => {1275, "Sensitive Cookie with Improper SameSite Attribute"},
      "cookie_invalid_samesite"       => {1275, "Sensitive Cookie with Improper SameSite Attribute"},
      "insecure_bearer_auth"          => {319, "Cleartext Transmission of Sensitive Information"},
      "cookie_partitioned_insecure"   => {693, "Protection Mechanism Failure"},
      "cookie_samesite_none_insecure" => {1275, "Sensitive Cookie with Improper SameSite Attribute"},
      "cookie_prefix_violation"       => {693, "Protection Mechanism Failure"},
      # --- CORS / origin -----------------------------------------------------------------
      "cors_wildcard"           => {942, "Permissive Cross-domain Policy with Untrusted Domains"},
      "cors_null_origin"        => {942, "Permissive Cross-domain Policy with Untrusted Domains"},
      "cors_reflected_origin"   => {942, "Permissive Cross-domain Policy with Untrusted Domains"},
      "cors_no_vary_origin"     => {942, "Permissive Cross-domain Policy with Untrusted Domains"},
      "cors_lookalike_origin"   => {942, "Permissive Cross-domain Policy with Untrusted Domains"},
      "cors_arbitrary_origin"   => {942, "Permissive Cross-domain Policy with Untrusted Domains"},
      "postmessage_no_origin"   => {346, "Origin Validation Error"},
      "postmessage_weak_origin" => {346, "Origin Validation Error"},
      "document_domain_set"     => {346, "Origin Validation Error"},
      "postmessage_wildcard"    => {200, "Exposure of Sensitive Information to an Unauthorized Actor"},
      # --- information disclosure --------------------------------------------------------
      "private_ip_leak"        => {200, "Exposure of Sensitive Information to an Unauthorized Actor"},
      "secret_in_body"         => {200, "Exposure of Sensitive Information to an Unauthorized Actor"},
      "named_secret_in_body"   => {200, "Exposure of Sensitive Information to an Unauthorized Actor"},
      "secret_in_ws"           => {200, "Exposure of Sensitive Information to an Unauthorized Actor"},
      "graphql_introspection"  => {200, "Exposure of Sensitive Information to an Unauthorized Actor"},
      "graphql_batching"       => {799, "Improper Control of Interaction Frequency"},
      "graphql_csrf"           => {352, "Cross-Site Request Forgery (CSRF)"},
      "csrf_token_unchecked"   => {352, "Cross-Site Request Forgery (CSRF)"},
      "csrf_unprotected"       => {352, "Cross-Site Request Forgery (CSRF)"},
      "csrf_as_get"            => {352, "Cross-Site Request Forgery (CSRF)"},
      "jwt_sensitive_claims"   => {200, "Exposure of Sensitive Information to an Unauthorized Actor"},
      "error_stack_leak"       => {209, "Generation of Error Message Containing Sensitive Information"},
      "secret_in_url"          => {598, "Use of GET Request Method With Sensitive Query Strings"},
      "secret_in_referer"      => {200, "Exposure of Sensitive Information to an Unauthorized Actor"},
      "sourcemap_exposed"      => {540, "Inclusion of Sensitive Information in Source Code"},
      "sourcemap_active"       => {540, "Inclusion of Sensitive Information in Source Code"},
      "directory_listing"      => {548, "Exposure of Information Through Directory Listing"},
      "exposed_config"         => {538, "Insertion of Sensitive Information into Externally-Accessible File or Directory"},
      "serialized_object"      => {502, "Deserialization of Untrusted Data"},
      "viewstate_mac_disabled" => {345, "Insufficient Verification of Data Authenticity"},
      "debug_mode_exposed"     => {489, "Active Debug Code"},
      "internal_host_leak"     => {200, "Exposure of Sensitive Information to an Unauthorized Actor"},
      "subdomain_takeover"     => {284, "Improper Access Control"},
      # --- client-side execution ---------------------------------------------------------
      "reflected_param"           => {79, "Improper Neutralization of Input During Web Page Generation ('Cross-site Scripting')"},
      "reflected_context"         => {79, "Improper Neutralization of Input During Web Page Generation ('Cross-site Scripting')"},
      "reflected_navigation"      => {79, "Improper Neutralization of Input During Web Page Generation ('Cross-site Scripting')"},
      "client_template_injection" => {79, "Improper Neutralization of Input During Web Page Generation ('Cross-site Scripting')"},
      "second_order_reflection"   => {79, "Improper Neutralization of Input During Web Page Generation ('Cross-site Scripting')"},
      "dom_xss"                   => {79, "Improper Neutralization of Input During Web Page Generation ('Cross-site Scripting')"},
      "inline_js_uri"             => {79, "Improper Neutralization of Input During Web Page Generation ('Cross-site Scripting')"},
      "mime_sniff_html"           => {79, "Improper Neutralization of Input During Web Page Generation ('Cross-site Scripting')"},
      "mime_json_as_html"         => {79, "Improper Neutralization of Input During Web Page Generation ('Cross-site Scripting')"},
      "prototype_pollution"       => {1321, "Improperly Controlled Modification of Object Prototype Attributes ('Prototype Pollution')"},
      "prototype_pollution_param" => {1321, "Improperly Controlled Modification of Object Prototype Attributes ('Prototype Pollution')"},
      "dom_clobbering"            => {913, "Improper Control of Dynamically-Managed Code Resources"},
      "reverse_tabnabbing"        => {1022, "Use of Web Link to Untrusted Target with window.opener Access"},
      "missing_sri"               => {494, "Download of Code Without Integrity Check"},
      # --- injection / traversal ---------------------------------------------------------
      "lfi_param_traversal"          => {22, "Improper Limitation of a Pathname to a Restricted Directory ('Path Traversal')"},
      "nginx_alias_traversal"        => {22, "Improper Limitation of a Pathname to a Restricted Directory ('Path Traversal')"},
      "open_redirect"                => {601, "URL Redirection to Untrusted Site ('Open Redirect')"},
      "crlf_injection"               => {113, "Improper Neutralization of CRLF Sequences in HTTP Headers ('HTTP Request/Response Splitting')"},
      "path_segment_traversal"       => {22, "Improper Limitation of a Pathname to a Restricted Directory ('Path Traversal')"},
      "ssti"                         => {1336, "Improper Neutralization of Special Elements Used in a Template Engine"},
      "sqli_boolean_based"           => {89, "Improper Neutralization of Special Elements used in an SQL Command ('SQL Injection')"},
      "sqli_time_based"              => {89, "Improper Neutralization of Special Elements used in an SQL Command ('SQL Injection')"},
      "sqli_error_based"             => {89, "Improper Neutralization of Special Elements used in an SQL Command ('SQL Injection')"},
      "xpath_injection_error"        => {643, "Improper Neutralization of Data within XPath Expressions ('XPath Injection')"},
      "backslash_powered"            => {20, "Improper Input Validation"},
      "backend_request_injection"    => {74, "Improper Neutralization of Special Elements in Output Used by a Downstream Component ('Injection')"},
      "host_header_injection"        => {20, "Improper Input Validation"},
      "request_smuggling_clte"       => {444, "Inconsistent Interpretation of HTTP Requests ('HTTP Request/Response Smuggling')"},
      "request_smuggling_tecl"       => {444, "Inconsistent Interpretation of HTTP Requests ('HTTP Request/Response Smuggling')"},
      "request_smuggling_tete"       => {444, "Inconsistent Interpretation of HTTP Requests ('HTTP Request/Response Smuggling')"},
      "request_smuggling_cl0"        => {444, "Inconsistent Interpretation of HTTP Requests ('HTTP Request/Response Smuggling')"},
      "request_smuggling_h2cl"       => {444, "Inconsistent Interpretation of HTTP Requests ('HTTP Request/Response Smuggling')"},
      "request_smuggling_h2te"       => {444, "Inconsistent Interpretation of HTTP Requests ('HTTP Request/Response Smuggling')"},
      "request_smuggling_expect"     => {444, "Inconsistent Interpretation of HTTP Requests ('HTTP Request/Response Smuggling')"},
      "request_smuggling_expect_obf" => {444, "Inconsistent Interpretation of HTTP Requests ('HTTP Request/Response Smuggling')"},
      # --- authn / authz / crypto --------------------------------------------------------
      "forbidden_bypass"          => {290, "Authentication Bypass by Spoofing"},
      "path_normalization_bypass" => {288, "Authentication Bypass Using an Alternate Path or Channel"},
      "identity_header_bypass"    => {290, "Authentication Bypass by Spoofing"},
      "api_version_bypass"        => {288, "Authentication Bypass Using an Alternate Path or Channel"},
      "url_rewrite_bypass"        => {288, "Authentication Bypass Using an Alternate Path or Channel"},
      "nextjs_action_no_auth"     => {306, "Missing Authentication for Critical Function"},
      "nextjs_middleware_bypass"  => {285, "Improper Authorization"},
      "xxe_oast"                  => {611, "Improper Restriction of XML External Entity Reference"},
      "ssrf_oast"                 => {918, "Server-Side Request Forgery (SSRF)"},
      "ssrf_error"                => {918, "Server-Side Request Forgery (SSRF)"},
      "cmd_injection"             => {78, "Improper Neutralization of Special Elements used in an OS Command ('OS Command Injection')"},
      "cmd_injection_time_based"  => {78, "Improper Neutralization of Special Elements used in an OS Command ('OS Command Injection')"},
      "cmd_injection_oast"        => {78, "Improper Neutralization of Special Elements used in an OS Command ('OS Command Injection')"},
      "rfi_oast"                  => {98, "Improper Control of Filename for Include/Require Statement in PHP Program"},
      "jwt_alg_none"              => {347, "Improper Verification of Cryptographic Signature"},
      "signed_url_unchecked"      => {347, "Improper Verification of Cryptographic Signature"},
      "jwt_weak_secret"           => {1391, "Use of Weak Credentials"},
      "cookie_weak_secret"        => {1391, "Use of Weak Credentials"},
      "jwt_key_injection_header"  => {347, "Improper Verification of Cryptographic Signature"},
      "jwt_weak_alg"              => {327, "Use of a Broken or Risky Cryptographic Algorithm"},
      "jwt_no_expiry"             => {613, "Insufficient Session Expiration"},
      # --- access control / methods / rate limiting --------------------------------------
      "forbidden_method_bypass"   => {650, "Trusting HTTP Permission Methods on the Server Side"},
      "ratelimit_bypass"          => {799, "Improper Control of Interaction Frequency"},
      "trace_enabled"             => {693, "Protection Mechanism Failure"},
      "dangerous_methods_allowed" => {749, "Exposed Dangerous Method or Function"},
      # --- information disclosure / policy -----------------------------------------------
      "api_docs_exposed"         => {200, "Exposure of Sensitive Information to an Unauthorized Actor"},
      "session_id_in_url"        => {598, "Use of GET Request Method With Sensitive Query Strings"},
      "open_cross_domain_policy" => {942, "Permissive Cross-domain Policy with Untrusted Domains"},
      "bare_lf_response"         => {444, "Inconsistent Interpretation of HTTP Requests ('HTTP Request/Response Smuggling')"},
      # --- OAuth / client-side request building ------------------------------------------
      "oauth_implicit_flow"           => {522, "Insufficiently Protected Credentials"},
      "oauth_pkce_plain"              => {327, "Use of a Broken or Risky Cryptographic Algorithm"},
      "oauth_no_csrf_protection"      => {352, "Cross-Site Request Forgery (CSRF)"},
      "oauth_no_pkce"                 => {345, "Insufficient Verification of Data Authenticity"},
      "oauth_password_grant"          => {522, "Insufficiently Protected Credentials"},
      "oauth_redirect_unchecked"      => {601, "URL Redirection to Untrusted Site ('Open Redirect')"},
      "oauth_redirect_path_unchecked" => {601, "URL Redirection to Untrusted Site ('Open Redirect')"},
      "oauth_token_no_store"          => {524, "Use of Cache Containing Sensitive Information"},
      "cspt_suspected"                => {22, "Improper Limitation of a Pathname to a Restricted Directory ('Path Traversal')"},
      "llm_prompt_injection"          => {1427, "Improper Neutralization of Input Used for LLM Prompting"},
      # --- cross-origin reads / exposed data -----------------------------------------------
      "jsonp_credentialed"        => {346, "Origin Validation Error"},
      "cloud_bucket_listing"      => {548, "Exposure of Information Through Directory Listing"},
      "password_hash_exposed"     => {522, "Insufficiently Protected Credentials"},
      "auth_secret_in_response"   => {201, "Insertion of Sensitive Information Into Sent Data"},
      "redirect_body_leak"        => {698, "Execution After Redirect (EAR)"},
      "baas_anonymous_read"       => {862, "Missing Authorization"},
      "session_cookie_in_body"    => {201, "Insertion of Sensitive Information Into Sent Data"},
      "azure_sas_overbroad"       => {732, "Incorrect Permission Assignment for Critical Resource"},
      "upload_policy_open"        => {732, "Incorrect Permission Assignment for Critical Resource"},
      "predictable_token"         => {340, "Generation of Predictable Numbers or Identifiers"},
      "orm_filter_param"          => {943, "Improper Neutralization of Special Elements in Data Query Logic"},
      "saml_unsigned_assertion"   => {347, "Improper Verification of Cryptographic Signature"},
      "saml_weak_assertion"       => {345, "Insufficient Verification of Data Authenticity"},
      "client_state_unsigned"     => {565, "Reliance on Cookies without Validation and Integrity Checking"},
      "session_not_rotated"       => {384, "Session Fixation"},
      "credential_to_third_party" => {201, "Insertion of Sensitive Information Into Sent Data"},
      "password_value_in_form"    => {522, "Insufficiently Protected Credentials"},
      "error_lists_fields"        => {209, "Generation of Error Message Containing Sensitive Information"},
      "jwt_expired_accepted"      => {613, "Insufficient Session Expiration"},
      "reset_link_from_client"    => {640, "Weak Password Recovery Mechanism for Forgotten Password"},
      "internal_address_in_param" => {918, "Server-Side Request Forgery (SSRF)"},
      "html_render_input"         => {918, "Server-Side Request Forgery (SSRF)"},
      "client_decides"            => {472, "External Control of Assumed-Immutable Web Parameter"},
      "search_dsl_in_param"       => {943, "Improper Neutralization of Special Elements in Data Query Logic"},
      "client_identity_param"     => {290, "Authentication Bypass by Spoofing"},
      "image_gps_metadata"        => {1230, "Exposure of Sensitive Information Through Metadata"},
      "account_role_param"        => {915, "Improperly Controlled Modification of Dynamically-Determined Object Attributes"},
      "signed_url_client_key"     => {639, "Authorization Bypass Through User-Controlled Key"},
      "sql_order_in_param"        => {89, "Improper Neutralization of Special Elements used in an SQL Command ('SQL Injection')"},
      "template_in_param"         => {1336, "Improper Neutralization of Special Elements Used in a Template Engine"},
      "social_login_unverified"   => {287, "Improper Authentication"},
      "personal_data_anonymous"   => {359, "Exposure of Private Personal Information to an Unauthorized Actor"},
      "crypto_key_in_js"          => {321, "Use of Hard-coded Cryptographic Key"},
      "oauth_client_secret"       => {522, "Insufficiently Protected Credentials"},
      "llm_client_prompt"         => {602, "Client-Side Enforcement of Server-Side Security"},
      "mcp_open_tools"            => {306, "Missing Authentication for Critical Function"},
      "graphql_field_suggestions" => {209, "Generation of Error Message Containing Sensitive Information"},
      "vulnerable_js_library"     => {1395, "Dependency on Vulnerable Third-Party Component"},
      "ntlm_info_leak"            => {200, "Exposure of Sensitive Information to an Unauthorized Actor"},
      "https_downgrade_redirect"  => {319, "Cleartext Transmission of Sensitive Information"},
      "sql_in_param"              => {89, "Improper Neutralization of Special Elements used in an SQL Command ('SQL Injection')"},
      "source_code_disclosed"     => {433, "Unparsed Raw Web Content Delivery"},
      "ops_endpoint_exposed"      => {497, "Exposure of Sensitive System Information to an Unauthorized Control Sphere"},
      "cache_deception"           => {524, "Use of Cache Containing Sensitive Information"},
      # --- active confirmations: forged tokens, query operators, lookups ----------------
      "jwt_signature_not_verified" => {347, "Improper Verification of Cryptographic Signature"},
      "jwt_key_confusion"          => {347, "Improper Verification of Cryptographic Signature"},
      "nosql_operator_injection"   => {943, "Improper Neutralization of Special Elements in Data Query Logic"},
      "verbose_error"              => {209, "Generation of Error Message Containing Sensitive Information"},
      "log4shell_oast"             => {917, "Improper Neutralization of Special Elements used in an Expression Language Statement ('Expression Language Injection')"},
      "java_deserialization_oast"  => {502, "Deserialization of Untrusted Data"},
    }

    # {id, name} for a finding code, or nil when the code is deliberately unmapped (see CWE).
    def self.cwe(code : String) : {Int32, String}?
      CWE[code]?
    end

    # The canonical "CWE-79" identifier for a finding code, or nil. This is the string every
    # surface prints and every export field carries, so the "CWE-" prefix is spelled ONCE.
    def self.cwe_id(code : String) : String?
      CWE[code]?.try { |(id, _)| "CWE-#{id}" }
    end

    def self.cwe_name(code : String) : String?
      CWE[code]?.try { |(_, name)| name }
    end

    # Codes whose product name is fixed (protocol/framework identity, not carried in a value).
    FIXED_TECH_LABELS = {
      "tech_websocket" => "WebSocket",
      "tech_grpc"      => "gRPC",
      "tech_graphql"   => "GraphQL",
      "tech_sse"       => "SSE",
      "tech_http2"     => "HTTP/2",
      "tech_http3"     => "HTTP/3",
      "tech_aspnet"    => "ASP.NET",
      "tech_aspnetmvc" => "ASP.NET MVC",
      "tech_drupal"    => "Drupal",
      "tech_react"     => "React",
      "tech_nextjs"    => "Next.js",
      "tech_vue"       => "Vue",
      "tech_nuxt"      => "Nuxt",
      "tech_angular"   => "Angular",
      "tech_jquery"    => "jQuery",
      "tech_wordpress" => "WordPress",
    }

    # Codes whose product name is the header VALUE's first token (Server/X-Powered-By/X-Generator).
    VALUE_TECH_CODES = {"tech_server", "tech_powered_by", "tech_generator"}

    # Turn distinct (tech code, evidence) rows into the project's "representative
    # technologies" display list (e.g. ["gRPC", "WebSocket", "nginx"]). Fixed-identity codes map
    # to a constant label; value-bearing codes use the detected product name from `evidence`.
    def self.tech_summary(rows : Array({String, String?})) : Array(String)
      out = [] of String
      rows.each do |(code, ev)|
        label = FIXED_TECH_LABELS[code]?
        # Value names the product; keep the first token (drop version/URL suffixes). scrub: a
        # header value can carry a non-UTF-8 byte, which would make the PCRE split raise and
        # crash the TUI render that calls tech_summary (project_view / probe_view). Cf. cors.cr.
        label ||= ev.try(&.scrub.split(/[\/ ;(]/, 2)[0].strip) if VALUE_TECH_CODES.includes?(code)
        out << label if label && !label.empty? && !out.includes?(label)
      end
      out
    end
  end
end
