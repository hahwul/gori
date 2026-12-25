require "./spec_helper"
require "./support/mcp_harness"

private def capture(store, host, method, target, status = nil)
  id = store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "http", host: host, port: 80,
    method: method, target: target, http_version: "HTTP/1.1",
    head: "#{method} #{target} HTTP/1.1\r\nHost: #{host}\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
  if status
    store.update_response(Gori::Store::CapturedResponse.new(
      flow_id: id, status: status, head: "HTTP/1.1 #{status} X\r\n\r\n".to_slice))
  end
  id
end

private def capture_typed(store, target, status, content_type)
  id = capture(store, "t.test", "GET", target)
  store.update_response(Gori::Store::CapturedResponse.new(
    flow_id: id, status: status, content_type: content_type,
    head: "HTTP/1.1 #{status} X\r\nContent-Type: #{content_type}\r\n\r\n".to_slice))
  id
end

# One flow on a non-default port, in each of the two wire shapes gori captures. The plaintext
# forward-proxy request arrives ABSOLUTE-form (its target carries the authority); the
# CONNECT-tunnelled one arrives ORIGIN-form. Both are the same origin on the same port.
private def capture_on_port(store, scheme, host, port, target)
  store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: scheme, host: host, port: port,
    method: "GET", target: target, http_version: "HTTP/1.1",
    head: "GET #{target} HTTP/1.1\r\nHost: #{host}\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
end

