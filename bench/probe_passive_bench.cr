# Probe passive-scan micro-benchmark: the FULL per-flow cost of `Passive.analyze` (every
# built-in rule over one captured flow). This is the path the passive fiber runs for every
# captured flow, sharing a core with the proxy, so its per-flow allocation is what caps
# capture throughput on a busy browse.
#
# Shapes: a JSON API POST (the request-body path), HTML documents and JS bundles (the client-side
# rules), a binary asset, and the small, bodiless and redirect responses most of a browse is
# made of (`SHAPES` below).
#
# Build: crystal build bench/probe_passive_bench.cr -o bin/probe_passive_bench --release
# Run:   bin/probe_passive_bench [shape substring…]   (Benchmark.ips: time and bytes per flow)
#        bin/probe_passive_bench --rules              (per-rule bytes and µs, every shape)
#        bin/probe_passive_bench --active             (the active dedup_key gate, every shape)
require "benchmark"
require "compress/gzip"

module Gori
  class Error < Exception; end
end

require "../src/gori"

# A realistic non-GraphQL JSON POST body — an ordinary API payload. The GraphQL classifier
# has to decide "not GraphQL" for every one of these.
JSON_BODY = begin
  io = IO::Memory.new
  io << %({"filters":{"status":"active","tags":["a","b","c"]},"items":[)
  400.times do |i|
    io << "," if i > 0
    io << %({"id":) << i << %(,"name":"item) << i << %(","qty":) << (i % 50) << %(,"note":"ordinary text value ) << i << "\"}"
  end
  io << "]}"
  io.to_slice.dup
end

# The same payload with the `updated_at` / `deleted` / `selected` fields real API records carry.
# Those names hold the substrings `SqlInParam` pre-scans for, so this shape takes its slow path
# (the body is copied and searched for a string that opens with a SQL keyword) where JSON_BODY
# is turned away by the byte scan alone.
JSON_RECORD_BODY = begin
  io = IO::Memory.new
  io << %({"items":[)
  400.times do |i|
    io << "," if i > 0
    io << %({"id":) << i << %(,"name":"item) << i << %(","updated_at":"2026-12-01T10:00:00Z","deleted":false,"selected":true,"note":"ordinary text value ) << i << "\"}"
  end
  io << "]}"
  io.to_slice.dup
end

JSON_REQ_HEAD = ("POST /api/v1/search?q=widgets&lang=en&page=2&sort=desc HTTP/1.1\r\n" \
                 "Host: api.example.com\r\nContent-Type: application/json\r\n" \
                 "Accept: application/json\r\nOrigin: https://app.example.com\r\n\r\n").to_slice

JSON_RESP_HEAD = ("HTTP/1.1 200 OK\r\nContent-Type: application/json; charset=utf-8\r\n" \
                  "Server: nginx/1.24.0\r\nCache-Control: max-age=60, public\r\n" \
                  "Strict-Transport-Security: max-age=31536000\r\n" \
                  "Set-Cookie: sid=abc123; Path=/; HttpOnly; Secure; SameSite=Lax\r\n\r\n").to_slice

JSON_RESP_BODY = %({"ok":true,"results":[],"total":0}).to_slice

# A modest HTML document with a couple of inline scripts — drives the client-side rules.
HTML_BODY = begin
  io = IO::Memory.new
  io << "<!doctype html><html><head><title>Dashboard</title></head><body>\n"
  io << %(<div id="root"></div>\n)
  io << "<script>\n"
  200.times { |i| io << %(  var item) << i << %( = {id: ) << i << %(, label: "row ) << i << %("};) << "\n" }
  io << %(  window.addEventListener("load", function () { console.log("ready"); });) << "\n"
  io << "</script>\n"
  400.times { |i| io << %(<p class="row">ordinary paragraph text number ) << i << "</p>\n" }
  io << "</body></html>\n"
  io.to_slice.dup
end

HTML_RESP_HEAD = ("HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\n" \
                  "Server: nginx/1.24.0\r\n" \
                  "Strict-Transport-Security: max-age=31536000; includeSubDomains\r\n\r\n").to_slice

def flow(method : String, target : String, ct : String?,
         req_head : Bytes, req_body : Bytes?,
         resp_head : Bytes, resp_body : Bytes?, status : Int32 = 200,
         source : Gori::FlowSource::Kind? = nil) : Gori::Store::FlowDetail
  row = Gori::Store::FlowRow.new(
    1_i64, 1_i64, "https", method, "app.example.com", 443, target,
    status, (resp_body.try(&.size) || 0).to_i64, Gori::Store::FlowState::Complete,
    content_type: ct, source: source)
  Gori::Store::FlowDetail.new(row, "HTTP/1.1", req_head, req_body, resp_head, resp_body)
end

JSON_FLOW = flow("POST", "/api/v1/search?q=widgets&lang=en&page=2&sort=desc",
  "application/json; charset=utf-8", JSON_REQ_HEAD, JSON_BODY, JSON_RESP_HEAD, JSON_RESP_BODY)

JSON_RECORD_FLOW = flow("POST", "/api/v1/items", "application/json; charset=utf-8",
  JSON_REQ_HEAD, JSON_RECORD_BODY, JSON_RESP_HEAD, JSON_RESP_BODY)

# A query value padded to 4 KiB after a SQL table name: the shape that held a backtracking
# `SqlInParam` matcher for 1.4 s. Measures that its reader stays linear in the value.
SQL_PADDED_TARGET = "/api/report?q=" + URI.encode_www_form("select * from a" + " " * 4000 + "!")
SQL_PADDED_FLOW   = flow("GET", SQL_PADDED_TARGET, "application/json; charset=utf-8",
  ("GET #{SQL_PADDED_TARGET} HTTP/1.1\r\nHost: api.example.com\r\n\r\n").to_slice, nil,
  JSON_RESP_HEAD, JSON_RESP_BODY)

HTML_FLOW = flow("GET", "/dashboard", "text/html; charset=utf-8",
  ("GET /dashboard HTTP/1.1\r\nHost: app.example.com\r\n\r\n").to_slice, nil,
  HTML_RESP_HEAD, HTML_BODY)

# A minified-bundle-shaped JS response at the Context::CLIENT_BODY_CAP ceiling (256 KiB). This
# is the worst case for the client-side rules: `client_scripts` is the WHOLE body, and both
# strip (client_code) and strip_comments (client_scripts_nocomment) lex all of it.
#
# The body MUST carry real DOM sinks (`.html(`, `.innerHTML=`, `setTimeout(`) plus a taint
# source — every shipped jQuery/SPA bundle does. This fixture originally had neither, so
# `JsScan.source_sink_pairs` bailed on its first miss and the bench reported a healthy 6.2ms
# while a sink-bearing bundle really cost 240ms (a `Regex#match(code, pos)` loop, since replaced
# by `scan` + a whole-script source prefilter). A perf fixture that skips the expensive branch is
# worse than no fixture — keep the sinks and the source here.
JS_BODY = begin
  io = IO::Memory.new
  i = 0
  while io.bytesize < 256 * 1024
    io << "function f" << i << "(a,b){var c=\"str" << i << "\",d=/*x*/a+b;$(e).html(c);"
    io << "setTimeout(function(){o.innerHTML=d},10);return c+d};"
    io << "fetch(\"/api/item/\"+c,{body:d});" if i % 20 == 0 # request sinks for the CSPT pass
    io << "o.innerHTML=location.hash+d;" if i % 200 == 0     # a real source→sink pair to correlate
    i += 1
  end
  io.to_slice.dup
end

# The SAME bundle plus one non-ASCII regex literal — a diacritic/slug normaliser, which real
# i18n'd bundles ship constantly (`/[—–]/`, `/[가-힣]+/`, …).
#
# This is not a cosmetic variant. `strip` blanks the contents of strings and comments, so a
# non-ASCII byte in either is gone by the time the client rules see the script — but regex
# literals are deliberately left intact (JsScan's `strip` docs), so a single accented char there
# makes the STRIPPED text non-ASCII. `String#[]` range slicing is O(1) only on an all-ASCII
# string; once it isn't, every window slice in `source_in_window` walks from the start, and that
# runs per sink occurrence. This fixture cost 1765ms against JS_BODY's 9ms until the window
# arithmetic moved to byte offsets. Same reasoning as the sinks above: a JS fixture whose
# stripped output is pure ASCII silently skips this branch, so keep the literal here.
JS_I18N_BODY = begin
  io = IO::Memory.new
  io << "var deburr=/[éèêàçñüö—–]/g;" # <- the whole point of this fixture
  io.write(JS_BODY)
  io.to_slice.dup
end

# A LARGE HTML document — past Context::BODY_CAP (64 KiB), up against CLIENT_BODY_CAP (256 KiB).
# Ordinary content-heavy pages (a docs page, a product listing, a dashboard with server-rendered
# rows) land here routinely, and this is the fixture that actually exercises BodyLeaks' HTML sink
# checks at their real width: they read `client_body_text`, not the 64 KiB `body_text` the leak
# scans use, so the ~30 KB HTML_BODY above cannot show their cost at all.
#
# It carries NO cleartext URL, no `javascript:` and no `_blank` — that is the point. This is the
# common case, and it measures whether the literal prefilters really keep a clean page off the
# regex passes. A fixture that tripped every check would only measure the rare page.
BIG_HTML_BODY = begin
  io = IO::Memory.new
  io << "<!doctype html><html><head><title>Docs</title>"
  io << %(<link rel="stylesheet" href="https://cdn.example.com/app.css">)
  io << "</head><body>\n"
  i = 0
  while io.bytesize < 200 * 1024
    io << %(<section class="row"><h2>Section ) << i << "</h2>"
    io << %(<p>ordinary paragraph text, entirely unremarkable, number ) << i << "</p>"
    io << %(<a href="/docs/page) << i << %(">next</a></section>) << "\n"
    i += 1
  end
  io << "</body></html>\n"
  io.to_slice.dup
end

BIG_HTML_FLOW = flow("GET", "/docs", "text/html; charset=utf-8",
  ("GET /docs HTTP/1.1\r\nHost: app.example.com\r\n\r\n").to_slice, nil,
  HTML_RESP_HEAD, BIG_HTML_BODY)

# A BINARY asset — an image, the single most common response shape in a real browse after the
# document itself, and the one none of the fixtures above covers. It is deliberately NOT valid
# UTF-8, which is the whole point: `Context#body_text` has to repair the bytes before any rule
# hands them to PCRE, and repairing invalid bytes EXPANDS them (each becomes a 3-byte U+FFFD).
# Half this generator's bytes happen to be ASCII and pass through, so the 64 KiB BODY_CAP prefix
# scrubs to 102,612 bytes — a 1.57× blow-up here, and up to 3× on a body with no ASCII at all.
# (The fixture is 180 KiB so the cap really bites; only its first 64 KiB is ever scanned.)
# Nothing in the BODY can produce a detection — the two the fixture reports are header-only, the
# nginx `Server:` fingerprint and missing HSTS — so the body scan was pure overhead on the fiber
# the passive scan shares with the proxy (615µs / 277 kB per image), invisible in any all-text
# fixture. `Context#body_text` now reads a declared-binary, invalid-UTF-8 body as no text at all;
# this row is what keeps that skip from quietly regressing.
BIN_BODY = Bytes.new(180 * 1024) { |i| ((i.to_u64 &* 2654435761_u64) >> 13).to_u8! }

BIN_RESP_HEAD = ("HTTP/1.1 200 OK\r\nContent-Type: image/png\r\n" \
                 "Server: nginx/1.24.0\r\nCache-Control: max-age=31536000\r\n\r\n").to_slice

BIN_FLOW = flow("GET", "/static/hero.png", "image/png",
  ("GET /static/hero.png HTTP/1.1\r\nHost: app.example.com\r\n\r\n").to_slice, nil,
  BIN_RESP_HEAD, BIN_BODY)

JS_RESP_HEAD = ("HTTP/1.1 200 OK\r\nContent-Type: application/javascript\r\n" \
                "Server: nginx/1.24.0\r\nCache-Control: max-age=31536000\r\n\r\n").to_slice

JS_FLOW = flow("GET", "/static/app.min.js", "application/javascript",
  ("GET /static/app.min.js HTTP/1.1\r\nHost: app.example.com\r\n\r\n").to_slice, nil,
  JS_RESP_HEAD, JS_BODY)

JS_I18N_FLOW = flow("GET", "/static/app.i18n.min.js", "application/javascript",
  ("GET /static/app.i18n.min.js HTTP/1.1\r\nHost: app.example.com\r\n\r\n").to_slice, nil,
  JS_RESP_HEAD, JS_I18N_BODY)

# The small, bodiless and redirect shapes a real browse is mostly made of, behind ordinary
# browser request headers (a cookie, a UA, the Accept family). None carries a large body, so
# what they measure is the FIXED per-flow cost: Context construction, both head parses, and 35
# rules deciding they have nothing to say. Being the most frequent shapes, that fixed cost is
# what the passive fiber pays most often.
BROWSER_REQ_HEADERS = "Host: app.example.com\r\n" \
                      "User-Agent: Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 " \
                      "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36\r\n" \
                      "Accept: */*\r\nAccept-Language: en-US,en;q=0.9\r\nAccept-Encoding: gzip, deflate, br\r\n" \
                      "Referer: https://app.example.com/dashboard\r\n" \
                      "Cookie: sid=4f9a1c2e7b; theme=dark; _ga=GA1.2.123456789.1700000000\r\n"

def browser_get(target : String, extra : String = "") : Bytes
  ("GET #{target} HTTP/1.1\r\n#{BROWSER_REQ_HEADERS}#{extra}\r\n").to_slice
end

NOT_MODIFIED_FLOW = flow("GET", "/static/app.css", nil,
  browser_get("/static/app.css", "If-None-Match: \"5f3a-1b2c\"\r\n"), nil,
  ("HTTP/1.1 304 Not Modified\r\nServer: nginx/1.24.0\r\nETag: \"5f3a-1b2c\"\r\n" \
   "Cache-Control: max-age=0, must-revalidate\r\n\r\n").to_slice, nil, 304)

NO_CONTENT_FLOW = flow("POST", "/api/v1/telemetry", nil,
  ("POST /api/v1/telemetry HTTP/1.1\r\n#{BROWSER_REQ_HEADERS}Content-Type: application/json\r\n" \
   "Origin: https://app.example.com\r\n\r\n").to_slice, %({"event":"view","ms":42}).to_slice,
  ("HTTP/1.1 204 No Content\r\nServer: nginx/1.24.0\r\n" \
   "Access-Control-Allow-Origin: https://app.example.com\r\n\r\n").to_slice, nil, 204)

SMALL_JSON_FLOW = flow("GET", "/api/v1/me", "application/json; charset=utf-8",
  browser_get("/api/v1/me", "Authorization: Bearer opaque-session-token-0123456789\r\n"), nil,
  ("HTTP/1.1 200 OK\r\nContent-Type: application/json; charset=utf-8\r\nServer: nginx/1.24.0\r\n" \
   "Cache-Control: no-store\r\nStrict-Transport-Security: max-age=31536000\r\n" \
   "Vary: Origin, Accept-Encoding\r\n\r\n").to_slice,
  %({"id":42,"name":"Ada","email_verified":true,"roles":["viewer"],"plan":"pro","locale":"en-US"}).to_slice)

REDIRECT_FLOW = flow("GET", "/login?next=%2Fdashboard", "text/html; charset=utf-8",
  browser_get("/login?next=%2Fdashboard"), nil,
  ("HTTP/1.1 302 Found\r\nLocation: /sso/start?next=%2Fdashboard\r\nServer: nginx/1.24.0\r\n" \
   "Content-Type: text/html; charset=utf-8\r\nContent-Length: 0\r\n" \
   "Strict-Transport-Security: max-age=31536000\r\n\r\n").to_slice, nil, 302)

CSS_BODY = begin
  io = IO::Memory.new
  i = 0
  while io.bytesize < 24 * 1024
    io << ".c" << i << "{margin:0 " << (i % 16) << "px;color:#" << (i % 4096).to_s(16).rjust(3, '0') \
      << ";background:url(/img/i" << i << ".png) no-repeat}"
    i += 1
  end
  io.to_slice.dup
end

CSS_FLOW = flow("GET", "/static/app.css", "text/css",
  browser_get("/static/app.css"), nil,
  ("HTTP/1.1 200 OK\r\nContent-Type: text/css\r\nServer: nginx/1.24.0\r\n" \
   "Cache-Control: max-age=31536000, immutable\r\n\r\n").to_slice, CSS_BODY)

# What a browser is actually sent: the documents above, gzip-encoded on the wire, which is how
# gori stores them (P7) and so what `Context#decoded_body` inflates on every texty flow. The
# bundle is a 1 MiB SPA build, so its decoded size runs past CLIENT_BODY_CAP and SourceMap's
# tail read inflates it again to look at the end.
def gzip(body : Bytes) : Bytes
  io = IO::Memory.new
  Compress::Gzip::Writer.open(io, &.write(body))
  io.to_slice.dup
end

def gzip_head(head : Bytes) : Bytes
  text = String.new(head)
  cut = text.index!("\r\n") + 2
  (text[0, cut] + "Content-Encoding: gzip\r\n" + text[cut..]).to_slice
end

HTML_GZIP_FLOW = flow("GET", "/dashboard", "text/html; charset=utf-8",
  browser_get("/dashboard"), nil, gzip_head(HTML_RESP_HEAD), gzip(HTML_BODY))

BIG_JS_BODY = begin
  io = IO::Memory.new
  while io.bytesize < 1024 * 1024
    io.write(JS_BODY)
  end
  io << "\n//# sourceMappingURL=app.min.js.map\n"
  io.to_slice.dup
end

BIG_JS_GZIP_FLOW = flow("GET", "/static/app.min.js", "application/javascript",
  browser_get("/static/app.min.js"), nil, gzip_head(JS_RESP_HEAD), gzip(BIG_JS_BODY))

# An ordinary browse request from the proxy: an analytics/CSRF cookie jar, an opaque session id
# and an RS256 bearer token. `WeakSigningSecret` reads every value and must turn each away
# before any HMAC (the no-match path every captured request takes).
COOKIE_JAR_HEAD = ("GET /account HTTP/1.1\r\nHost: app.example.com\r\n" \
                   "Authorization: Bearer eyJhbGciOiJSUzI1NiIsImtpZCI6ImsxIn0.eyJzdWIiOiJhbGljZSIsImV4cCI6MTcwMDAwMDAwMH0.#{"A" * 342}\r\n" \
                   "Cookie: _ga=GA1.2.1234567890.1700000000; _gid=GA1.2.987654321.1700000000; " \
                   "csrftoken=Zk3x9QmPq2LrT8vW; sessionid=8f2c1e9d0b7a4c3e5f6a1b2c3d4e5f60; theme=dark\r\n\r\n").to_slice
COOKIE_JAR_FLOW = flow("GET", "/account", "application/json; charset=utf-8", COOKIE_JAR_HEAD, nil,
  JSON_RESP_HEAD, JSON_RESP_BODY, source: Gori::FlowSource::Kind::Proxy)

# The same request carrying an HS256 session JWT signed with a listed secret: the steady-state
# HIT, where the verdict memo answers every flow after the first.
WEAK_JWT      = Gori::Jwt.encode(%({"typ":"JWT"}), %({"sub":"alice","exp":1700000000}), "HS256", "secret")
WEAK_JWT_FLOW = flow("GET", "/account", "application/json; charset=utf-8",
  ("GET /account HTTP/1.1\r\nHost: app.example.com\r\nAuthorization: Bearer #{WEAK_JWT}\r\n\r\n").to_slice, nil,
  JSON_RESP_HEAD, JSON_RESP_BODY, source: Gori::FlowSource::Kind::Proxy)

# A WebForms page whose __VIEWSTATE parses whole with no MAC: the `viewstate_mac_disabled` hit.
VIEWSTATE_BODY = (%(<html><body><form method="post">) \
                  %(<input type="hidden" name="__VIEWSTATE" id="__VIEWSTATE" value="/wEPDwUKLTE2MjY5MTY1NQ9kFgICAw9kFgICAQ8PFgIeBFRleHQFC0hlbGxvIFdvcmxkZGRk" />) +
                  %(<p>ordinary paragraph</p>) * 400 + %(</form></body></html>)).to_slice
VIEWSTATE_FLOW = flow("GET", "/Default.aspx", "text/html; charset=utf-8",
  ("GET /Default.aspx HTTP/1.1\r\nHost: app.example.com\r\n\r\n").to_slice, nil,
  HTML_RESP_HEAD, VIEWSTATE_BODY)

# The common WebForms case: a ~15 KiB state that parses whole and carries a 32-byte HMACSHA256
# MAC. The parser runs to the end before it can say "signed", so this is the no-match cost.
SIGNED_VIEWSTATE_BODY = begin
  state = IO::Memory.new
  state.write(Bytes[0xff, 0x01, 22])
  n = 700
  while n >= 0x80
    state.write_byte(((n & 0x7f) | 0x80).to_u8)
    n >>= 7
  end
  state.write_byte(n.to_u8)
  700.times { |i| state.write(Bytes[15, 5, 9]); state << "ctl00_#{i.to_s.rjust(3, '0')}"; state.write(Bytes[2, 0x96, 0x01]) }
  state.write(Bytes.new(32, 0xab_u8))
  (%(<html><body><form method="post"><input type="hidden" name="__VIEWSTATE" id="__VIEWSTATE" value="#{Base64.strict_encode(state.to_slice)}" />) +
   %(<p>ordinary paragraph</p>) * 200 + %(</form></body></html>)).to_slice
end
SIGNED_VIEWSTATE_FLOW = flow("GET", "/Default.aspx", "text/html; charset=utf-8",
  ("GET /Default.aspx HTTP/1.1\r\nHost: app.example.com\r\n\r\n").to_slice, nil,
  HTML_RESP_HEAD, SIGNED_VIEWSTATE_BODY)

# A Miner-shaped flow: 256 canaries in the query, every one echoed in the page. The slow path
# of `SecondOrderReflection`: each token is collected, then dropped because the request carries it.
CANARY_ECHO_FLOW = begin
  canaries = Array.new(256) { |i| "gq%08x" % (i.to_i64 * 2654435761_i64 % 4294967296_i64) }
  target = "/search?" + canaries.map_with_index { |c, i| "p#{i}=#{c}" }.join('&')
  flow("GET", target, "text/html; charset=utf-8",
    "GET #{target} HTTP/1.1\r\nHost: app.example.com\r\n\r\n".to_slice, nil,
    HTML_RESP_HEAD, ("<html><body>" + canaries.map { |c| "<li>#{c}</li>" }.join + "</body></html>").to_slice)
end

# 500 token-shaped strings the request does not carry and the ledger does not hold (a page of
# stored Miner canaries): the widest batched read `SecondOrderReflection` makes for a real page.
FOREIGN_CANARY_FLOW = begin
  foreign = Array.new(500) { |i| "gq%08x" % (i.to_i64 * 40503 + 7) }
  flow("GET", "/admin/params", "text/html; charset=utf-8",
    "GET /admin/params HTTP/1.1\r\nHost: app.example.com\r\n\r\n".to_slice, nil,
    HTML_RESP_HEAD, ("<html><body>" + foreign.map { |c| "<li>#{c}</li>" }.join + "</body></html>").to_slice)
end

# A ledger that holds nothing: every rule runs as it does in the analyzer, which always hands
# `SecondOrderReflection` one, and each token-shaped match costs the call and no store read.
EMPTY_LEDGER = ->(_tokens : Array(String)) { [] of Gori::Store::PlantedToken }

# A real ledger at its count bound, so the foreign-canary shape pays the store's keyed read.
FULL_LEDGER = begin
  path = File.tempname("gori-bench-ledger", ".db")
  store = Gori::Store.open(path)
  cap = Gori::Store::PROBE_PLANTED_CAP
  (0...cap).each_slice(1000) do |ids|
    store.insert_probe_planted(ids.map { |i| {"gq%08x" % (0x80000000_i64 + i), "query", "q"} }, "reflected_param", "app.example.com", nil)
  end
  at_exit do
    store.close
    {path, "#{path}-wal", "#{path}-shm"}.each { |f| File.delete?(f) }
  end
  Gori::Probe::Planted.lookup(store)
end

LEDGERS = {"500 foreign canaries" => FULL_LEDGER}

SHAPES = {
  "JSON API POST flow"   => JSON_FLOW,
  "JSON records POST"    => JSON_RECORD_FLOW,
  "SQL-padded query"     => SQL_PADDED_FLOW,
  "HTML document flow"   => HTML_FLOW,
  "HTML doc, 200 KiB"    => BIG_HTML_FLOW,
  "binary asset 180 KiB" => BIN_FLOW,
  "JS bundle flow"       => JS_FLOW,
  # Must stay in the SAME order of magnitude as the plain JS bundle. A large gap here means the
  # non-ASCII slow path is back.
  "JS bundle, non-ASCII"   => JS_I18N_FLOW,
  "304 Not Modified"       => NOT_MODIFIED_FLOW,
  "204 No Content POST"    => NO_CONTENT_FLOW,
  "small JSON GET"         => SMALL_JSON_FLOW,
  "302 redirect"           => REDIRECT_FLOW,
  "CSS stylesheet 24 KiB"  => CSS_FLOW,
  "HTML document, gzip"    => HTML_GZIP_FLOW,
  "JS bundle 1 MiB, gzip"  => BIG_JS_GZIP_FLOW,
  "browse GET cookie jar"  => COOKIE_JAR_FLOW,
  "weak JWT session"       => WEAK_JWT_FLOW,
  "ViewState page"         => VIEWSTATE_FLOW,
  "signed ViewState 15KiB" => SIGNED_VIEWSTATE_FLOW,
  "256 canaries echoed"    => CANARY_ECHO_FLOW,
  "500 foreign canaries"   => FOREIGN_CANARY_FLOW,
}

# `--rules`: where one flow's cost goes, rule by rule, in the order `Passive.analyze` runs them
# over one shared Context, so a memo is charged to the FIRST rule that fills it (`context` is
# `Context.new` itself). Bytes are exact (`GC.stats.total_bytes`); the µs column carries the
# timer's own overhead, so read it for ranking, not as an absolute.
def rule_breakdown(name : String, detail : Gori::Store::FlowDetail, n : Int32) : Nil
  rules = Gori::Probe::Passive::RULES
  bytes = Array(Int64).new(rules.size + 1, 0_i64)
  nanos = Array(Int64).new(rules.size + 1, 0_i64)
  acc = [] of Gori::Probe::Detection
  n.times do
    acc.clear
    b0 = GC.stats.total_bytes
    t0 = Time.instant
    ctx = Gori::Probe::Passive::Context.new(detail, planted: LEDGERS[name]? || EMPTY_LEDGER)
    nanos[0] += (Time.instant - t0).total_nanoseconds.to_i64
    bytes[0] += (GC.stats.total_bytes - b0).to_i64
    rules.each_with_index do |r, i|
      b0 = GC.stats.total_bytes
      t0 = Time.instant
      r.check(ctx, acc)
      nanos[i + 1] += (Time.instant - t0).total_nanoseconds.to_i64
      bytes[i + 1] += (GC.stats.total_bytes - b0).to_i64
    end
  end
  labels = ["context"] + rules.map(&.info.id)
  puts "\n#{name}: #{bytes.sum // n} B/flow, #{(nanos.sum / n / 1000).round(2)} µs/flow (#{n} runs)"
  order = (0...labels.size).to_a.sort_by! { |i| {-bytes[i], -nanos[i]} }
  order.each do |i|
    next if bytes[i] == 0 && nanos[i] // n < 200
    printf("  %-26s %10d B %10.2f µs\n", labels[i], bytes[i] // n, nanos[i] / n / 1000)
  end
end

# `--active`: the ACTIVE gate over the same shapes, every `Active::RULES` `dedup_key` the
# analyzer asks per captured flow once active probing is on (`Analyzer#active_keys`,
# `Active.fresh?`). It runs on the passive fiber whether or not anything is then sent.
#
# Two copies of each flow alternate, with their own request buffers, because every captured flow
# arrives in fresh ones: a bench that asked about one buffer forever would measure a warm memo.
def active_gate(name : String, detail : Gori::Store::FlowDetail, n : Int32) : Nil
  opts = Gori::Probe::Active::Options::DEFAULT
  twin = Gori::Store::FlowDetail.new(detail.row, detail.http_version, detail.request_head.dup,
    detail.request_body.try(&.dup), detail.response_head, detail.response_body)
  flows = {detail, twin}
  b0 = GC.stats.total_bytes
  t0 = Time.instant
  n.times { |i| Gori::Probe::Active::RULES.each(&.dedup_key(flows[i & 1], opts)) }
  printf("  %-24s %10.2f µs %10d B\n", name, (Time.instant - t0).total_microseconds / n,
    (GC.stats.total_bytes - b0) // n)
end

if ARGV.includes?("--active")
  puts "Active dedup_key gate per flow (#{Gori::Probe::Active::RULES.size} rules):"
  SHAPES.each { |name, detail| active_gate(name, detail, 2000) }
  exit
end

if ARGV.includes?("--rules")
  SHAPES.each { |name, detail| rule_breakdown(name, detail, detail.response_body.try(&.size.>(100_000)) ? 50 : 2000) }
  exit
end

# Any other argument filters the shapes by substring, so one row can be rerun alone.
only = ARGV.reject(&.starts_with?("--"))

puts "Probe passive scan — full Passive.analyze per flow:"
puts "  JSON POST body: #{JSON_BODY.size} bytes; HTML document: #{HTML_BODY.size} bytes"
puts "  JS bundle: #{JS_BODY.size} bytes (at the CLIENT_BODY_CAP ceiling)"
puts "  JS bundle + non-ASCII regex literal: #{JS_I18N_BODY.size} bytes"
puts "  binary asset: #{BIN_BODY.size} bytes (invalid UTF-8 by construction)"
puts "  (detections: json=#{Gori::Probe::Passive.analyze(JSON_FLOW).size}" \
     " html=#{Gori::Probe::Passive.analyze(HTML_FLOW).size}" \
     " js=#{Gori::Probe::Passive.analyze(JS_FLOW).size}" \
     " js_i18n=#{Gori::Probe::Passive.analyze(JS_I18N_FLOW).size}" \
     " binary=#{Gori::Probe::Passive.analyze(BIN_FLOW).size}" \
     " small=#{SHAPES.values.last(5).sum { |d| Gori::Probe::Passive.analyze(d).size }})"

Benchmark.ips do |x|
  SHAPES.each do |name, detail|
    next unless only.empty? || only.any? { |o| name.includes?(o) }
    ledger = LEDGERS[name]? || EMPTY_LEDGER
    x.report(name.ljust(22)) { Gori::Probe::Passive.analyze(detail, planted: ledger) }
  end
end