describe Gori::QL do
  it "compiles url: field filters" do
    f = Gori::QL.parse("url:shop.demo.test")
    f.sql.should contain("LIKE ? ESCAPE '\\'")
    f.args.should eq(["%shop.demo.test%"])
  end

  it "compiles size: filters with byte unit suffixes (k, M, G)" do
    Gori::QL.parse("size:>10k").args.should eq([10240_i64])
    Gori::QL.parse("size:>=1M").args.should eq([1048576_i64])
  end

  it "reads an equality on dur: or a size: with a unit as what its column rounds to" do
    Gori::QL.parse("dur:12").sql.should eq("((duration_us >= ? AND duration_us < ?))")
    Gori::QL.parse("dur:12").args.should eq([11_500_i64, 12_500_i64])
    Gori::QL.parse("dur:=12ms").args.should eq([11_500_i64, 12_500_i64])
    Gori::QL.parse("dur:1.2").args.should eq([1_150_i64, 1_250_i64])
    Gori::QL.parse("dur:1.5s").args.should eq([1_450_000_i64, 1_550_000_i64])
    # Typed to the microsecond, or past it, it names that one microsecond.
    Gori::QL.parse("dur:0.123").args.should eq([123_i64, 124_i64])
    Gori::QL.parse("dur:0.1234567").args.should eq([123_i64, 124_i64])
    Gori::QL.parse("ttfb:12").sql.should eq("((ttfb_us >= ? AND ttfb_us < ?))")
    Gori::QL.parse("respsize:3.4kb").args.should eq([3431_i64, 3534_i64])
    Gori::QL.parse("size:1M").args.should eq([524_288_i64, 1_572_864_i64])
    # A plain byte count is exact, and so is every other comparison.
    Gori::QL.parse("respsize:3482").args.should eq([3482_i64])
    Gori::QL.parse("dur:>=12").args.should eq([12_000_i64])
  end

  it "compiles AND-ed terms with parameterised values" do
    f = Gori::QL.parse("host:acme status:>=500")
    f.sql.should eq("((host) LIKE ? ESCAPE '\\' AND status >= ?)")
    f.args.should eq(["%acme%", 500])
  end

  it "compiles a status class to a range" do
    f = Gori::QL.parse("status:4xx")
    f.sql.should eq("((+status >= ? AND +status < ?))") # clause-wrap around the range term
    f.args.should eq([400, 500])
    # Case-insensitively: `InterceptFilter` folds the value before its class test, so a colour
    # rule's `status:5XX` painted rows while the History query for the same string was DROPPED.
    Gori::QL.parse("status:5XX").should eq(Gori::QL.parse("status:5xx"))
    Gori::QL.parse("status:>=5XX").should eq(Gori::QL.parse("status:>=5xx"))
  end

  it "honours a comparison operator against a status class" do
    Gori::QL.parse("status:>=5xx").sql.should eq("(status >= ?)")
    Gori::QL.parse("status:>=5xx").args.should eq([500])
    Gori::QL.parse("status:<4xx").args.should eq([400])  # below the class floor
    Gori::QL.parse("status:>4xx").args.should eq([500])  # strictly above the 4xx class
    Gori::QL.parse("status:<=4xx").args.should eq([500]) # at or below the class (status < 500)
  end

  # A failed flow is stored with status 0. `status:<400` listed every one of them as a success.
  it "leaves a flow that got no response out of an upper bound, unless 0 is what it names" do
    with_store do |store|
      ids = {200, 404, 0}.map do |status|
        id = capture(store, "a.test", "GET", "/#{status}", status == 0 ? nil : status)
        if status == 0
          store.update_response(Gori::Store::CapturedResponse.new(flow_id: id, status: 0, head: Bytes.empty,
            state: Gori::Store::FlowState::Error, error: "connection refused"))
        end
        id
      end
      hits = ->(q : String) { store.search(Gori::QL.parse(q), 10).map(&.id).sort! }
      ["status:<400", "status:<=399", "status:<4xx", "status:<=3xx"].each { |q| hits.call(q).should eq([ids[0]]), q }
      ["status:<1", "status:<=0", "status:0"].each { |q| hits.call(q).should eq([ids[2]]), q }
      hits.call("status:>=400").should eq([ids[1]])
      hits.call("-status:<400").should eq([ids[1], ids[2]])
    end
  end

  it "escapes LIKE metacharacters so % and _ match literally" do
    f = Gori::QL.parse("host:ac%e_")
    f.sql.should eq("((host) LIKE ? ESCAPE '\\')")
    f.args.should eq(["%ac\\%e\\_%"]) # the user's % and _ are backslash-escaped
  end

  it "compiles OR groups and negation" do
    # The OR now parenthesises as a whole rather than wrapping each side (a shape
    # change from the AST compiler; the predicate is identical). Every other clause
    # shape is byte-for-byte what the old flat parser emitted.
    f = Gori::QL.parse("method:get OR -host:cdn")
    f.sql.should eq("(upper(method) = ? OR NOT ((host) LIKE ? ESCAPE '\\'))")
    f.args.should eq(["GET", "%cdn%"])
  end

  it "treats bare words as free text over method/host/path" do
    f = Gori::QL.parse("login")
    f.args.should eq(["%login%", "%login%", "%login%"])
  end

  it "free-texts the WHOLE token for an unknown/typo'd field (keeps the prefix)" do
    # `hosst:acme` is a typo of `host:`. The fallback must search the full token, not
    # just the value after the ':', so the prefix isn't silently dropped (and a typo
    # surfaces as a no-match rather than masquerading as a successful host filter).
    f = Gori::QL.parse("hosst:acme.test")
    f.sql.should start_with("(((method) LIKE ? ESCAPE '\\' OR (host) LIKE ? ESCAPE '\\' OR ((target) LIKE ? ESCAPE '\\' OR ")
    f.args.should eq(["%hosst:acme.test%", "%hosst:acme.test%", "%hosst:acme.test%", "(?i)hosst(?:\\:|%3A)acme\\.test"])
  end

  it "free-texts flag: as an unknown field (no flow-flag store yet)" do
    # gori has no per-flow flag store (Store#flags_for is a stub), so `flag:` is not a
    # real field: it free-texts the whole token like any other unknown field rather
    # than compiling to a silent never-match that looks like a working-but-empty filter.
    f = Gori::QL.parse("flag:reflected")
    f.args.first(3).should eq(["%flag:reflected%", "%flag:reflected%", "%flag:reflected%"])
  end

  it "matches everything for an empty query" do
    Gori::QL.parse("   ").sql.should eq("1")
  end

  it "compiles a body: term to a signature check and a read of the flows it lets through" do
    f = Gori::QL.parse("body:token")
    f.sql.should contain("CASE WHEN gori_body_maybe(")
    f.sql.should contain("gori_body_match(")
    f.args.should contain("(?i)token")
    f.uses_index?.should be_true
    Gori::QL.parse("host:a").uses_index?.should be_false
  end

  # Stripping them searched a DIFFERENT needle than the one typed —
  # `"a<TAB>b"` found `ab` — so the term is dropped instead, and `analyze` names it.
  it "drops a body:/header: value carrying a control/NUL char rather than searching it altered" do
    {"body:to\u0000ke\u001fn", "body:\"a\tb\"", "header:x\u0001y", "resp.body:to\u0000ken"}.each do |q|
      f = Gori::QL.parse(q)
      f.args.should be_empty
      f.sql.should eq("1")
      Gori::QL.analyze(q).clean?.should be_false
    end
  end

  it "searches a literal quote written as \\\" inside quotes" do
    Gori::QL.parse(%(body:"\\"role\\":\\"admin\\"")).args.should contain(Gori::Spelling.body(%("role":"admin")))
  end

  # …and a value made ENTIRELY of control bytes strips to "", which `like("")` turns into
  # `'%%'` — matching every flow with a body, and `-body:` excluding every one. That is the
  # silent-BROADEN direction, and `QL.analyze` called the query clean so `strict:` never saw
  # it. `field_cond`'s empty guard runs before the strip, so `body:` and `body:\x01` had to be
  # made to agree: both drop the term.
  it "drops a body: term whose value is only control characters" do
    only_control = Gori::QL.parse("body:\u0001\u001f")
    only_control.args.should be_empty
    only_control.sql.should_not contain("request_body")
    only_control.uses_index?.should be_false
    # The genuinely-empty spelling already behaved this way; now the two agree.
    only_control.sql.should eq(Gori::QL.parse("body:").sql)
    # Negated, the broadening was an EXCLUDE-everything - same fix, same term dropped.
    Gori::QL.parse("-body:\u0001").sql.should_not contain("request_body")
    # And `analyze` now REPORTS it: while the term compiled to '%%' the query read CLEAN,
    # so `strict:` / `ql_explain` said nothing about a filter that had quietly inverted.
    Gori::QL.analyze("body:\u0001").clean?.should be_false
  end

  it "reads the bodies for a value the index is too coarse for" do
    short = Gori::QL.parse("body:ab")
    short.sql.should_not contain("gori_body_maybe")
    short.uses_index?.should be_false
    short.args.should contain("(?i)ab")
  end

  # The <3-char fallback used `CAST(request_body AS TEXT)`, which SQLite truncates at the first
  # NUL — so a needle sitting AFTER a NUL byte was invisible, a monotonicity violation (a
  # shorter needle matching fewer rows) that cannot be explained to an operator. This is a tool
  # whose targets deliberately put NULs in bodies, so the short path scans the raw bytes
  # through SafeRegexp, which is NUL-transparent. Asserted against a real store because the bug lived in SQLite's
  # cast, not in the SQL text.
  it "finds a short (<3-char) body: needle that sits AFTER a NUL byte" do
    with_store do |store|
      buried = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "http", host: "acme.test", port: 80,
        method: "POST", target: "/bin", http_version: "HTTP/1.1",
        head: "POST /bin HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice,
        body: Bytes[0x68, 0x65, 0x61, 0x64, 0x00, 0x4E, 0x55, 0x4C, 0x4E, 0x45, 0x45, 0x44], source: Gori::FlowSource::Kind::Proxy))
      store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 2_i64, scheme: "http", host: "acme.test", port: 80,
        method: "GET", target: "/other", http_version: "HTTP/1.1",
        head: "GET /other HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice,
        body: "plain".to_slice, source: Gori::FlowSource::Kind::Proxy))
      store.flush

      # `NU` sits past the NUL. The <3-char blob path is byte-wise, so it finds it regardless of
      # the cast-at-NUL truncation the fix removed.
      store.search(Gori::QL.parse("body:NU"), 50).map(&.id).should eq([buried])
      store.search(Gori::QL.parse("body:nu"), 50).map(&.id).should eq([buried]) # still case-insensitive
      store.search(Gori::QL.parse("body:zz"), 50).map(&.id).should be_empty

      # `-body:x` (negation) must KEEP a bodyless flow, not drop it. An unguarded predicate
      # over a NULL body yields NULL, and `NOT NULL` is NULL, which SQLite's three-valued
      # logic EXCLUDES — a silent narrow of the negated form, which the clause's own
      # `IS NOT NULL` guard is there to stop. `buried` has `NU`, `bodyless` has no body.
      bodyless = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 3_i64, scheme: "http", host: "acme.test", port: 80,
        method: "GET", target: "/none", http_version: "HTTP/1.1",
        head: "GET /none HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
      neg = store.search(Gori::QL.parse("-body:NU"), 50).map(&.id)
      neg.should contain(bodyless)   # kept — it has no body to match
      neg.should_not contain(buried) # excluded — its body does contain NU
    end
  end

  it "compiles size: as a comparison on the TOTAL (req+resp), matching the displayed size" do
    f = Gori::QL.parse("size:>1000")
    f.sql.should eq("((request_size + COALESCE(response_size, 0)) > ?)")
    f.args.should eq([1000_i64])
    Gori::QL.parse("size:<=500").sql.should eq("((request_size + COALESCE(response_size, 0)) <= ?)")
    Gori::QL.parse("size:0").sql.should eq("((request_size + COALESCE(response_size, 0)) = ?)") # bare → equality
  end

  it "compiles reqsize: / respsize: against a single side" do
    Gori::QL.parse("reqsize:>1000").sql.should eq("(request_size > ?)")
    Gori::QL.parse("respsize:<500").sql.should eq("(response_size < ?)")
  end

  it "compiles dur: as milliseconds against duration_us, honouring ms/s suffixes" do
    Gori::QL.parse("dur:>500").sql.should eq("(duration_us > ?)")
    Gori::QL.parse("dur:>500").args.should eq([500_000_i64]) # bare magnitude = ms
    Gori::QL.parse("dur:>500ms").args.should eq([500_000_i64])
    Gori::QL.parse("dur:>2s").args.should eq([2_000_000_i64])
    Gori::QL.parse("dur:<=1.5s").sql.should eq("(duration_us <= ?)")
    Gori::QL.parse("dur:<=1.5s").args.should eq([1_500_000_i64]) # fractional seconds
  end

  it "filters first-byte and total time with the same units as dur" do
    Gori::QL.parse("ttfb:>2s").sql.should eq("(ttfb_us > ?)")
    Gori::QL.parse("ttfb:>2s").args.should eq([2_000_000_i64])
    Gori::QL.parse("duration:<=1.5s").sql.should eq("(duration_us <= ?)")
    Gori::QL.parse("duration:<=1.5s").args.should eq([1_500_000_i64])
    Gori::QL.parse("ttfb:>fast").sql.should eq("1")
  end

  it "parses the dur: ms/s suffix case-insensitively (like size:'s kb/mb)" do
    Gori::QL.parse("dur:>2S").sql.should eq("(duration_us > ?)") # not silently dropped
    Gori::QL.parse("dur:>2S").args.should eq([2_000_000_i64])
    Gori::QL.parse("dur:>=500MS").args.should eq([500_000_i64])
    Gori::QL.parse("dur:<1.5S").args.should eq([1_500_000_i64])
  end

  it "drops a size:/dur: term whose magnitude is not numeric (match-all EMPTY)" do
    Gori::QL.parse("size:big").sql.should eq("1")
    Gori::QL.parse("dur:>fast").sql.should eq("1")
  end

  it "drops an out-of-range / non-finite dur: magnitude instead of raising OverflowError" do
    Gori::QL.parse("dur:>1e20").sql.should eq("1")           # ms-scaled (×1000) overflows Int64 µs
    Gori::QL.parse("dur:>1e16s").sql.should eq("1")          # s-scaled (×1e6) overflows
    Gori::QL.parse("dur:>nan").sql.should eq("1")            # NaN is non-finite
    Gori::QL.parse("dur:>500").args.should eq([500_000_i64]) # a sane value still compiles
  end

  # What a client puts on the wire is percent-encoded, and what an operator types is not.
  it "finds encoded text in path:, url:, header: and as a word" do
    with_store do |store|
      add = ->(target : String, header : String) do
        store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "https", host: "acme.test", port: 443, method: "GET", target: target, http_version: "HTTP/1.1",
          head: "GET #{target} HTTP/1.1\r\nHost: acme.test\r\n#{header}\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
      end
      search = add.call("/%EA%B2%80%ec%83%89?q=red+shoes", "Referer: https://x.test/?q=%EA%B2%B0%EC%A0%9C\r\n")
      redirect = add.call("/login?next=https%3A%2F%2Fevil.test%2Fcb&mail=bob%40corp.test", "Cookie: j=%7B%22id%22%3A7%7D\r\n")
      absolute = add.call("http://acme.test/s?q=%3Cscript%3E%20x", "")
      raw = add.call("/a+b/검색/c@d", "X-Note: <b>\r\n")
      store.flush
      {"path:검색" => [search, raw], "url:검색" => [search, raw], "검색" => [search, raw], "path:결제" => [] of Int64,
       %(path:"red shoes") => [search], %("red shoes") => [search], "path:red+shoes" => [search],
       "path:https://evil.test/cb" => [redirect], "url:https://acme.test/login?next=https://evil" => [redirect],
       "https://evil.test/cb" => [redirect], "bob@corp.test" => [redirect], "path:bob%40corp" => [redirect],
       "path:<script>" => [absolute], %(path:"<script> x") => [absolute], "path:c@d" => [raw], "path:a+b" => [raw],
       "-path:검색" => [redirect, absolute], "path~검색" => [raw],
       "header:결제" => [search], %q(header:"\"id\":7") => [redirect], "header:<b>" => [raw]}.each do |query, ids|
        store.search(Gori::QL.parse(query), 50, raise_on_error: true).map(&.id).sort!.should eq(ids.sort), query
      end
    end
  end

  # The pattern of its spellings would be more than PCRE2 compiles.
  it "finds a very long value as typed" do
    with_store do |store|
      long = "가나다 \"라\", " * 700
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "http", host: "acme.test", port: 80, method: "POST", target: "/x", http_version: "HTTP/1.1",
        head: "POST /x HTTP/1.1\r\nX-Long: #{long}\r\n\r\n".to_slice, body: long.to_slice, source: Gori::FlowSource::Kind::Proxy))
      store.flush
      typed = long.gsub('"', "\\\"").strip
      {"header:", "body:"}.each do |field|
        store.search(Gori::QL.parse(%(#{field}"#{typed}")), 5, raise_on_error: true).map(&.id).should eq([id]), field
        store.search(Gori::QL.parse(%(-#{field}"#{typed}")), 5, raise_on_error: true).should be_empty, field
      end
      store.search(Gori::QL.parse(%(path:"#{typed}")), 5, raise_on_error: true).should be_empty
      message = ->(text : String) do
        Gori::InterceptFilter::Subject.new(method: "POST", host: "acme.test", target: "/x", scheme: "http",
          head: "POST /x HTTP/1.1\r\nX-Long: #{text}\r\n\r\n".to_slice, payload: text.to_slice, port: 80)
      end
      slashes = "C:\\\\\\\\Users\\\\\\\\Дом" * 100 # its runs are what a pattern is too large for
      {long.strip, slashes}.each do |value|
        {"header", "body"}.each do |field|
          filter = Gori::InterceptFilter.new("#{field}:#{Gori::FilterAst.quote(value)}")
          filter.matches?(message.call(value)).should be_true
          filter.matches?(message.call("%41 #{value.upcase}")).should be_true
          filter.matches?(message.call("%41 \\n &amp;")).should be_false
        end
      end
    end
  end

  it "reads header lines with header:, and the start line too with header~" do
    with_store do |store|
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "http", host: "acme.test", port: 80, method: "GET", target: "/login", http_version: "HTTP/1.1",
        head: "GET /login HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
      store.update_response(Gori::Store::CapturedResponse.new(flow_id: id, status: 200, head: "HTTP/1.1 200 OK\nServer: x\n\n".to_slice))
      store.flush
      found = ->(query : String) { store.search(Gori::QL.parse(query), 5, raise_on_error: true).size == 1 }
      ["header:login", "header:ok", "header:http/1.1", "resp.header:200"].each { |query| found.call(query).should be_false, query }
      ["header:host", "header:server", "resp.header:server", "header~^GET", "header~200.OK", "-header:login"].each { |query| found.call(query).should be_true, query }
    end
  end

  it "compiles header: as a case-insensitive substring over the head bytes" do
    # Long needles use a case-insensitive literal REGEXP (SafeRegexp is NUL-transparent);
    # CAST+LIKE truncated at the first NUL and missed headers stored after an embedded 0x00.
    f = Gori::QL.parse("header:Set-Cookie")
    f.sql.should eq("((CAST(substr(request_head, instr(request_head, x'0A')) AS TEXT) REGEXP ? OR " \
                    "(response_head IS NOT NULL AND CAST(substr(response_head, instr(response_head, x'0A')) AS TEXT) REGEXP ?)))")
    f.args.should eq(["(?i)Set\\-Cookie", "(?i)Set\\-Cookie"])
  end

  it "compiles a short header: needle exactly like a long one" do
    # `header:` has no index to fall off, so it never had a reason for a second spelling.
    f = Gori::QL.parse("header:ab")
    f.sql.should eq(Gori::QL.parse("header:abc").sql)
    f.args.should eq(["(?i)ab", "(?i)ab"])
  end

  it "matches header: past an embedded NUL in the stored head bytes" do
    # CAST AS TEXT LIKE stopped at the first NUL; the SafeRegexp path must not.
    with_store do |store|
      head = "HTTP/1.1 200 OK\r\nX-Trace: a\u0000b\r\nSet-Cookie: sid=1\r\n\r\n".to_slice
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "http", host: "acme.test", port: 80,
        method: "GET", target: "/", http_version: "HTTP/1.1",
        head: "GET / HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: id, status: 200, head: head))
      store.flush
      store.search(Gori::QL.parse("header:Set-Cookie"), 50).map(&.id).should eq([id])
      store.search(Gori::QL.parse("header:set-cookie"), 50).map(&.id).should eq([id]) # case-insensitive
    end
  end

  # #884. `url:` used to read the port only when the capture happened to be absolute-form —
  # the plaintext forward-proxy shape — so `url:19316` found the http flow and silently missed
  # the https flow beside it on the same port, while History's own url column printed the port
  # for both. The same expression backs Scope's string/regex rules, where the miss was a
  # fail-OPEN: an exclude naming a port did not hold over TLS.
  it "url: matches a non-default port on BOTH wire shapes" do
    with_store do |store|
      capture_on_port(store, "http", "127.0.0.1", 19316, "http://127.0.0.1:19316/x") # plaintext, absolute-form
      capture_on_port(store, "https", "127.0.0.1", 19316, "/x")                      # tunnelled, origin-form
      capture_on_port(store, "https", "127.0.0.1", 443, "/x")                        # same host, default port

      rows = store.search(Gori::QL.parse("url:19316"), 50)
      rows.size.should eq(2)
      rows.map(&.scheme).to_set.should eq({"http", "https"}.to_set)
      rows.map(&.url).to_set.should eq({"http://127.0.0.1:19316/x", "https://127.0.0.1:19316/x"}.to_set)
    end
  end

  # Two services on one host: `host:` is the hostname alone, so only `port:` tells them apart.
  it "port: separates two services on one host, with status:'s comparisons" do
    with_store do |store|
      api = capture_on_port(store, "http", "acme.test", 8080, "/x")
      admin = capture_on_port(store, "https", "acme.test", 9443, "/x")
      ids = ->(q : String) { store.search(Gori::QL.parse(q), 50).map(&.id).sort! }
      ids.call("host:acme.test port:8080").should eq([api])
      ids.call("port:>=9000").should eq([admin])
      ids.call("-port:8080").should eq([admin])
      Gori::QL.known_field?("port").should be_true
      Gori::QL.analyze("port:abc").ignored.should eq(["port:abc"])
      Gori::QL.analyze("port:8xx").ignored.should eq(["port:8xx"]) # no class shorthand on a port
    end
  end

  # `path:` reads the PATH, not the raw target. A plaintext forward-proxy flow keeps its
  # absolute-form target (P7), so `path~^/admin` missed it while `path:http` and `path:<port>`
  # matched every such flow.
  it "path: reads the origin-form path on BOTH wire shapes" do
    with_store do |store|
      abs = capture_on_port(store, "http", "127.0.0.1", 19316, "http://127.0.0.1:19316/admin/panel")
      org = capture_on_port(store, "https", "127.0.0.1", 19316, "/admin/x")
      qry = capture_on_port(store, "http", "acme.test", 80, "http://acme.test?next=/admin")
      bare = capture_on_port(store, "http", "acme.test", 80, "HTTP://acme.test")

      store.search(Gori::QL.parse("path~^/admin"), 50).map(&.id).sort!.should eq([abs, org])
      store.search(Gori::QL.parse("path:19316"), 50).should be_empty
      store.search(Gori::QL.parse("path:http"), 50).should be_empty
      store.search(Gori::QL.parse("path~^/\\?next="), 50).map(&.id).should eq([qry])
      store.search(Gori::QL.parse("path~^/$"), 50).map(&.id).should eq([bare])
    end

    # The in-memory twin (intercept / Rewriter filters) reads the same projection.
    subject = Gori::InterceptFilter::Subject.new(
      method: "GET", host: "127.0.0.1", target: "http://127.0.0.1:19316/admin/panel", scheme: "http")
    Gori::InterceptFilter.new("path~^/admin").matches?(subject).should be_true
    Gori::InterceptFilter.new("path:19316").matches?(subject).should be_false
  end

  # The other half of the same rule: a default port is NOT part of the canonical URL
  # (RFC 3986 §3.2.3), so building the authority must not hand every ordinary flow a `:443`
  # for `url:443` to match.
  it "url: does not invent a default port" do
    with_store do |store|
      capture_on_port(store, "https", "acme.test", 443, "/x")
      capture_on_port(store, "http", "acme.test", 80, "/y")

      store.search(Gori::QL.parse("url:443"), 50).should be_empty
      store.search(Gori::QL.parse("url:80"), 50).should be_empty
      store.search(Gori::QL.parse("url:https://acme.test/x"), 50).size.should eq(1)
    end
  end

  # An IPv6 host is stored BARE (the CONNECT/tunnel path strips the brackets), so the SQL
  # authority has to put them back or `url:` reads `https://::1:8443/x` — a string no operator
  # can type and no URL parser accepts.
  it "url: brackets an IPv6 literal the way FlowRow#url does" do
    with_store do |store|
      capture_on_port(store, "https", "::1", 8443, "/x")
      rows = store.search(Gori::QL.parse("url:[::1]:8443"), 50)
      rows.map(&.url).should eq(["https://[::1]:8443/x"])
    end
  end

  # The SQL/Crystal parity that both halves of the #884 split rest on: `URL_EXPR` must be the
  # string `Gori::Url.request_url` builds WITH the port, and `URL_EXPR_NO_PORT` the string
  # `Scope.request_url` builds without it. They are written twice — once in SQL, once in
  # Crystal — so nothing but a test can hold them together.
  it "URL_EXPR and URL_EXPR_NO_PORT are the two Crystal builders, row for row" do
    with_store do |store|
      rows = [
        {"https", "127.0.0.1", 19316, "/x"},
        {"https", "acme.test", 443, "/a?b=c"},
        {"http", "acme.test", 8080, "/a"},
        {"https", "::1", 8443, "/x"},
        {"http", "acme.test", 8080, "http://other.test:8080/x"}, # absolute-form capture
        {"https", "acme.test", 8443, "*"},                       # OPTIONS asterisk-form
      ]
      rows.each { |(scheme, host, port, target)| capture_on_port(store, scheme, host, port, target) }

      rows.each do |(scheme, host, port, target)|
        # `url~` compiles to URL_EXPR: an anchored exact regex matches iff SQLite built the
        # very string the Crystal side builds.
        with_port = Gori::Url.request_url(scheme, host, target, port)
        store.search(Gori::QL.parse("url~^#{Regex.escape(with_port)}$"), 50)
          .map(&.url).should eq([with_port])

        # A scope INCLUDE compiles to URL_EXPR_NO_PORT, the port-free twin.
        scope = Gori::Scope.load(store)
        scope.rules.each { |r| scope.remove(r.id) }
        scope.add("include", "regex", "^#{Regex.escape(Gori::Scope.request_url(scheme, host, target))}$")
        scope.enable
        store.search(scope.filter, 50).map(&.target).should contain(target)
      end
    end
  end

  it "compiles the ~ operator to a REGEXP over text fields" do
    Gori::QL.parse("host~^api\\.").sql.should eq("(host REGEXP ?)")
    Gori::QL.parse("host~^api\\.").args.should eq(["^api\\."])
    Gori::QL.parse("path~\\.json$").sql.should eq("(#{Gori::QL::PATH_EXPR} REGEXP ?)")
    Gori::QL.parse("url~^https").sql.should eq(
      "((CASE WHEN lower(substr(target, 1, 7)) = 'http://' OR lower(substr(target, 1, 8)) = 'https://' " \
      "THEN target ELSE (scheme || '://' " \
      "|| (CASE WHEN instr(host, ':') > 0 AND substr(host, 1, 1) <> '[' THEN '[' || host || ']' ELSE host END) " \
      "|| (CASE WHEN port = (CASE WHEN scheme = 'https' THEN 443 ELSE 80 END) THEN '' ELSE ':' || port END) " \
      "|| (CASE WHEN target = '' OR substr(target, 1, 1) = '/' THEN target ELSE '/' || target END)) END) REGEXP ?)")

    body = Gori::QL.parse("body~secret\\d+")
    body.sql.should contain("(request_body IS NOT NULL AND gori_body_match(?, request_head, request_body, NULL, 0, NULL)) OR " \
                            "(response_body IS NOT NULL AND gori_body_match(?, response_head, response_body, content_type, 0, NULL))")
    body.args.last(2).should eq(["secret\\d+", "secret\\d+"])
    # Nothing in it is required, so there is nothing to ask the index first.
    Gori::QL.parse("body~\\d+").args.should eq(["\\d+", "\\d+"])

    # `method` and `scheme` are text columns too: `method~^P(OST|UT)$` is the one-term spelling
    # of "every write verb", which `method:` (exact) could only say as a three-way OR.
    Gori::QL.parse("method~^P(OST|UT)$").sql.should eq("(method REGEXP ?)")
    Gori::QL.parse("method~^P(OST|UT)$").args.should eq(["^P(OST|UT)$"])
    Gori::QL.parse("scheme~^https?$").sql.should eq("(scheme REGEXP ?)")
    Gori::QL::REGEX_FIELDS.should contain("method")
    Gori::QL::REGEX_FIELDS.should contain("scheme")
    Gori::QL.known_field?("method", regex: true).should be_true
    Gori::QL.known_field?("res.body", regex: true).should be_true # aliases resolve here too

    hdr = Gori::QL.parse("header~^Set-Cookie:") # `~` wins over a later ':' in the value
    hdr.sql.should eq("((CAST(request_head AS TEXT) REGEXP ? OR " \
                      "(response_head IS NOT NULL AND CAST(response_head AS TEXT) REGEXP ?)))")
    hdr.args.should eq(["^Set-Cookie:", "^Set-Cookie:"])
  end

  it "picks the first separator so a regex value may itself contain ':'" do
    Gori::QL.parse("body~https?://x").args.last(2).should eq(["https?://x", "https?://x"])
  end

  it "emits a never-matches clause for an invalid ~ regex (no raise)" do
    f = Gori::QL.parse("body~[")
    f.sql.should eq("(0)")
    f.args.should be_empty
  end

  it "free-texts a ~ token on an UNKNOWN field instead of never-matching" do
    # `foo` is not a field at all, so `~` is not a regex operator here: the whole token
    # must fall back to a free-text LIKE search, NOT compile to the never-match clause
    # (the validity guard only applies to real regex fields).
    f = Gori::QL.parse("foo~[")
    f.sql.should start_with("(((method) LIKE ? ESCAPE '\\' OR (host) LIKE ? ESCAPE '\\' OR ((target) LIKE ? ESCAPE '\\' OR ")
    f.args.first(3).should eq(["%foo~[%", "%foo~[%", "%foo~[%"])
  end

  it "DROPS and reports a ~ on a field QL has but offers no regex on" do
    # `status~5..` names a real field under an advertised operator, and the field has no `~`
    # form. It used to free-text — a literal search for the text `status~5..` over
    # method/host/target, which matches nothing and was reported CLEAN — while the bar painted
    # `status~` as a field. Now it is dropped like `resp.status:` is: `analyze` names it,
    # `strict:`/`ql_explain`/the CLI warning see it, and a query that was ONLY this is refused.
    %w[status~5.. size~1 dur~\d+ proto~ws stub~true src~proxy scope~in resp.size~1].each do |q|
      Gori::QL.parse(q, scope: Gori::QL::SCOPE_SHAPE_ONLY).should eq(Gori::QL::EMPTY), q
      Gori::QL.analyze(q, scope: Gori::QL::SCOPE_SHAPE_ONLY).ignored.should eq([q]), q
      Gori::QL.invalid_regex_terms(q).should be_empty, q # dropped, not "never-match"
      Gori::QL.known_field?(q.split('~').first, regex: true).should be_false, q
    end
    # The drop is a leaf: the rest of an AND-chain still applies (and reports the broaden).
    mixed = Gori::QL.parse("host:a status~5..")
    mixed.should eq(Gori::QL.parse("host:a"))
    Gori::QL.analyze("host:a status~5..").ignored.should eq(["status~5.."])
  end

  # gRPC reads BOTH sides' Content-Type: it is a type the request sends too, and a call
  # answered with a proxy's `text/html` 502 — or not answered at all — is still a gRPC call.
  # `Proto.classify` makes the same two-sided test, which is the point of this whole module:
  # the label the column prints and the value the filter matches cannot drift.
  #
  # `ws` reads BOTH transports for the same reason (#743): a WebSocket over HTTP/2 is an
  # RFC 8441 extended CONNECT answered `200`, so `status = 101` alone omitted every h2 socket
  # from the one filter an operator reaches for to find sockets. The token comes off the V16
  # `connect_protocol` column, by EQUALITY — `connect-udp`/`connect-ip` are extended CONNECTs
  # that are not RFC 6455 framing and must not match.
  it "compiles proto: over BOTH WS transports (grpc either side, sse by response)" do
    Gori::QL.parse("proto:ws").sql.should eq(
      "(((status IS NOT NULL AND status = 101) OR " \
      "(status IS NOT NULL AND +status >= 200 AND +status < 300 AND " \
      "connect_protocol IS NOT NULL AND lower(connect_protocol) = 'websocket')))")
    Gori::QL.parse("proto:websocket").sql.should eq( # alias
"(((status IS NOT NULL AND status = 101) OR " \
"(status IS NOT NULL AND +status >= 200 AND +status < 300 AND " \
"connect_protocol IS NOT NULL AND lower(connect_protocol) = 'websocket')))")
    Gori::QL.parse("proto:grpc").sql.should eq(
      "(((content_type IS NOT NULL AND (ltrim(content_type, char(9, 10, 11, 12, 13, 32)) LIKE 'application/grpc%' OR " \
      "ltrim(content_type, char(9, 10, 11, 12, 13, 32)) LIKE 'application/connect+%')) OR " \
      "(request_content_type IS NOT NULL AND (ltrim(request_content_type, char(9, 10, 11, 12, 13, 32)) LIKE 'application/grpc%' OR " \
      "ltrim(request_content_type, char(9, 10, 11, 12, 13, 32)) LIKE 'application/connect+%'))))")
    Gori::QL.parse("proto:sse").sql.should eq(
      "((content_type IS NOT NULL AND " \
      "lower(trim(substr(content_type, 1, instr(content_type || ';', ';') - 1), char(9, 10, 11, 12, 13, 32))) = 'text/event-stream'))")
    Gori::QL.parse("proto:ws").args.should be_empty
  end

  it "compiles proto:http as a NULL-safe negation (pending/typeless flows count as http)" do
    Gori::QL.parse("proto:http").sql.should eq(
      "(NOT ((status IS NOT NULL AND status = 101) OR " \
      "(status IS NOT NULL AND +status >= 200 AND +status < 300 AND " \
      "connect_protocol IS NOT NULL AND lower(connect_protocol) = 'websocket')) " \
      "AND NOT ((content_type IS NOT NULL AND (ltrim(content_type, char(9, 10, 11, 12, 13, 32)) LIKE 'application/grpc%' OR " \
      "ltrim(content_type, char(9, 10, 11, 12, 13, 32)) LIKE 'application/connect+%')) OR " \
      "(request_content_type IS NOT NULL AND (ltrim(request_content_type, char(9, 10, 11, 12, 13, 32)) LIKE 'application/grpc%' OR " \
      "ltrim(request_content_type, char(9, 10, 11, 12, 13, 32)) LIKE 'application/connect+%'))) " \
      "AND NOT (content_type IS NOT NULL AND " \
      "lower(trim(substr(content_type, 1, instr(content_type || ';', ';') - 1), char(9, 10, 11, 12, 13, 32))) = 'text/event-stream'))")
  end

  it "drops an unknown proto: value (match-all EMPTY, not everything)" do
    # Mirrors a bad status: — a typo like proto:htttp must not silently match all flows.
    Gori::QL.parse("proto:htttp").sql.should eq("1")
  end

  # The History PROTO column prints WSS/GRPCS/SSES/HTTPS, so those spellings have to be
  # typeable here — and they have to MEAN the transport they name. An alias that quietly
  # returned the cleartext rows too would drop exactly the signal the column was changed to
  # keep, on the query an operator writes BECAUSE they saw it in the column.
  it "compiles the transport spellings the PROTO column prints as protocol AND scheme" do
    Gori::QL.parse("proto:wss").sql.should eq(
      "((((status IS NOT NULL AND status = 101) OR " \
      "(status IS NOT NULL AND +status >= 200 AND +status < 300 AND " \
      "connect_protocol IS NOT NULL AND lower(connect_protocol) = 'websocket'))) " \
      "AND scheme = 'https')")
    Gori::QL.parse("proto:grpcs").sql.should eq(
      "((((content_type IS NOT NULL AND (ltrim(content_type, char(9, 10, 11, 12, 13, 32)) LIKE 'application/grpc%' OR " \
      "ltrim(content_type, char(9, 10, 11, 12, 13, 32)) LIKE 'application/connect+%')) OR " \
      "(request_content_type IS NOT NULL AND (ltrim(request_content_type, char(9, 10, 11, 12, 13, 32)) LIKE 'application/grpc%' OR " \
      "ltrim(request_content_type, char(9, 10, 11, 12, 13, 32)) LIKE 'application/connect+%')))) " \
      "AND scheme = 'https')")
    Gori::QL.parse("proto:sses").sql.should eq(
      "(((content_type IS NOT NULL AND " \
      "lower(trim(substr(content_type, 1, instr(content_type || ';', ';') - 1), char(9, 10, 11, 12, 13, 32))) = 'text/event-stream')) " \
      "AND scheme = 'https')")
    Gori::QL.parse("proto:wss").args.should be_empty
  end
end

describe "Gori::Store#search (QL)" do
  it "filters flows by a compiled query" do
    with_store do |store|
      capture(store, "acme.test", "GET", "/", 200)
      capture(store, "acme.test", "POST", "/login", 500)
      capture(store, "other.test", "GET", "/", 200)

      by_host = store.search(Gori::QL.parse("host:acme"), 50)
      by_host.map(&.host).uniq.should eq(["acme.test"])

      errs = store.search(Gori::QL.parse("status:>=500"), 50)
      errs.map(&.status).should eq([500])

      post_login = store.search(Gori::QL.parse("method:post path:/login"), 50)
      post_login.size.should eq(1)
      post_login.first.target.should eq("/login")

      # flag: is not a real field (no flow-flag store): it free-texts the whole token,
      # which matches none of these flows' method/host/target.
      none = store.search(Gori::QL.parse("flag:reflected"), 50)
      none.should be_empty
    end
  end

  it "url~ recognizes an ABSOLUTE-FORM target of any scheme case without doubling scheme://host" do
    with_store do |store|
      # Origin-form (the common case: HTTPS/CONNECT) and absolute-form (plain-HTTP
      # forward-proxy wire shape) captures of the same logical endpoint, plus an
      # upper-cased-scheme absolute-form capture (RFC 3986 §3.1: schemes are
      # case-insensitive).
      capture(store, "acme.test", "GET", "/dashboard")
      capture(store, "acme.test", "GET", "http://acme.test/dashboard")
      capture(store, "acme.test", "GET", "HTTP://acme.test/dashboard")

      # Origin-form: scheme://host gets prefixed onto the bare target.
      store.search(Gori::QL.parse("url~^http://acme\\.test/dashboard$"), 50)
        .map(&.target).should contain("/dashboard")
      # Absolute-form (lowercase scheme): target already IS the URL, used verbatim.
      store.search(Gori::QL.parse("url~^http://acme\\.test/dashboard$"), 50)
        .map(&.target).should contain("http://acme.test/dashboard")
      # Absolute-form (uppercase scheme) must ALSO be recognized and left verbatim — a
      # case-sensitive absolute-form check would instead double it into
      # "http://acme.testHTTP://acme.test/dashboard", which this anchored,
      # case-sensitive regex (matching only the un-doubled exact string) would never match.
      store.search(Gori::QL.parse("url~^HTTP://acme\\.test/dashboard$"), 50)
        .map(&.target).should contain("HTTP://acme.test/dashboard")
    end
  end

  it "filters by proto: over real captured flows (ws/grpc/sse/http, NULL-safe)" do
    with_store do |store|
      # WebSocket handshake (101, no content type).
      ws = capture(store, "acme.test", "GET", "/socket", 101)
      # gRPC + SSE distinguished only by Content-Type on a 200.
      grpc = capture(store, "acme.test", "POST", "/rpc")
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: grpc, status: 200, content_type: "application/grpc+proto",
        head: "HTTP/1.1 200 OK\r\nContent-Type: application/grpc+proto\r\n\r\n".to_slice))
      sse = capture(store, "acme.test", "GET", "/events")
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: sse, status: 200, content_type: "text/event-stream; charset=utf-8",
        head: "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\r\n".to_slice))
      prefix = capture(store, "acme.test", "GET", "/events-prefix")
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: prefix, status: 200, content_type: "text/event-streaming",
        head: "HTTP/1.1 200 OK\r\nContent-Type: text/event-streaming\r\n\r\n".to_slice))
      # A tab around the type is whitespace to `MediaType.essence` / `Proto.grpc?`, so it is
      # here too — SQLite's bare trim() strips spaces only.
      sse_tab = capture(store, "acme.test", "GET", "/events-tab")
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: sse_tab, status: 200, content_type: "text/event-stream\t; charset=utf-8",
        head: "HTTP/1.1 200 OK\r\n\r\n".to_slice))
      grpc_tab = capture(store, "acme.test", "POST", "/rpc-tab")
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: grpc_tab, status: 200, content_type: "\tapplication/grpc",
        head: "HTTP/1.1 200 OK\r\n\r\n".to_slice))
      # A Connect stream is in the gRPC family (#1632).
      connect = capture(store, "acme.test", "POST", "/connect-stream")
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: connect, status: 200, content_type: "application/connect+proto",
        head: "HTTP/1.1 200 OK\r\n\r\n".to_slice))
      # Plain HTTP (typed) and a still-pending flow (NULL status + NULL content_type).
      html = capture(store, "acme.test", "GET", "/", 200)
      pending = capture(store, "acme.test", "GET", "/pending")

      def_ids = ->(q : String) { store.search(Gori::QL.parse(q), 50).map(&.id).sort }
      def_ids.call("proto:ws").should eq([ws])
      def_ids.call("proto:grpc").should eq([grpc, grpc_tab, connect])
      def_ids.call("proto:sse").should eq([sse, sse_tab])
      Gori::Sse.sse?("text/event-stream\t; charset=utf-8").should be_true
      Gori::Proto.grpc?("\tapplication/grpc").should be_true
      # http = everything that is NOT ws/grpc/sse — including the NULL-column pending flow.
      def_ids.call("proto:http").should eq([html, pending, prefix].sort)
      # Negation is NULL-safe too: -proto:grpc keeps the pending (NULL content_type) flow.
      def_ids.call("-proto:grpc").includes?(pending).should be_true
    end
  end

  # #825: the HTTP version is orthogonal to the application protocol, so it is a second
  # vocabulary on the same field and the two compose.
  it "filters by HTTP version on proto:, alone and beside an application protocol" do
    with_store do |store|
      flow = ->(version : String, target : String, type : String?) do
        id = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "https", host: "acme.test", port: 443,
          method: "GET", target: target, http_version: version,
          head: "GET #{target} #{version}\r\nhost: acme.test\r\n\r\n".to_slice,
          source: Gori::FlowSource::Kind::Proxy))
        store.update_response(Gori::Store::CapturedResponse.new(flow_id: id, status: 200,
          content_type: type, head: "#{version} 200\r\n\r\n".to_slice))
        id
      end
      h1 = flow.call("HTTP/1.1", "/one", "text/html")
      odd = flow.call("HTTP/1.0", "/old", "text/html")
      h2 = flow.call("HTTP/2", "/two", "text/html")
      h3 = flow.call("HTTP/3", "/three", "text/html")
      h3_grpc = flow.call("HTTP/3", "/rpc", "application/grpc")

      ids = ->(q : String) { store.search(Gori::QL.parse(q), 50).map(&.id).sort! }
      ids.call("proto:h3").should eq([h3, h3_grpc])
      ids.call("proto:http3").should eq([h3, h3_grpc]) # alias
      ids.call("proto:H3").should eq([h3, h3_grpc])    # values fold case, as the others do
      ids.call("proto:h2").should eq([h2])
      ids.call("proto:h1").should eq([h1, odd]) # everything that is neither
      ids.call("proto:h3 proto:grpc").should eq([h3_grpc])
      ids.call("-proto:h3").should eq([h1, odd, h2])
      ids.call("proto:h2 OR proto:h3").should eq([h2, h3, h3_grpc])
    end
  end

  it "compiles a version term with no arguments and offers it in the value pool" do
    Gori::QL.parse("proto:h3").sql.should eq("(http_version = 'HTTP/3')")
    Gori::QL.parse("proto:h3").args.should be_empty
    Gori::QL.parse("proto:h1").sql.should eq("(http_version NOT IN ('HTTP/2', 'HTTP/3'))")
    Gori::QL::PROTO_VALUES.last(3).should eq(%w[h1 h2 h3])
    # `h` + Tab still lands on `http`, the value typed far more often.
    Gori::QL::PROTO_VALUES.find(&.starts_with?("h")).should eq("http")
    Gori::QL.reject_empty_reason("proto:h4").not_nil!.should contain("h1, h2, h3")
  end

  # H3-F3's other half, over real rows: the same protocol on the two transports, listed
  # together the way an operator triages them. `proto:ws` still means "a WebSocket"; the
  # spelling the PROTO column shows for each row selects that row and only that row.
  it "separates ws:// from wss:// on proto:, the way the PROTO column now spells them" do
    with_store do |store|
      cleartext = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "http", host: "acme.test", port: 80,
        method: "GET", target: "/chat", http_version: "HTTP/1.1",
        head: "GET /chat HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice, source: Gori::FlowSource::Kind::Proxy))
      store.update_response(Gori::Store::CapturedResponse.new(flow_id: cleartext, status: 101,
        head: "HTTP/1.1 101 Switching Protocols\r\n\r\n".to_slice))
      tls = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 2_i64, scheme: "https", host: "acme.test", port: 443,
        method: "GET", target: "/chat", http_version: "HTTP/1.1",
        head: "GET /chat HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice, source: Gori::FlowSource::Kind::Proxy))
      store.update_response(Gori::Store::CapturedResponse.new(flow_id: tls, status: 101,
        head: "HTTP/1.1 101 Switching Protocols\r\n\r\n".to_slice))

      ids = ->(q : String) { store.search(Gori::QL.parse(q), 50).map(&.id).sort }
      ids.call("proto:ws").should eq([cleartext, tls].sort)
      ids.call("proto:wss").should eq([tls])
      # ... and the composed form an operator could always write means the same thing.
      ids.call("proto:ws scheme:https").should eq([tls])
      ids.call("proto:ws scheme:http").should eq([cleartext])
    end
  end

  it "searches request and response bodies (body:)" do
    with_store do |store|
      req_match = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "http", host: "acme.test", port: 80,
        method: "POST", target: "/login", http_version: "HTTP/1.1",
        head: "POST /login HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice,
        body: "username=admin&csrf=SeCrEtToken".to_slice, source: Gori::FlowSource::Kind::Proxy))

      resp_match = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 2_i64, scheme: "http", host: "acme.test", port: 80,
        method: "GET", target: "/", http_version: "HTTP/1.1",
        head: "GET / HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: resp_match, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice,
        body: "<input name=secrettoken value=1>".to_slice))

      store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 3_i64, scheme: "http", host: "acme.test", port: 80,
        method: "GET", target: "/about", http_version: "HTTP/1.1",
        head: "GET /about HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice,
        body: "nothing here".to_slice, source: Gori::FlowSource::Kind::Proxy))

      hits = store.search(Gori::QL.parse("body:secrettoken"), 50).map(&.id).sort
      hits.should eq([req_match, resp_match].sort) # case-insensitive, req + resp

      # substring match (not just prefix): body:token finds it INSIDE "secrettoken"
      store.search(Gori::QL.parse("body:token"), 50).map(&.id).sort.should eq([req_match, resp_match].sort)
      # and a leading fragment still works too
      store.search(Gori::QL.parse("body:secret"), 50).map(&.id).sort.should eq([req_match, resp_match].sort)

      # negation must KEEP bodyless flows (NULL-safe), not drop them
      neg = store.search(Gori::QL.parse("-body:secrettoken"), 50).map(&.id)
      neg.should_not contain(req_match)
      neg.should_not contain(resp_match)
      neg.size.should eq(1) # the "/about" flow (body "nothing here") survives
    end
  end

  # `header:`/`body:` search BOTH sides; `req.`/`resp.` picks one. The search index has one
  # signature per flow, not per side, so these pin that the read behind it is what scopes.
  it "scopes header:/body: to one side with a req./resp. prefix" do
    with_store do |store|
      req_side = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "http", host: "acme.test", port: 80,
        method: "POST", target: "/login", http_version: "HTTP/1.1",
        head: "POST /login HTTP/1.1\r\nHost: acme.test\r\nX-Only-Req: 1\r\n\r\n".to_slice,
        body: "csrf=secrettoken".to_slice, source: Gori::FlowSource::Kind::Proxy))

      resp_side = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 2_i64, scheme: "http", host: "acme.test", port: 80,
        method: "GET", target: "/", http_version: "HTTP/1.1",
        head: "GET / HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: resp_side, status: 200,
        head: "HTTP/1.1 200 OK\r\nSet-Cookie: sid=1\r\n\r\n".to_slice,
        body: "<input value=secrettoken>".to_slice))

      quiet = capture(store, "acme.test", "GET", "/about", 200) # no body either side

      ids = ->(q : String) { store.search(Gori::QL.parse(q), 50).map(&.id).sort }

      # the two-sided spelling still finds both — the prefix ADDS a way to ask, it does not
      # change what the old one answers
      ids.call("body:secrettoken").should eq([req_side, resp_side].sort)

      ids.call("req.body:secrettoken").should eq([req_side])
      ids.call("resp.body:secrettoken").should eq([resp_side])
      ids.call("res.body:secrettoken").should eq([resp_side]) # `res.` is a synonym of `resp.`

      # a short needle scans the stored bytes instead of the index — same scoping
      ids.call("req.body:se").should eq([req_side])
      ids.call("resp.body:se").should eq([resp_side])

      # regex (`~`) scopes too, and reaches bytes the index does not
      ids.call("req.body~secret[a-z]+").should eq([req_side])
      ids.call("resp.body~secret[a-z]+").should eq([resp_side])

      # heads: `X-Only-Req` is on the request, `Set-Cookie` on the response
      ids.call("req.header:x-only-req").should eq([req_side])
      ids.call("resp.header:x-only-req").should be_empty
      ids.call("resp.header:set-cookie").should eq([resp_side])
      ids.call("req.header:set-cookie").should be_empty
      ids.call("resp.header~(?i)set-cookie").should eq([resp_side])

      # NEGATION keeps the other side AND the flow with nothing on either — the NULL-safety the
      # two-sided spelling already had must survive the column filter (an unguarded scoped clause
      # would answer NULL for a response-less flow and SQLite would exclude it).
      neg = ids.call("-resp.body:secrettoken")
      neg.should contain(req_side)
      neg.should contain(quiet)
      neg.should_not contain(resp_side)

      neg_head = ids.call("-resp.header:set-cookie")
      neg_head.should contain(req_side) # response-less: kept, not dropped
      neg_head.should contain(quiet)
      neg_head.should_not contain(resp_side)

      # and it composes with the grammar exactly like any other term
      ids.call("NOT (req.body:secrettoken OR resp.body:secrettoken)").should eq([quiet])
    end
  end

  # --- scope: (#754) -------------------------------------------------------------------------
  # The field QL cannot answer on its own: the rules are the PROJECT's, so a surface has to hand
  # the predicate in (`QL::ScopeLens`). Every property below is one an operator would be misled
  # by if it silently went the other way.
  describe "scope:" do
    it "compiles scope:in to the lens predicate and scope:out to its negation" do
      lens = Gori::QL::ScopeLens.new(Gori::QL::Filter.new("(host = ?)", ["acme.test"] of DB::Any))
      Gori::QL.parse("scope:in", scope: lens).sql.should eq("((host = ?))")
      Gori::QL.parse("scope:in", scope: lens).args.should eq(["acme.test"])
      Gori::QL.parse("scope:out", scope: lens).sql.should eq("(NOT ((host = ?)))")
      Gori::QL.parse("scope:out", scope: lens).args.should eq(["acme.test"])
      # `-scope:in` and `scope:out` are the same question spelled two ways — WITH a lens.
      Gori::QL.parse("-scope:in", scope: lens).sql.should eq(Gori::QL.parse("scope:out", scope: lens).sql)
    end

    # The lens contributes its OWN bound values, in the middle of the query's. `tree_sql`
    # appends args depth-first to match the `?` order it emits; a scope term is the first term
    # to carry more than one, so this is where that discipline is worth pinning.
    it "keeps the lens's args in placeholder order among the other terms'" do
      lens = Gori::QL::ScopeLens.new(
        Gori::QL::Filter.new("(host = ? OR host = ?)", ["a.test", "b.test"] of DB::Any))
      f = Gori::QL.parse("method:POST scope:in status:404", scope: lens)
      f.args.should eq(["POST", "a.test", "b.test", 404])
    end

    # Nothing is in scope, so the question has no answer. NOT the complement: `NOT (0)` is every
    # flow, and `history delete -q scope:out --yes` would then empty an unconfigured project past
    # every guard there is (`reject_empty?` compares the SQL against `1`, not `NOT (0)`).
    it "matches NOTHING — both spellings — when the project has no scope rules" do
      unconf = Gori::QL::ScopeLens.new(nil)
      Gori::QL.parse("scope:in", scope: unconf).sql.should eq("(0)")
      Gori::QL.parse("scope:out", scope: unconf).sql.should eq("(0)")
      # …and the term is APPLIED, not dropped: it compiled to a real clause, so nothing here is
      # broader than what was asked and `strict:` has nothing to refuse.
      a = Gori::QL.analyze("scope:in", scope: unconf)
      a.applied.should eq(["scope:in"])
      a.clean?.should be_true
    end

    # No lens at all is a different answer from an unconfigured one: this surface cannot answer
    # the field, so the term is DROPPED — and every existing diagnostic then names it, which is
    # the loud direction. (`side_prefixed?` above takes the same road for the same reason.)
    it "DROPS the term, reported, on a surface that threads no lens" do
      %w[scope:in scope:out].each do |q|
        a = Gori::QL.analyze(q)
        a.ignored.should eq([q]), "#{q} should be reported as dropped with no lens"
        a.applied.should be_empty
        a.clean?.should be_false
        Gori::QL.reject_empty?(q, Gori::QL.parse(q)).should be_true # never match-all
      end
    end

    # A value the field does not take is dropped rather than guessed — `proto:zzz`'s rule. Under
    # a lens, so the drop is about the VALUE and not about the missing predicate.
    it "drops a value that is not in/out" do
      lens = Gori::QL::ScopeLens.new(Gori::QL::Filter.new("(1)", [] of DB::Any))
      %w[scope:true scope:yes scope:].each do |q|
        Gori::QL.analyze(q, scope: lens).applied.should be_empty, "#{q} should not compile"
      end
      Gori::QL.analyze("scope:IN", scope: lens).applied.should eq(["scope:IN"]) # case-folded
    end

    it "is offered, known, and answers uses_scope? through the compilers' own tokenizer" do
      Gori::QL::FIELDS.should contain("scope")
      Gori::QL.known_field?("scope").should be_true
      Gori::QL.uses_scope?("host:a scope:out").should be_true
      Gori::QL.uses_scope?("-scope:in").should be_true
      Gori::QL.uses_scope?("host:acme").should be_false
      # `scope` is not a REGEX field, so `scope~in` is DROPPED (the road `size~1` takes,
      # reported under `ignored`) and names no scope predicate — every surface that WARNS about
      # a scope term must not speak about this one, or it warns about a term that is not there.
      Gori::QL.uses_scope?("scope~in").should be_false
      Gori::QL.parse("scope~in", scope: Gori::QL::ScopeLens.new(nil)).should eq(Gori::QL::EMPTY)
      Gori::QL.analyze("scope~in", scope: Gori::QL::ScopeLens.new(nil)).ignored.should eq(["scope~in"])
      # Quoting is NOT an escape: the grammar strips quotes before the field/value split, so
      # `"scope:in"` is still a scope term — the same reading `host:"x"` gets, and the reason
      # `field_shaped?` says a KNOWN field is a field use whatever its value holds.
      Gori::QL.uses_scope?(%q("scope:in")).should be_true
    end

    # The claim the whole design rests on: `scope:in` IS the `--in-scope` predicate, not a
    # respelling of it. Run against a real store, both ways, and compared row for row.
    it "selects exactly what Scope#filter(force: true) selects" do
      with_store do |store|
        scope = Gori::Scope.load(store)
        scope.add("include", "host", "acme.test")
        scope.add("exclude", "host", "cdn.acme.test")
        capture(store, "acme.test", "GET", "/x")
        capture(store, "cdn.acme.test", "GET", "/y")
        capture(store, "other.test", "GET", "/z")

        lens = scope.ql_lens
        by_term = store.search(Gori::QL.parse("scope:in", scope: lens), 50).map(&.host).sort
        by_flag = store.search(scope.filter(force: true), 50).map(&.host).sort
        by_term.should eq(by_flag)
        by_term.should eq(["acme.test"])

        out = store.search(Gori::QL.parse("scope:out", scope: lens), 50).map(&.host).sort
        out.should eq(["cdn.acme.test", "other.test"])
        # …and it composes: the term is a clause, not a lens the caller ANDs on.
        store.search(Gori::QL.parse("scope:out host:cdn", scope: lens), 50)
          .map(&.host).should eq(["cdn.acme.test"])
        store.search(Gori::QL.parse("NOT (scope:in OR host:other)", scope: lens), 50)
          .map(&.host).should eq(["cdn.acme.test"])
      end
    end
  end

  it "accepts req./resp. size synonyms and reports namespaced fields as known" do
    Gori::QL.parse("req.size:>100").sql.should eq(Gori::QL.parse("reqsize:>100").sql)
    Gori::QL.parse("resp.size:>100").sql.should eq(Gori::QL.parse("respsize:>100").sql)
    Gori::QL.parse("res.size:>100").sql.should eq(Gori::QL.parse("respsize:>100").sql)

    # `FIELDS` is the pool a surface OFFERS; `known_field?` is what it ACCEPTS. A validating
    # surface (Colormarker's unknown-field refusal) must read the wider one or it rejects a
    # spelling QL compiles.
    Gori::QL.known_field?("resp.body").should be_true
    Gori::QL.known_field?("res.body").should be_true
    Gori::QL.known_field?("req.size").should be_true
    Gori::QL.known_field?("resp.host").should be_false # single-sided field takes no prefix
    Gori::QL::FIELDS.should contain("resp.body")
    Gori::QL::FIELDS.should_not contain("res.body") # accepted, deliberately not offered

    # an invalid regex under an ALIAS is still reported — diagnosis canonicalises the way
    # compilation does, or `res.body~[bad` would compile to the never-match clause unflagged
    Gori::QL.invalid_regex_terms("res.body~[bad").should eq(["res.body~[bad"])
  end

  # A field only one side has can mean nothing else under that side's prefix, spelled either way.
  it "reads a one-sided field under its own side's prefix, and request./response. as req./resp." do
    {"resp.status:404"          => "status:404",
     "response.status:>=500"    => "status:>=500",
     "request.method:POST"      => "method:POST",
     "req.host~^api"            => "host~^api",
     "response.header:x"        => "resp.header:x",
     "request.body:x"           => "req.body:x",
     "response.size:>10"        => "respsize:>10",
     "-response.status:200 a:b" => "-status:200 a:b",
    }.each do |alias_q, plain|
      Gori::QL.parse(alias_q).should eq(Gori::QL.parse(plain)), alias_q
      Gori::QL.analyze(alias_q).ignored.should be_empty
    end
    Gori::QL::FIELDS.should_not contain("resp.status") # accepted, not offered
    Gori::QL.substring_terms("req.host:a.test").should eq([{"req.host:a.test", %q(host~(?i)^a\.test$)}])
  end

  # Advertising a namespace invites guesses at the rest of it. `resp.code:` is not a typo the
  # way `hsot:` is — it is someone applying the rule the hint row and Help page just taught them.
  it "REPORTS a side prefix on a field that side lacks, instead of free-texting it to zero" do
    %w[req.status:200 resp.code:200 response.method:POST res.host:acme request.code:2].each do |q|
      a = Gori::QL.analyze(q)
      a.ignored.should eq([q]), "#{q} should be reported as dropped"
      a.applied.should be_empty
      a.clean?.should be_false # so `strict:` refuses it and ql_explain names it
      # ...and a query that was ONLY this must not fall through to match-all.
      Gori::QL.reject_empty?(q, Gori::QL.parse(q)).should be_true
    end

    # The `~` spelling takes the same path — diagnosis and compilation cannot disagree.
    Gori::QL.analyze("resp.status~2..").ignored.should eq(["resp.status~2.."])

    # An ordinary unknown field is UNCHANGED: it still free-texts the whole token, which makes a
    # typo self-evident (it matches nothing real) and is behaviour other surfaces rely on.
    Gori::QL.analyze("hsot:acme").applied.should eq(["hsot:acme"])
    Gori::QL.analyze("time:12:00").applied.should eq(["time:12:00"])
    # A bare word that merely STARTS with a prefix is free text, not a field at all.
    Gori::QL.analyze("respond").applied.should eq(["respond"])
  end

  # `field_shaped?` decides which unknown `name:value` tokens the CLI and MCP REFUSE as a typo'd
  # field and which they search as text; the free-text compilation is the same either way.
  describe ".field_shaped?" do
    it "reads host:port for a dotless host as an authority, not a field" do
      # The commonest paste after a URL: a dev server's address. `localhost:8080` was refused as
      # ``unknown query field `localhost:` `` — the dot rule that lets `acme.test:8443` through
      # cannot see a host with no dot in it.
      Gori::QL.field_shaped?("localhost", "8080").should be_false
      Gori::QL.field_shaped?("api", "3000").should be_false
      Gori::QL.field_shaped?("acme.test", "8443").should be_false
      # A host may start like a side prefix; a field has at most one dot.
      Gori::QL.field_shaped?("request.acme.test", "8443").should be_false
      Gori::QL.parse("request.acme.test:8443").sql.should eq(Gori::QL.parse("other.acme.test:8443").sql)
      Gori::QL.field_shaped?("request.statsu", "500").should be_true
      Gori::QL.field_shaped?("request.acme.test", "x").should be_true
      Gori::QL.fields_used("localhost:8080").should be_empty
    end

    it "still refuses a numeric field typed short of its name, with the suggestion attached" do
      # A port-shaped value is not an escape for a typo a real field is CLOSE to.
      Gori::QL.field_shaped?("stauts", "500").should be_true
      Gori::QL.field_shaped?("sizee", "100").should be_true
      Gori::QL.suggest_field("stauts").should eq("status")
      # ...and a non-numeric value under an unknown name stays field-shaped whatever the name.
      Gori::QL.field_shaped?("localhost", "x").should be_true
      Gori::QL.field_shaped?("hsot", "acme").should be_true
    end

    it "treats a KNOWN field as a field use whatever its value holds" do
      Gori::QL.field_shaped?("status", "500").should be_true
      Gori::QL.field_shaped?("dur", "5").should be_true
    end

    it "treats id:N / flow:N / flow_id:N as field-shaped, keeping api:3000 as host:port" do
      Gori::QL.field_shaped?("id", "1").should be_true
      Gori::QL.field_shaped?("flow", "1").should be_true
      Gori::QL.field_shaped?("flow_id", "1").should be_true
      Gori::QL.field_shaped?("api", "3000").should be_false
      Gori::QL.fields_used("id:1").map(&.name).should eq(["id"])
      Gori::QL.fields_used("flow:42").map(&.name).should eq(["flow"])
      Gori::QL.fields_used("flow_id:100").map(&.name).should eq(["flow_id"])
    end

    # The SHAPE question is asked without the operator, and that division is load-bearing:
    # `status~404` names a field QL has under `:` and not under `~`, so the term is DROPPED and
    # the bar owes it the muted colour. Asking the shape question with the operator made the
    # name unknown, the value port-shaped, the suggester silent (the name IS known) — and the
    # whole token came back as plain text that would be searched.
    it "keeps a known name under the wrong operator field-shaped" do
      %w[status size dur respsize].each do |f|
        Gori::QL::FIELD_SHAPED.call(f, '~', "404").should be_true, f
      end
    end

    # `FIELD_SHAPED` is the same predicate in the shape the span highlighter takes, and its
    # whole job is to keep the BAR and the REFUSALS reading one query the same way: whatever
    # `fields_used` reports as naming a field is what the bar may paint as one.
    it "agrees with fields_used about which tokens name a field at all" do
      {
        "host:api"           => true,
        "hsot:api"           => true,
        "resp.body:x"        => true,
        "http://acme.test/x" => false,
        "acme.test:8443"     => false,
        "localhost:8080"     => false,
        "12:34"              => false,
      }.each do |token, names_a_field|
        name, _, value = token.partition(':')
        Gori::QL::FIELD_SHAPED.call(name, ':', value).should eq(names_a_field), token
        Gori::QL.fields_used(token).empty?.should eq(!names_a_field), token
      end
    end
  end

  # A substring field folds BOTH sides — needle and haystack — and folding is only a fold if it
  # covers the whole alphabet. SQLite's own LIKE fold is ASCII-only, so `target LIKE
  # '%überweisung%'` left the haystack's `Ü` uppercase and answered nothing; a non-ASCII needle
  # takes `gori_ci_contains` (Crystal's `downcase.includes?` as a UDF) instead.
  it "folds a non-ASCII needle on both sides for path:, url: and free text" do
    with_store do |store|
      id = capture(store, "acme.test", "GET", "/Überweisung")
      other = capture(store, "acme.test", "GET", "/other")

      store.search(Gori::QL.parse("path:Überweisung"), 50).map(&.id).should eq([id])
      store.search(Gori::QL.parse("path:überweisung"), 50).map(&.id).should eq([id])
      store.search(Gori::QL.parse("url:Überweisung"), 50).map(&.id).should eq([id])
      store.search(Gori::QL.parse("Überweisung"), 50).map(&.id).should eq([id])

      # Polarity: the UDF answers 0 (not NULL) for a non-match, so negation still keeps
      # exactly the other row rather than the three-valued-logic drop `NOT (NULL)` would give.
      store.search(Gori::QL.parse("-path:Überweisung"), 50).map(&.id).should eq([other])
    end
  end

  it "folds a non-ASCII needle for host: and free text too" do
    with_store do |store|
      id = capture(store, "Über.test", "GET", "/x")
      capture(store, "acme.test", "GET", "/x")

      store.search(Gori::QL.parse("host:Über"), 50).map(&.id).should eq([id])
      store.search(Gori::QL.parse("host:über"), 50).map(&.id).should eq([id])
      store.search(Gori::QL.parse("über.test"), 50).map(&.id).should eq([id])
    end
  end

  # The ASCII needle keeps the native `col LIKE ?` path, so the LIKE-metacharacter
  # escaping that path depends on must still hold over real rows, not just in the compiled SQL.
  it "still treats a literal % / _ in the needle literally" do
    with_store do |store|
      pct = capture(store, "acme.test", "GET", "/a%b")
      capture(store, "acme.test", "GET", "/axb")

      store.search(Gori::QL.parse("path:a%b"), 50).map(&.id).should eq([pct])
      store.search(Gori::QL.parse("path:a_b"), 50).map(&.id).should be_empty
    end
  end

  # Two implementations of one predicate: the SQL one here and `InterceptFilter`'s in-memory one.
  # A fold that only one of them performs black-holes a rule that the other's UI says matches.
  it "agrees with the in-memory implementation of the same predicate" do
    subject = Gori::InterceptFilter::Subject.new(
      method: "GET", host: "acme.test", target: "/Überweisung", scheme: "http")
    Gori::InterceptFilter.new("path:Überweisung").matches?(subject).should be_true

    with_store do |store|
      id = capture(store, "acme.test", "GET", "/Überweisung")
      store.search(Gori::QL.parse("path:Überweisung"), 50).map(&.id).should eq([id])
    end
  end

  # The pin that makes "a field is added when its explanation is added" true rather than a wish.
  # Every hint string that used to be written by hand beside a widget is generated from these two
  # now, so a field with no entry would render as a blank description column somewhere.
  describe "FIELD_HELP / SYNTAX_HELP" do
    it "explains every field the completion pool offers, and nothing it does not" do
      Gori::QL::FIELDS.each do |f|
        Gori::QL::FIELD_HELP[f]?.should_not be_nil, "FIELD_HELP is missing `#{f}:`"
      end
      (Gori::QL::FIELD_HELP.keys - Gori::QL::FIELDS).should be_empty
    end

    it "resolves help through an alias, so an accepted spelling is never undocumented" do
      Gori::QL.field_help("res.body").should eq(Gori::QL::FIELD_HELP["resp.body"])
      Gori::QL.field_help("req.size").should eq(Gori::QL::FIELD_HELP["reqsize"])
      Gori::QL.field_help("nope").should be_nil
    end

    it "keeps every line inside the one terminal column it renders in" do
      Gori::QL::FIELD_HELP.each { |name, help| help.size.should be <= 46, "#{name}: too long" }
      Gori::QL::SYNTAX_HELP.each { |(ex, why)| (ex.size + why.size).should be <= 78 }
    end

    it "documents the operators a field-name pool can never show" do
      why = Gori::QL::SYNTAX_HELP.map { |(ex, _)| ex }.join(" ")
      why.should contain("-")   # negation
      why.should contain("OR")  # boolean
      why.should contain("NOT") # group negation
      why.should contain("~")   # regex
      why.should contain("resp.")
    end
  end

  it "matches bodies, hosts and headers by regex (~), case-sensitively" do
    with_store do |store|
      secret = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "http", host: "api.acme.test", port: 80,
        method: "POST", target: "/login", http_version: "HTTP/1.1",
        head: "POST /login HTTP/1.1\r\nHost: api.acme.test\r\n\r\n".to_slice,
        body: "username=admin&csrf=SeCrEtToken".to_slice, source: Gori::FlowSource::Kind::Proxy))
      plain = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 2_i64, scheme: "http", host: "cdn.other.test", port: 80,
        method: "GET", target: "/", http_version: "HTTP/1.1",
        head: "GET / HTTP/1.1\r\nHost: cdn.other.test\r\n\r\n".to_slice,
        body: "nothing here".to_slice, source: Gori::FlowSource::Kind::Proxy))

      # body regex is case-sensitive; an inline (?i) opts into case-insensitivity
      store.search(Gori::QL.parse("body~SeCrEt[A-Za-z]+"), 50).map(&.id).should eq([secret])
      store.search(Gori::QL.parse("body~secret[a-z]+"), 50).should be_empty
      store.search(Gori::QL.parse("body~(?i)secrettoken"), 50).map(&.id).should eq([secret])

      # host / header regex
      store.search(Gori::QL.parse("host~^api\\."), 50).map(&.id).should eq([secret])
      store.search(Gori::QL.parse("host~test$"), 50).map(&.id).sort.should eq([secret, plain].sort)
      store.search(Gori::QL.parse("header~Host:\\s"), 50).map(&.id).sort.should eq([secret, plain].sort)

      # an invalid regex matches nothing rather than raising the whole query
      store.search(Gori::QL.parse("body~["), 50).should be_empty

      # negation is NULL-safe: a bodyless flow is KEPT, the matching one dropped
      bodyless = capture(store, "no.body.test", "GET", "/", 200)
      neg = store.search(Gori::QL.parse("-body~SeCrEt"), 50).map(&.id)
      neg.should contain(bodyless)
      neg.should contain(plain)
      neg.should_not contain(secret)
    end
  end

  it "scans a binary / invalid-UTF-8 body with body~ past a NUL without crashing" do
    with_store do |store|
      # leading invalid-UTF-8 bytes + an embedded NUL with "ABC" AFTER it. The scan
      # must (1) not crash on the invalid UTF-8 (scrubbed) and (2) still see content
      # past the NUL — the haystack is read by its true byte length (value_bytes),
      # not the NUL-terminated value_text.
      bin = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "http", host: "bin.test", port: 80,
        method: "GET", target: "/img", http_version: "HTTP/1.1",
        head: "GET /img HTTP/1.1\r\nHost: bin.test\r\n\r\n".to_slice,
        body: Bytes[0xFF, 0xFE, 0x00, 0x41, 0x42, 0x43], source: Gori::FlowSource::Kind::Proxy)) # "ABC" sits after the NUL
      text = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 2_i64, scheme: "http", host: "txt.test", port: 80,
        method: "POST", target: "/", http_version: "HTTP/1.1",
        head: "POST / HTTP/1.1\r\nHost: txt.test\r\n\r\n".to_slice,
        body: "hello ABC world".to_slice, source: Gori::FlowSource::Kind::Proxy))

      # Both match now: the binary row's "ABC" after the NUL is no longer truncated.
      store.search(Gori::QL.parse("body~ABC"), 50).map(&.id).sort.should eq([bin, text].sort)
    end
  end

  it "filters by total size and duration; respsize:/dur: exclude pending rows" do
    with_store do |store|
      big = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "http", host: "acme.test", port: 80,
        method: "GET", target: "/big", http_version: "HTTP/1.1",
        head: "GET /big HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: big, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice,
        body: ("A" * 20_000).to_slice, ttfb_us: 700_000_i64, duration_us: 800_000_i64)) # 20KB, 800ms

      small = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 2_i64, scheme: "http", host: "acme.test", port: 80,
        method: "GET", target: "/small", http_version: "HTTP/1.1",
        head: "GET /small HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
      store.update_response(Gori::Store::CapturedResponse.new(
        flow_id: small, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice,
        body: "ok".to_slice, ttfb_us: 10_000_i64, duration_us: 50_000_i64)) # 2B, 50ms

      pending = capture(store, "acme.test", "GET", "/pending") # no response → NULL size/dur

      store.search(Gori::QL.parse("size:>10000"), 50).map(&.id).should eq([big]) # total ~20KB
      store.search(Gori::QL.parse("dur:>500"), 50).map(&.id).should eq([big])    # 500ms
      store.search(Gori::QL.parse("duration:>500ms"), 50).map(&.id).should eq([big])
      store.search(Gori::QL.parse("ttfb:>500ms"), 50).map(&.id).should eq([big])
      store.search(Gori::QL.parse("dur:<100"), 50).map(&.id).should eq([small]) # 100ms

      # size: spans the TOTAL (incl. the request), so a pending flow matches on its
      # request bytes — consistent with the displayed `size` column.
      store.search(Gori::QL.parse("size:>=0"), 50).map(&.id).should contain(pending)
      # respsize:/dur: target a response-only column that's NULL until the response
      # lands, so a pending flow never matches them.
      store.search(Gori::QL.parse("respsize:>=0"), 50).map(&.id).should_not contain(pending)
      store.search(Gori::QL.parse("dur:>=0"), 50).map(&.id).should_not contain(pending)
      store.search(Gori::QL.parse("-ttfb:>500ms"), 50).map(&.id).should eq([small])
    end
  end

  describe ".reject_empty?" do
    it "flags a non-blank query that compiles to EMPTY" do
      Gori::QL.reject_empty?("status:>=foo", Gori::QL.parse("status:>=foo")).should be_true
    end

    it "allows a blank query (caller handles separately)" do
      Gori::QL.reject_empty?("  ", Gori::QL::EMPTY).should be_false
    end

    it "allows a query with at least one valid term" do
      f = Gori::QL.parse("host:beta status:>=foo")
      Gori::QL.reject_empty?("host:beta status:>=foo", f).should be_false
    end
  end

  describe ".reject_empty_reason" do
    it "reports which term is wrong and why for an invalid status query with unclosed paren" do
      reason = Gori::QL.reject_empty_reason("status:>=abc AND (")
      reason.should_not be_nil
      reason.not_nil!.should contain("`status:>=abc`")
      reason.not_nil!.should contain("status expects a number or class (e.g. 200, 5xx)")
    end

    it "reports which term is wrong and why for other dropped field terms" do
      Gori::QL.reject_empty_reason("dur:>abc AND (").not_nil!.should contain("`dur:>abc`")
      Gori::QL.reject_empty_reason("dur:>abc AND (").not_nil!.should contain("duration expects a number or unit")
      Gori::QL.reject_empty_reason("size:>abc AND (").not_nil!.should contain("`size:>abc`")
      Gori::QL.reject_empty_reason("size:>abc AND (").not_nil!.should contain("size expects a number")
      Gori::QL.reject_empty_reason("proto:xyz").not_nil!.should contain("proto expects #{Gori::QL::PROTO_VALUES.join(", ")}")
      Gori::QL.reject_empty_reason("cache:xyz").not_nil!.should contain("cache expects #{Gori::QL::CACHE_VALUES.join(", ")}")
      Gori::QL.reject_empty_reason("status~5..").not_nil!.should contain("regex matching (`~`) not supported for `status`")
      Gori::QL.reject_empty_reason("resp.code:200").not_nil!.should contain("side prefix not supported on code")
      Gori::QL.reject_empty_reason("req.status:200").not_nil!.should contain("side prefix not supported on status")
      Gori::QL.reject_empty_reason("id:1").not_nil!.should contain("QL has no `id:` field")
    end

    it "asserts the src message names every FlowSource token" do
      reason = Gori::QL.dropped_term_reason("src:bad").not_nil!
      Gori::FlowSource::Kind.tokens.each do |token|
        reason.should contain(token)
      end
      reason.should contain("gori")
    end

    it "returns nil when there are no terms to diagnose" do
      Gori::QL.reject_empty_reason("AND (").should be_nil
    end
  end

  describe ".invalid_regex_terms" do
    it "flags a regex term whose pattern does not compile" do
      Gori::QL.invalid_regex_terms("host:h body~[bad").should eq(["body~[bad"])
    end

    it "keeps the leading '-' on a negated invalid regex term" do
      Gori::QL.invalid_regex_terms("-host~[bad").should eq(["-host~[bad"])
    end

    it "returns nothing for valid regexes and non-regex terms" do
      Gori::QL.invalid_regex_terms("host~^api\\. status:>=foo body:token").should be_empty
    end

    it "does not flag a '~' on a non-regex field (that free-texts the whole token)" do
      Gori::QL.invalid_regex_terms("foo~[bad").should be_empty
    end

    it "flags each bad term across OR groups" do
      Gori::QL.invalid_regex_terms("body~[a OR path~[b").should eq(["body~[a", "path~[b"])
    end

    it "reaches terms nested inside parentheses and NOT" do
      Gori::QL.invalid_regex_terms("(host:a OR body~[bad)").should eq(["body~[bad"])
      Gori::QL.invalid_regex_terms("NOT (path~[bad)").should eq(["path~[bad"])
    end
  end

  describe ".analyze" do
    it "reports terms as applied or silently ignored" do
      a = Gori::QL.analyze("host:beta status:>=foo")
      a.applied.should eq(["host:beta"])
      a.ignored.should eq(["status:>=foo"]) # a bad numeric is DROPPED, broadening the result
      a.clean?.should be_false
    end

    it "counts operators and grouping as structure, not as terms" do
      a = Gori::QL.analyze("(host:a AND host:b) OR NOT host:c")
      a.applied.should eq(["host:a", "host:b", "host:c"])
      a.ignored.should be_empty
      a.clean?.should be_true
    end

    it "echoes a term exactly as typed, quotes and all" do
      Gori::QL.analyze(%(-host:"my host")).applied.should eq([%(-host:"my host")])
    end
  end

  describe "dropped-term semantics under NOT/OR (R1-2)" do
    # A term the backend cannot compile is treated as if it were never typed
    # ("textual deletion"): the query is re-read with the bad token removed. This is
    # the ONLY reading under which every SURVIVING term keeps its standalone meaning,
    # and it is what the QL reference documents. Pinned so a future change is deliberate.
    it "drops a bad numeric term inside a NOT group and negates the survivor" do
      dropped = Gori::QL.parse("NOT (host:x AND size:>bogus)")
      dropped.sql.should eq("(NOT ((host) LIKE ? ESCAPE '\\'))")
      dropped.args.should eq(["%x%"])
      dropped.sql.should eq(Gori::QL.parse("NOT host:x").sql) # bad token vanished entirely
      # analyze still SURFACES the drop even when nested under NOT
      Gori::QL.analyze("NOT (host:x AND size:>bogus)").ignored.should eq(["size:>bogus"])
    end

    it "collapses an OR whose only other term dropped (the OR does nothing)" do
      Gori::QL.parse("host:x OR size:>bogus").sql.should eq("((host) LIKE ? ESCAPE '\\')")
    end

    # The asymmetry that makes this LOOK inconsistent: an INVALID REGEX does NOT drop —
    # it compiles to a never-match "0" clause that STAYS in the tree, so under NOT it
    # inverts to match-all. Numeric-bad (dropped) and regex-bad (FALSE clause) genuinely
    # diverge here; deliberate, because the FALSE clause is what invalid_regex_terms
    # hard-errors on in the MCP layer.
    it "keeps an invalid-regex term as a never-match clause inside NOT (does not drop)" do
      f = Gori::QL.parse("NOT (host:x AND body~[bad)")
      f.sql.should eq("(NOT (((host) LIKE ? ESCAPE '\\' AND 0)))")
      f.args.should eq(["%x%"])
    end
  end

  describe "boolean structure" do
    # Grouping has to change the ANSWER, not just the SQL text: without parens AND
    # binds tighter, so the two queries below are genuinely different predicates.
    it "binds AND tighter than OR unless parenthesised" do
      loose = Gori::QL.parse("host:a OR host:b status:301")
      loose.sql.should eq("((host) LIKE ? ESCAPE '\\' OR " \
                          "((host) LIKE ? ESCAPE '\\' AND status = ?))")
      grouped = Gori::QL.parse("(host:a OR host:b) status:301")
      grouped.sql.should eq("(((host) LIKE ? ESCAPE '\\' OR (host) LIKE ? ESCAPE '\\') " \
                            "AND status = ?)")
    end

    it "negates a whole group with NOT" do
      f = Gori::QL.parse("NOT (host:a OR host:b)")
      f.sql.should eq("(NOT (((host) LIKE ? ESCAPE '\\' OR (host) LIKE ? ESCAPE '\\')))")
      f.args.should eq(["%a%", "%b%"])
    end

    it "spells AND explicitly for the same predicate as whitespace" do
      Gori::QL.parse("host:a AND status:301").sql.should eq(Gori::QL.parse("host:a status:301").sql)
    end

    it "keeps a quoted value in one term, spaces included" do
      f = Gori::QL.parse(%(host:"my host"))
      f.sql.should eq("((host) LIKE ? ESCAPE '\\')")
      f.args.should eq(["%my host%"])
    end

    it "compiles src: to the provenance column, by token and by the SRC column's tag" do
      f = Gori::QL.parse("src:repeater")
      f.sql.should eq("(source = ?)")
      f.args.should eq(["repeater"])
      # The tag the History column prints is typeable, and normalises to the stored token.
      Gori::QL.parse("src:rptr").args.should eq(["repeater"])
      Gori::QL.parse("src:IMPRT").args.should eq(["import"])
      # `source:` is the accepted long spelling; an unknown field free-texts, so without the
      # alias it would have matched nothing and read as "no repeater flows".
      Gori::QL.parse("source:repeater").sql.should eq(f.sql)
      Gori::QL.parse("source:repeater").args.should eq(f.args)
    end

    it "compiles src:gori from the enum, so it widens as tools learn to record" do
      f = Gori::QL.parse("src:gori")
      expected = Gori::FlowSource::Kind.values.select(&.sent_by_gori?).map(&.token)
      f.args.should eq(expected)
      f.sql.should eq("(source IN (#{Array.new(expected.size, "?").join(",")}))")
      # Deliberately NOT the complement of src:proxy — an import is neither.
      f.args.should_not contain("proxy")
      f.args.should_not contain("import")
    end

    it "drops an unrecognised src: value instead of guessing, like proto:/status:" do
      Gori::QL.analyze("src:browser").ignored.should_not be_empty
      Gori::QL.parse("src:browser host:a").sql.should eq("((host) LIKE ? ESCAPE '\\')")
    end

    it "finds JSON-RPC calls by method prefix in the request body only, with rpc:" do
      with_store do |store|
        call = capture(store, "m.test", "POST", "/mcp", 200)
        list = capture(store, "m.test", "POST", "/mcp", 200)
        echo = capture(store, "m.test", "POST", "/echo", 200)
        store.@db.exec("UPDATE flows SET request_body = ? WHERE id = ?",
          %({"jsonrpc":"2.0","id":1,"method" : "tools/call","params":{}}).to_slice, call)
        store.@db.exec("UPDATE flows SET request_body = ? WHERE id = ?",
          %({"jsonrpc":"2.0","id":2,"method":"tools/list"}).to_slice, list)
        store.@db.exec("UPDATE flows SET response_body = ? WHERE id = ?",
          %({"method":"tools/call"}).to_slice, echo)
        store.search(Gori::QL.parse("rpc:tools/call"), 10).map(&.id).should eq([call])
        store.search(Gori::QL.parse("rpc:tools/"), 10).map(&.id).sort!.should eq([call, list].sort)
        store.search(Gori::QL.parse("rpc:Tools/call"), 10).should be_empty # method names are case-sensitive
        store.search(Gori::QL.parse("rpc:t.ols"), 10).should be_empty      # the value is literal
        # Not JSON-RPC 2.0: a REST body with a `method` key, top-level or nested.
        rest = capture(store, "m.test", "POST", "/pay", 200)
        store.@db.exec("UPDATE flows SET request_body = ? WHERE id = ?",
          %({"model":"x","id":1,"method":"tools/call","payment":{"method":"card"}}).to_slice, rest)
        store.search(Gori::QL.parse("rpc:tools/call"), 10).map(&.id).should eq([call])
        store.search(Gori::QL.parse("rpc:card"), 10).should be_empty
        # JSON's `\/` escape (PHP's default) is the same method.
        php = capture(store, "m.test", "POST", "/php", 200)
        store.@db.exec("UPDATE flows SET request_body = ? WHERE id = ?",
          %q({"jsonrpc":"2.0","method":"tools\/call"}).to_slice, php)
        store.search(Gori::QL.parse("rpc:tools/call"), 10).map(&.id).sort!.should eq([call, php].sort)
      end
      Gori::QL.dropped_term_reason("rpc:a\u0001b").should eq("value contains control characters")
    end

    it "finds LLM API calls by request shape, and by model name, with llm:" do
      with_store do |store|
        ids = %w[/v1/chat/completions /v1/messages /v1/responses /search /echo].map { |p| capture(store, "ai.test", "POST", p, 200) }
        chat, anthropic, responses, rest, echo = ids
        {chat      => %({"model":"gpt-4o","messages":[{"role":"user","content":"hi"}]}),
         anthropic => %({"model" : "anthropic\\/Claude-Sonnet","system":"s","messages":[]}),
         responses => %({"model":"o3","input":"hi"}),
         rest      => %({"model":"sedan","year":2020})}.each do |id, body|
          store.@db.exec("UPDATE flows SET request_body = ? WHERE id = ?", body.to_slice, id)
        end
        # The shape in a RESPONSE is not a call.
        store.@db.exec("UPDATE flows SET response_body = ? WHERE id = ?",
          %({"model":"gpt-4o","messages":[]}).to_slice, echo)
        find = ->(q : String) { store.search(Gori::QL.parse(q), 10).map(&.id).sort! }
        find.call("llm:true").should eq([chat, anthropic, responses])
        find.call("llm:false").should eq([rest, echo]) # a bodyless flow is kept, as -body: keeps it
        find.call("-llm:true").should eq([rest, echo])
        find.call("llm:ON").should eq([chat, anthropic, responses]) # the flag spellings stub: takes, not "sONnet"
        find.call("llm:no").should eq([rest, echo])
        find.call("llm:gpt").should eq([chat])
        find.call("llm:claude").should eq([anthropic]) # substring, case-insensitive
        find.call("llm:anthropic/claude").should eq([anthropic])
        find.call("llm:g.t").should be_empty # the value is literal
        find.call("llm:hi").should be_empty  # the model's value, not the whole body
      end
      Gori::QL.dropped_term_reason("llm:a\u0001b").should eq("value contains control characters")
    end

    it "compiles via: to the surface column with a NULL guard, and drops an unknown value" do
      f = Gori::QL.parse("via:MCP")
      f.sql.should eq("((source_surface IS NOT NULL AND source_surface = ?))")
      f.args.should eq(["mcp"])
      Gori::QL.analyze("via:zzz").ignored.should_not be_empty
      Gori::QL.dropped_term_reason("via:zzz").should eq("via expects tui, cli, mcp")
    end

    it "tells an agent's sends from the operator's, and -via: keeps proxy captures" do
      with_store do |store|
        agent = capture(store, "t.test", "GET", "/agent", 200)
        hand = capture(store, "t.test", "GET", "/hand", 200)
        proxied = capture(store, "t.test", "GET", "/proxied", 200)
        store.@db.exec("UPDATE flows SET source = 'repeater', source_surface = 'mcp' WHERE id = ?", agent)
        store.@db.exec("UPDATE flows SET source = 'repeater', source_surface = 'tui' WHERE id = ?", hand)
        store.search(Gori::QL.parse("via:mcp"), 10).map(&.id).should eq([agent])
        store.search(Gori::QL.parse("src:repeater via:tui"), 10).map(&.id).should eq([hand])
        store.search(Gori::QL.parse("-via:mcp"), 10).map(&.id).sort!.should eq([hand, proxied].sort)
      end
    end

    it "matches a pre-V17 flow in NEITHER direction" do
      # The column has no default to fall back on, so an unrecorded provenance is SQL NULL and
      # both `source = 'proxy'` and `NOT (source = 'proxy')` are NULL — the same way a Pending
      # flow falls out of `status:` and `-status:`. `QL::CAVEATS` says so out loud.
      path = File.tempname("gori-ql-null-src", ".db")
      begin
        store = Gori::Store.open(path)
        recorded = capture(store, "t.test", "GET", "/recorded", 200)
        legacy = capture(store, "t.test", "GET", "/legacy", 200)
        store.close
        DB.open("sqlite3:#{path}") { |db| db.exec("UPDATE flows SET source = NULL WHERE id = ?", legacy) }

        store = Gori::Store.open(path)
        begin
          store.search(Gori::QL.parse("src:proxy"), 10).map(&.id).should eq([recorded])
          store.search(Gori::QL.parse("-src:proxy"), 10).should be_empty
          store.search(Gori::QL.parse("src:gori"), 10).should be_empty
          # It is still a flow, and everything that does not ask about provenance still finds it.
          store.search(Gori::QL.parse("path:/legacy"), 10).map(&.id).should eq([legacy])
        ensure
          store.close
        end
      ensure
        File.delete?(path)
        File.delete?("#{path}-wal")
        File.delete?("#{path}-shm")
      end
    end

    it "compiles static: to the static_asset column, with stub:'s spellings" do
      Gori::QL.parse("static:true").sql.should eq("(static_asset = 1)")
      Gori::QL.parse("static:off").sql.should eq("(static_asset = 0)")
      # The lens is the exact predicate idx_flows_sitemap_nonstatic is partial on.
      Gori::QL.hide_static.sql.should eq("static_asset = 0")
      Gori::QL.analyze("static:maybe").ignored.should_not be_empty
      Gori::QL.parse("static:maybe host:a").sql.should eq("((host) LIKE ? ESCAPE '\\')")
      # `~` on a predicate is dropped, not free-texted.
      Gori::QL.analyze("static~true").ignored.should_not be_empty
    end

    it "compiles rewritten: to the rule-hit side table, any rule or one by scope and id (#1589)" do
      Gori::QL.parse("rewritten:true").sql.should contain("EXISTS (SELECT 1 FROM flow_rule_hits")
      Gori::QL.parse("rewritten:global/3").args.should eq(["global", 3_i64])
      # An id without its scope names two rules, so it is not a value — dropped and reported.
      %w[rewritten:3 rewritten:maybe rewritten:project/0].each do |q|
        Gori::QL.analyze(q).ignored.should eq([q])
      end
    end

    it "splits captured flows into static assets and the rest, NULL-free in both directions" do
      with_store do |store|
        png = capture_typed(store, "/logo.png", 200, "image/png")
        font = capture_typed(store, "/f.woff2", 200, "font/woff2")
        cached = capture(store, "t.test", "GET", "/hero.jpg?v=2", 304) # no Content-Type
        missing = capture_typed(store, "/gone.png", 404, "image/png")
        svg = capture_typed(store, "/icon.svg", 200, "image/svg+xml")
        api = capture_typed(store, "/api/me", 200, "application/json; charset=utf-8")
        pending = capture(store, "t.test", "GET", "/api/slow")

        store.search(Gori::QL.parse("static:true"), 50).map(&.id).sort!.should eq([png, font, cached].sort!)
        rest = [missing, svg, api, pending].sort!
        store.search(Gori::QL.parse("static:false"), 50).map(&.id).sort!.should eq(rest)
        store.search(Gori::QL.parse("-static:true"), 50).map(&.id).sort!.should eq(rest)
        store.search(Gori::QL.hide_static, 50).map(&.id).sort!.should eq(rest)
        store.search(Gori::QL.and(Gori::QL.parse("path:/api"), Gori::QL.hide_static), 50)
          .map(&.id).sort!.should eq([api, pending].sort!)
      end
    end

    it "leaves a parenthesis inside a value literal (no escaping needed)" do
      # Regression guard: `path:/a(b)` parsed as one token before the grammar grew
      # parens, and must keep doing so.
      f = Gori::QL.parse("path:/a(b)")
      f.sql.should start_with("(((#{Gori::QL::PATH_EXPR}) LIKE ? ESCAPE '\\' OR ")
      f.args.first.should eq("%/a(b)%")
    end
  end

  # --- cache: (#1247) -------------------------------------------------------------------------
  describe "cache:" do
    it "compiles to the gori_cache_status UDF over response_head" do
      f = Gori::QL.parse("cache:hit")
      f.sql.should eq("(gori_cache_status(response_head) = ?)")
      f.args.should eq(["hit"])
    end

    it "documents Age: 0 and field-limited private as none, the way the classifier reads them" do
      # The reference is what MCP `ql_reference` serves; it must not promise `cache:miss` for a
      # response the classifier calls `none`.
      ref = Gori::QL::REFERENCE
      para = ref[ref.index!("Cache: cache:hit")...ref.index!("Regex (~):")]
      miss = para[para.index!("`miss` =")...para.index!("`dynamic` =")]
      miss.should_not contain("Age: 0")
      none = para[para.index!("`none` =")..]
      none.should contain("Age: 0")
      none.should contain("private=")
      none.should contain("does not recognise")
      Gori::CacheStatus.classify("HTTP/1.1 200 OK\r\nAge: 0\r\n\r\n".to_slice).should eq(Gori::CacheStatus::Signal::None)
    end

    it "case-normalises the value" do
      Gori::QL.parse("cache:HIT").should eq(Gori::QL.parse("cache:hit"))
      Gori::QL.parse("cache:Dynamic").should eq(Gori::QL.parse("cache:dynamic"))
    end

    it "accepts every value in its vocabulary and drops an unknown one" do
      Gori::QL::CACHE_VALUES.each do |v|
        Gori::QL.parse("cache:#{v}").sql.should eq("(gori_cache_status(response_head) = ?)")
      end
      # `cache:yes` is a bad value — DROPPED (matches everything is the wrong reading), same as
      # `proto:zzz`. An all-dropped query folds to EMPTY.
      Gori::QL.parse("cache:yes").should eq(Gori::QL::EMPTY)
    end

    it "selects flows by their response cache headers, end to end through the UDF" do
      with_store do |store|
        hit = capture(store, "acme.test", "GET", "/a")
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: hit, status: 200, head: "HTTP/1.1 200 OK\r\nX-Cache: HIT\r\nAge: 30\r\n\r\n".to_slice))
        miss = capture(store, "acme.test", "GET", "/b")
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: miss, status: 200, head: "HTTP/1.1 200 OK\r\nX-Cache: MISS\r\n\r\n".to_slice))
        dyn = capture(store, "acme.test", "GET", "/c")
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: dyn, status: 200, head: "HTTP/1.1 200 OK\r\nCache-Control: no-store\r\n\r\n".to_slice))
        plain = capture(store, "acme.test", "GET", "/d")
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: plain, status: 200, head: "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n".to_slice))
        pending = capture(store, "acme.test", "GET", "/e") # never got a response
        store.flush

        store.search(Gori::QL.parse("cache:hit"), 50).map(&.id).should eq([hit])
        store.search(Gori::QL.parse("cache:miss"), 50).map(&.id).should eq([miss])
        store.search(Gori::QL.parse("cache:dynamic"), 50).map(&.id).should eq([dyn])
        # `none` = no cache headers OR no response yet — so both the plain flow and the pending
        # one, newest first.
        store.search(Gori::QL.parse("cache:none"), 50).map(&.id).sort!.should eq([plain, pending].sort!)
      end
    end

    it "negates and groups like any other term" do
      with_store do |store|
        hit = capture(store, "acme.test", "GET", "/a")
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: hit, status: 200, head: "HTTP/1.1 200 OK\r\nCF-Cache-Status: HIT\r\n\r\n".to_slice))
        miss = capture(store, "acme.test", "GET", "/b")
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: miss, status: 200, head: "HTTP/1.1 200 OK\r\nCF-Cache-Status: MISS\r\n\r\n".to_slice))
        store.flush

        store.search(Gori::QL.parse("-cache:hit"), 50).map(&.id).should contain(miss)
        store.search(Gori::QL.parse("-cache:hit"), 50).map(&.id).should_not contain(hit)
      end
    end
  end
end

describe "Gori::QL over a pasted address" do
  it "finds the flows an address names, whichever parts of it one column holds" do
    with_store do |store|
      proxied = capture_on_port(store, "http", "localhost", 3000, "http://localhost:3000/login?x=1")
      tunnelled = capture_on_port(store, "https", "acme.test", 8443, "/login?x=1")
      default = capture_on_port(store, "https", "acme.test", 443, "/admin")
      v6 = capture_on_port(store, "http", "::1", 8080, "/x")
      idn = capture_on_port(store, "https", "xn--mnchen-3ya.test", 443, "/")
      found = ->(q : String) { store.search(Gori::QL.parse(q), 50).map(&.id).sort! }
      # Free text: a whole URL, and an address without its scheme.
      found.call("https://acme.test:8443/login").should eq([tunnelled])
      found.call("acme.test:8443").should eq([tunnelled])
      found.call("acme.test:443").should eq([default]) # a default port, which no URL spells
      found.call("https://acme.test:443/admin").should eq([default])
      found.call("localhost:3000/login").should eq([proxied])
      Gori::QL.analyze("localhost:3000/login").ignored.should be_empty
      Gori::QL.field_shaped?("localhost", "3000/login").should be_false
      Gori::QL.field_shaped?("stauts", "500").should be_true
      found.call("münchen.test").should eq([idn])
      found.call("acme.test/admin").should eq([default])
      found.call("localhost:3000").should eq([proxied])
      found.call("-acme.test:8443").should eq([proxied, default, v6, idn])
      # A scheme names no address: only the flow with a URL for a target holds one.
      ["://", "http://", "//"].each { |q| found.call(q).should eq([proxied]), q }
      found.call("https://").should be_empty
      # A path alone and a bare word answer as they did.
      found.call("/login").should eq([proxied, tunnelled])
      found.call("acme").should eq([tunnelled, default])
      # `host:` given the same.
      found.call("host:acme.test:8443").should eq([tunnelled])
      found.call("host:https://acme.test/admin").should eq([tunnelled, default])
      found.call("host:https://acme.test?x=1").should eq([tunnelled, default])
      found.call("host:localhost:3000").should eq([proxied])
      found.call("host:localhost:3001").should be_empty
      found.call("host:[::1]:8080").should eq([v6])
      found.call("host:::1").should eq([v6])
      found.call("host:MÜNCHEN.test").should eq([idn])
      found.call("https://münchen.test/").should eq([idn])
      found.call("-host:acme.test:8443").should eq([proxied, default, v6, idn])
    end
  end

  it "adds nothing to a word that is no address" do
    Gori::QL.parse("login").sql.scan("LIKE").size.should eq(3)
    Gori::QL.parse("/login").sql.scan("LIKE").size.should eq(3)
    Gori::QL.parse("host:acme.test").sql.should eq("((host) LIKE ? ESCAPE '\\')")
  end
end

describe "Gori::QL.port_text_hint" do
  it "names a term read as host:port, and leaves fields, typos and quoted words alone" do
    Gori::QL.port_text_hint("host:a localhost:8080")
      .should eq("`localhost:8080` is searched as text, not as a field — an address is `host:localhost port:8080`")
    Gori::QL.query_hint("acme.test:8443").not_nil!.should contain("`host:acme.test port:8443`")
    ["status:404", "stauts:500", "12:34", %("localhost:8080"), "-localhost:8080", "http://a.test/x"].each do |q|
      Gori::QL.port_text_hint(q).should be_nil, q
    end
    # A field the surface answers itself (the Sitemap's `tag:`) is not one read as text.
    Gori::QL.query_hint("tag:404").should_not be_nil
    Gori::QL.query_hint("tag:404", {"tag"}).should be_nil
  end
end

describe "Gori::QL.missing_colon_hint" do
  it "names the colon form of a comparison typed without one" do
    Gori::QL.missing_colon_hint("status>=400")
      .should eq("`status>=400` is searched as text — did you mean `status:>=400`?")
    Gori::QL.missing_colon_hint("host:api dur>500ms").not_nil!.should contain("`dur:>500ms`")
    Gori::QL.missing_colon_hint("Status<500").not_nil!.should contain("`status:<500`")
    Gori::QL.missing_colon_hint("host=api.test").not_nil!.should contain("`host:api.test`")
    Gori::QL.missing_colon_hint("method!=GET").not_nil!.should contain("`-method:GET`")
    Gori::QL.missing_colon_hint("resp.size>=1k").not_nil!.should contain("`resp.size:>=1k`")
  end

  it "reads a comparison typed with spaces as the one term it meant" do
    Gori::QL.missing_colon_hint("status >= 400")
      .should eq("`status >= 400` is searched as text — did you mean `status:>=400`?")
    Gori::QL.missing_colon_hint("host:api dur >500ms").not_nil!.should contain("`dur:>500ms`")
    Gori::QL.missing_colon_hint("status 200").should be_nil
    Gori::QL.missing_colon_hint(%(status "x" >=400)).should be_nil # never joined across a quoted word
    Gori::QL.missing_colon_hint("status OR >= 400").should be_nil  # …nor across OR
    Gori::QL.missing_colon_hint("(status) >= 400").should be_nil   # …nor out of a group
  end

  it "stays quiet on everything else" do
    Gori::QL.missing_colon_hint("status:>=400").should be_nil   # a real field term
    Gori::QL.missing_colon_hint(%("status>=400")).should be_nil # quoted: typed on purpose
    Gori::QL.missing_colon_hint("-status>=400").should be_nil   # an exclude
    Gori::QL.missing_colon_hint("NOT status>=400").should be_nil
    Gori::QL.missing_colon_hint("stauts>=400").should be_nil # unknown field
    Gori::QL.missing_colon_hint("a=b").should be_nil
    Gori::QL.missing_colon_hint("status>=").should be_nil
    Gori::QL.missing_colon_hint("admin").should be_nil
  end

  it "does not change what the query compiles to" do
    Gori::QL.parse("status>=400").sql.should_not contain("status >=")
  end
end

# #1588 — `ws:` / `ws~` find a flow by what its socket carried.
private def ws_flow(store, target : String, frames : Array({String, Int32, Bytes})) : Int64
  id = store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: "https", host: "ws.test", port: 443,
    method: "GET", target: target, http_version: "HTTP/1.1",
    head: "GET #{target} HTTP/1.1\r\nHost: ws.test\r\nUpgrade: websocket\r\n\r\n".to_slice,
    body: nil, source: Gori::FlowSource::Kind::Proxy))
  frames.each { |(dir, opcode, payload)| store.insert_ws_message(id, dir, opcode, payload) }
  id
end

describe "Gori::QL ws: term" do
  it "matches TEXT and BINARY messages in either direction; ws: folds case, ws~ does not" do
    with_store do |store|
      text = ws_flow(store, "/a", [{"out", 1, %({"op":"ADMIN"}).to_slice}])
      binary = ws_flow(store, "/b", [{"in", 2, Bytes[0xff, 0x00] + "admin".to_slice}])
      other = ws_flow(store, "/c", [{"in", 1, "hello".to_slice}])
      plain = ws_flow(store, "/d", [] of {String, Int32, Bytes})
      store.flush

      store.search(Gori::QL.parse("ws:admin"), 50).map(&.id).sort!.should eq([text, binary].sort)
      store.search(Gori::QL.parse("ws~admin"), 50).map(&.id).should eq([binary])
      store.search(Gori::QL.parse("ws~(?i)op.:.admin"), 50).map(&.id).should eq([text])
      # Negation keeps flows with no messages at all.
      store.search(Gori::QL.parse("-ws:admin"), 50).map(&.id).sort!.should eq([other, plain].sort)
    end
  end

  it "never matches a [gori] notice row or a ping/pong/close frame" do
    with_store do |store|
      ws_flow(store, "/notice", [{"in", 1, "[gori] secret advisory".to_slice}])
      ws_flow(store, "/ping", [{"out", 9, "secret".to_slice}, {"in", 10, "secret".to_slice},
                               {"in", 8, Bytes[0x03, 0xe8] + "secret".to_slice}])
      hit = ws_flow(store, "/msg", [{"in", 1, "a secret".to_slice}])
      store.flush
      store.search(Gori::QL.parse("ws:secret"), 50).map(&.id).should eq([hit])
    end
  end

  it "reads a bounded head of the transcript under body_max, as a colour rule asks" do
    with_store do |store|
      n = Gori::QL::WS_SCAN_MESSAGES
      early = ws_flow(store, "/early", [{"in", 1, "x admin".to_slice}] + [{"in", 1, "noise".to_slice}] * n)
      late = ws_flow(store, "/late", [{"in", 1, "noise".to_slice}] * n + [{"in", 1, "x admin".to_slice}])
      store.flush
      store.search(Gori::QL.parse("ws:admin"), 50).map(&.id).sort!.should eq([early, late].sort)
      store.search(Gori::QL.parse("ws:admin", body_max: 64), 50).map(&.id).should eq([early])
      store.search(Gori::QL.parse("ws~adm.n", body_max: 4), 50).map(&.id).should be_empty
    end
  end

  it "finds a needle that sits after a NUL in the payload" do
    with_store do |store|
      id = ws_flow(store, "/nul", [{"in", 2, Bytes[0x61, 0x00] + "NEEDLE".to_slice}])
      store.flush
      store.search(Gori::QL.parse("ws:needle"), 50).map(&.id).should eq([id])
    end
  end

  it "is listed, regex-capable, explained, and drops a control-character value" do
    Gori::QL::FIELDS.should contain("ws")
    Gori::QL::REGEX_FIELDS.should contain("ws")
    Gori::QL::FIELD_HELP.has_key?("ws").should be_true
    Gori::QL::REFERENCE.should contain("ws:needle")
    Gori::QL.parse(%(ws:"a\tb")).should eq(Gori::QL::EMPTY)
    Gori::QL.dropped_term_reason("ws:a\tb").should eq("value contains control characters")
    Gori::QL.invalid_regex_terms("ws~[").should eq(["ws~["])
  end

  it "spells a surface's one-transcript match the way the term does" do
    Gori::QL.ws_match("token").should eq(Gori::QL.ws_message_cond("token", regex: false))
    Gori::QL.ws_match("ws:token").should eq(Gori::QL.ws_message_cond("token", regex: false))
    Gori::QL.ws_match("ws~t.k").should eq(Gori::QL.ws_message_cond("t.k", regex: true))
    Gori::QL.ws_match("ws~[").should be_nil
    Gori::QL.ws_match(%(WS:"two words")).should eq(Gori::QL.ws_message_cond("two words", regex: false))
    Gori::QL.ws_match("").should be_nil
  end
end

# `PATH_EXPR` gained an origin-form fast path and `GRPC_SQL` dropped a `lower()` that `LIKE`
# already does, both for per-row cost on a no-match scan. Each must give the value the old
# spelling gave on every row, so the old spelling is rebuilt here and both run over targets and
# content types chosen to sit on each branch and each fold.
describe "QL per-row expressions keep their values" do
  it "computes the same path: and proto:grpc as the spellings they replaced" do
    old_path = Gori::QL::PATH_EXPR.sub("CASE WHEN substr(target, 1, 1) = '/' THEN target WHEN ", "CASE WHEN ")
    old_path.should_not eq(Gori::QL::PATH_EXPR)
    old_grpc = Gori::QL::GRPC_SQL.gsub(/ltrim\((\w+), (char\([^)]*\))\) LIKE/, "lower(ltrim(\\1, \\2)) LIKE")
    old_grpc.scan("lower(").size.should eq(4)
    targets = ["/", "/Admin?b#c", "", "*", "a/b", "//x", "/http://x", "/ü/ß", "http://h", "HTTP://h/x",
               "https://h?q=1", "hTtPs://h:8/p?x#f", "https://h#f", "http:/x", "http://", "ftp://h/x"]
    types = [nil, "application/grpc", "Application/GRPC+proto", " \tapplication/grpc-web",
             "APPLICATION/CONNECT+json", "application/connect", "application/grpcx", "ÀPPLICATION/grpc",
             "application/grpç", "text/html", "\napplication/connect+proto"]
    with_store do |store|
      db = store.@db
      targets.each do |t|
        db.query_one("SELECT #{old_path} IS #{Gori::QL::PATH_EXPR} FROM (SELECT ? AS target)", t, as: Int64)
          .should eq(1), t.inspect
      end
      types.each do |ct|
        types.each do |rct|
          db.query_one("SELECT #{old_grpc} IS #{Gori::QL::GRPC_SQL} FROM (SELECT ? AS content_type, ? AS request_content_type)",
            ct, rct, as: Int64).should eq(1), {ct, rct}.inspect
        end
      end
      db.query_one("SELECT #{Gori::QL::GRPC_SQL} FROM (SELECT 'Application/GRPC' AS content_type, NULL AS request_content_type)", as: Int64)
        .should eq(1) # the fold LIKE does on its own
    end
  end
end

# #2020: `path~` on one line and `^/login` on the next is two terms, and the second is free text.
describe "Gori::QL.split_value_terms" do
  it "pairs a known field's empty term with the bare word typed after it" do
    Gori::QL.split_value_terms("path~\n^/login").should eq([{"path~", "^/login"}])
    Gori::QL.split_value_terms("host: example.com").should eq([{"host:", "example.com"}])
    Gori::QL.split_value_hint("path~\n^/login").not_nil!.should contain("`path~^/login`")
  end

  it "leaves a field term, a quoted or negated word, an unknown field and a closed term alone" do
    # `status~` is dropped under `~` whatever follows, so joining it would be dropped too.
    {"path~ host:a", "path~ \"^/x\"", "path~ -x", "xyzzy: foo", "path~^/login", "path~",
     "(path~) OR x", "status~ 5..", %("path~ x" OR path~ OR x), "status: >= 400"}.each do |q|
      Gori::QL.split_value_terms(q).should be_empty, q
    end
  end

  it "classifies drops inside OR and NOT by whether removing them widens or narrows the query" do
    # Positive AND and negated OR widen when a dropped branch disappears.
    Gori::QL.broadening_drops(["status:bad"], "host:a status:bad").should eq(["status:bad"])
    Gori::QL.broadening_drops(["status:bad"], "NOT (host:a OR status:bad)").should eq(["status:bad"])
    Gori::QL.broadening_drops(["status:bad", "status:worse"], "host:a (status:bad OR status:worse)")
      .should eq(["status:bad", "status:worse"])
    Gori::QL.broadening_drops(["status:bad"], "host:a NOT status:bad").should eq(["status:bad"])

    # Positive OR and negated AND narrow when a dropped branch disappears.
    Gori::QL.broadening_drops(["status:bad"], "host:a OR status:bad").should be_empty
    Gori::QL.broadening_drops(["status:bad"], "NOT (host:a status:bad)").should be_empty
    Gori::QL.broadening_drops(["status:bad"], "host:a OR NOT status:bad").should be_empty
  end
end

describe "Gori::QL.substring_terms" do
  it "spells a whole host/path/url value as its case-insensitive anchored regex, negation kept" do
    Gori::QL.substring_terms("host:demo.test").should eq([{"host:demo.test", "host~(?i)^demo\\.test$"}])
    Gori::QL.substring_terms("-host:cdn").should eq([{"-host:cdn", "-host~(?i)^cdn$"}])
    {
      "path:/login"              => "path~(?i)^/login([?]|$)",
      "url:https://a.test/x?y=1" => "url~(?i)^https://a\\.test/x\\?y=1\\z",
    }.each do |query, pattern|
      named, exact = Gori::QL.substring_terms(query).first
      named.should eq(query)
      Gori::FilterAst.terms(Gori::FilterAst.parse(exact)).map(&.text).should eq([pattern])
    end
  end

  it "names no regex term, no fragment, no other field and no empty value" do
    {"host~^demo\\.test$", "path:login", "url:a.test/x", "header:x", "body:x", "host:", "status:200",
     "demo.test"}.each do |q|
      Gori::QL.substring_terms(q).should be_empty, q
    end
  end

  it "suggests a form that matches the same whole value, whatever its case" do
    with_store do |store|
      mcp_seed_flow(store, "Demo.Test", "GET", "/Login?next=1", 200)
      {"host:demo.test", "path:/login", "url:https://demo.test/login"}.each do |q|
        anchored = Gori::QL.substring_terms(q).first[1]
        store.count_matching(Gori::QL.parse(anchored)).should eq(1), anchored
      end
    end
  end

  it "consumes the entire target when the suggested exact value includes a query or fragment" do
    with_store do |store|
      query = mcp_seed_flow(store, "a.test", "GET", "/help?q=what", 200)
      mcp_seed_flow(store, "a.test", "GET", "/help?q=what?ever", 200)
      mcp_seed_flow(store, "a.test", "GET", "/help?q=what\n", 200)
      fragment = mcp_seed_flow(store, "a.test", "GET", "/help#section", 200)
      mcp_seed_flow(store, "a.test", "GET", "/help#section?extra", 200)
      {
        "path:/help?q=what"               => query,
        "url:https://a.test/help?q=what"  => query,
        "path:/help#section"              => fragment,
        "url:https://a.test/help#section" => fragment,
      }.each do |q, expected|
        suggestion = Gori::QL.substring_terms(q).first[1]
        store.search(Gori::QL.parse(suggestion), 10).map(&.id).should eq([expected]), suggestion
      end
    end
  end

  it "keeps suggested patterns intact inside groups and with literal quotes" do
    with_store do |store|
      match = mcp_seed_flow(store, "a.test", "GET", %(/a"b?next=1), 200)
      plain = mcp_seed_flow(store, "a.test", "GET", "/ab?next=1", 200)
      {"path:\"/a\\\"b\"" => match, "(path:/ab OR status:404)" => plain, "(url:https://a.test/ab )" => plain}.each do |q, expected|
        named, exact = Gori::QL.substring_terms(q).first
        fixed = q.sub(named, exact)
        Gori::QL.invalid_regex_terms(fixed).should be_empty, fixed
        store.search(Gori::QL.parse(fixed), 10).map(&.id).should eq([expected]), fixed
      end
    end
  end

  # The suggestion replaces the term AS TYPED, so a `NOT` in front of it stays and negates the
  # replacement too. Signing it by the effective negation double-negated: `NOT host:a` was told
  # `-host~…`, and substituting that flipped the query.
  it "signs the exact form by the term as typed, so substituting it under a NOT keeps the sense" do
    {"NOT host:shop.test", "NOT -host:shop.test", "NOT (-host:shop.test)",
     "NOT (host:shop.test OR host:x.test)", "-(host:shop.test)", "NOT NOT host:shop.test"}.each do |q|
      named, exact = Gori::QL.substring_terms(q).first
      fixed = q.sub(named, exact)
      # One host per store: with no `cdn.` host to over-match, the exact form answers each flow
      # exactly as the substring did.
      {"shop.test", "other.test"}.each do |host|
        with_store do |store|
          capture(store, host, "GET", "/", 200)
          store.flush
          store.count_matching(Gori::QL.parse(fixed)).should eq(store.count_matching(Gori::QL.parse(q))),
            "#{q} -> #{fixed} on #{host}"
        end
      end
    end
    Gori::QL.substring_terms("NOT host:a.test").should eq([{"host:a.test", "host~(?i)^a\\.test$"}])
    Gori::QL.substring_terms("NOT -host:a.test").should eq([{"-host:a.test", "-host~(?i)^a\\.test$"}])
  end
end

describe "Gori::QL.unknown_field_terms" do
  it "names the terms whose field QL lacks, as written, and no URL or authority" do
    Gori::QL.unknown_field_terms("stauts:500 AND -methd:GET host:a").should eq(["stauts:500", "-methd:GET"])
    Gori::QL.unknown_field_terms("http://acme.test/x acme.test:8443 host:a").should be_empty
  end
end

describe "Gori::QL.bare_word_hint" do
  it "names where a bare word is searched, and the term that searches bodies" do
    Gori::QL.bare_word_hint("card").should eq("`card` searches method, host and path — `body:card` searches bodies")
    Gori::QL.bare_word_hint(%(method:GET "credit card")).not_nil!.should contain(%(`body:"credit card"`))
  end

  it "says nothing for a field, an address, a path, a number or an excluded word" do
    ["", "host:card", "acme.test", "/api/card", "404", "-card", "NOT card", "card=1"].each do |q|
      Gori::QL.bare_word_hint(q).should be_nil
    end
  end
end

describe "Gori::QL.query_hint" do
  it "names a comparison missing its colon, then a value split off by whitespace" do
    Gori::QL.query_hint("status>=400").not_nil!.should contain("`status:>=400`")
    Gori::QL.query_hint("path~\n^/login").should eq(
      "`path~ ^/login` is two terms and `^/login` is searched as text — did you mean `path~^/login`?")
    Gori::QL.query_hint("path~^/login").should be_nil
  end

  it "names a lowercase operator, which is searched as a word" do
    ["host:a or host:b", "(host:a) or (host:b)", "login Or signup", "not host:a"].each do |q|
      word = q.split(/[ ()]+/).find!(&.upcase.in?("OR", "NOT"))
      Gori::QL.query_hint(q).should eq("`#{word}` is searched as a word — write `#{word.upcase}` for the operator")
    end
    # The operator itself, the word asked for in quotes or excluded, and a search for one word.
    ["host:a OR host:b", %(host:a "or" host:b), "host:a -or", "or", "order path:/and"].each do |q|
      Gori::QL.query_hint(q).should be_nil
    end
  end

  # The run used to be found by a substring test on the query text, which a quote could satisfy.
  it "pairs only words typed as one run, not text inside a quote" do
    Gori::QL.missing_colon_hint(%(x "status >= 400" OR status OR >= OR 400)).should be_nil
    Gori::QL.missing_colon_hint("x status >= 400").not_nil!.should contain("`status:>=400`")
    Gori::QL.missing_colon_hint("NOT NOT status>=400").not_nil!.should contain("`status:>=400`")
    Gori::QL.missing_colon_hint("NOT status>=400").should be_nil
  end
end

describe "Gori::QL.empty_field_term?" do
  it "is a known field with no value, under the operator it was written with" do
    {"path~", "-host:", "status:"}.each { |t| Gori::QL.empty_field_term?(t).should be_true, t }
    {"path~^/a", "status~", "xyzzy:", "login", ""}.each { |t| Gori::QL.empty_field_term?(t).should be_false, t }
  end
end

describe "Gori::QL.broadening_drops" do
  it "takes one occurrence out per split pair, so a second empty term still broadens" do
    Gori::QL.broadening_drops(["path~"], "path~ ^/a").should be_empty
    Gori::QL.broadening_drops(["path~", "path~"], "path~ ^/a method:GET path~").should eq(["path~"])
    Gori::QL.broadening_drops(["status:>=x"], "status:>=x host:a").should eq(["status:>=x"])
  end

  it "does not hide a widening drop when an identical split term is under negation" do
    query = "host:a AND path~ AND NOT (path~ ^/a)"
    ignored = Gori::QL.analyze(query).ignored
    ignored.should eq(["path~", "path~"])
    Gori::QL.split_value_terms(query).should eq([{"path~", "^/a"}])
    Gori::QL.broadening_drops(ignored, query).should eq(["path~"])
  end
end
