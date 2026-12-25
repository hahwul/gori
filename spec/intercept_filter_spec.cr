require "./spec_helper"

private def req(method = "GET", host = "acme.test", target = "/login", scheme = "http")
  Gori::InterceptFilter::Subject.new(method: method, host: host, target: target, scheme: scheme)
end

private def res(status : Int32, method = "GET", host = "acme.test", target = "/login", scheme = "http")
  Gori::InterceptFilter::Subject.new(method: method, host: host, target: target, scheme: scheme, status: status)
end

# A held WebSocket message: the handshake's identity plus the payload in hand at the gate.
private def ws(payload = %({"op":"subscribe","ch":"trades"}), host = "acme.test", target = "/ws")
  Gori::InterceptFilter::Subject.new(method: "GET", host: host, target: target, scheme: "http",
    proto: Gori::Proto::Kind::Ws, payload: payload.to_slice)
end

# A gated HTTP message WITH its head — what `ClientConn` and the h2 stream gate now pass.
private def headed(head : String, method = "POST", host = "acme.test", target = "/login",
                   scheme = "http", status : Int32? = nil, body : String? = nil)
  Gori::InterceptFilter::Subject.new(method: method, host: host, target: target, scheme: scheme,
    status: status, head: head.to_slice, payload: body.try(&.to_slice))
end

describe Gori::InterceptFilter do
  it "an empty filter matches everything" do
    f = Gori::InterceptFilter::EMPTY
    f.blank?.should be_true
    f.matches?(req).should be_true
    f.matches?(res(200)).should be_true
  end

  it "matches host as a substring (case-insensitive)" do
    f = Gori::InterceptFilter.new("host:ACME")
    f.matches?(req(host: "api.acme.test")).should be_true
    f.matches?(req(host: "evil.test")).should be_false
  end

  it "reads an address as History does, in host: and as text" do
    s = Gori::InterceptFilter::Subject.new(method: "GET", host: "acme.test", target: "/login",
      scheme: "https", port: 8443)
    v6 = Gori::InterceptFilter::Subject.new(method: "GET", host: "::1", target: "/x", scheme: "http", port: 8080)
    ["host:acme.test:8443", "host:https://ACME.test:8443/login", "acme.test:8443", "https://acme.test:8443/log"].each do |q|
      Gori::InterceptFilter.new(q).matches?(s).should be_true, q
      Gori::InterceptFilter.new("-#{q}").matches?(s).should be_false, q
      Gori::InterceptFilter.new(q).matches?(v6).should be_false, q
    end
    default = Gori::InterceptFilter::Subject.new(method: "GET", host: "acme.test", target: "/", scheme: "https", port: 443)
    Gori::InterceptFilter.new("acme.test:443").matches?(default).should be_true
    Gori::InterceptFilter.new("acme.test:443").matches?(s).should be_false
    Gori::InterceptFilter.new("host:acme.test:8080").matches?(s).should be_false
    Gori::InterceptFilter.new("host:[::1]:8080").matches?(v6).should be_true
    Gori::InterceptFilter.new("host:MÜNCHEN.test").matches?(req(host: "xn--mnchen-3ya.test")).should be_true
    ["://", "http://", "https://", "//"].each { |q| Gori::InterceptFilter.new(q).matches?(default).should be_false, q }
    Gori::InterceptFilter.new("https://acme.test:443/").matches?(default).should be_true
  end

  it "matches method exactly (case-insensitive)" do
    f = Gori::InterceptFilter.new("method:post")
    f.matches?(req(method: "POST")).should be_true
    f.matches?(req(method: "GET")).should be_false
  end

  # `header:` reads whatever head the caller had in hand. Every gate has one; the bytes were
  # simply never passed, so the term answered false against a head sitting in the argument list.
  it "matches header: against the head bytes in hand" do
    f = Gori::InterceptFilter.new("header:x-trace")
    head = "POST /login HTTP/1.1\r\nHost: acme.test\r\nX-Trace: abc123\r\n\r\n"
    f.matches?(headed(head)).should be_true # case-insensitive
    f.matches?(headed("POST /login HTTP/1.1\r\n\r\n")).should be_false
    f.matches?(req).should be_false # no head passed ⇒ no match
    # NUL-transparent, like the store-side `header:` — the head is bytes, not a C string.
    f.matches?(headed("POST / HTTP/1.1\r\nA: b\u{0}\r\nX-Trace: 1\r\n\r\n")).should be_true
  end

  it "leaves the start line out of header:, as History does" do
    head = "POST /login HTTP/1.1\r\nHost: acme.test\r\n\r\n"
    Gori::InterceptFilter.new("header:login").matches?(headed(head)).should be_false
    Gori::InterceptFilter.new("header~login").matches?(headed(head)).should be_true
    Gori::InterceptFilter.new("header:host").matches?(headed(head)).should be_true
  end

  # The two bars take one language: a condition typed here is one tried out in History first.
  it "agrees with History on every spelling of a term" do
    targets = ["/%EA%B2%80%EC%83%89?q=red+shoes", "/login?next=https%3A%2F%2Fevil.test%2Fcb", "/s?m=bob%40corp.test&x=%3Cb%3E",
               "http://acme.test/a%20b", "/a+b/검색", "/plain/a b", "/100%/x", "/\u00e9"]
    headers = ["Referer: https://x.test/?q=%EA%B2%80%EC%83%89", "Cookie: j=%7B%22id%22%3A7%7D", "X-A: a b", "X-B: red+shoes", "X-C: <b>",
               "X-D: 100%", "X-E: bob@corp.test", "X-F: 검색"]
    terms = ["검색", "red shoes", "red+shoes", "https://evil.test/cb", "evil.test/cb", "bob@corp.test", "<b>", "a b", "100%", "%40", "\"id\":7", "x", "/"]
    with_store do |store|
      flows = targets.zip(headers).map do |(target, header)|
        head = "GET #{target} HTTP/1.1\r\nHost: acme.test\r\n#{header}\r\n\r\n"
        id = store.insert_flow(Gori::Store::CapturedRequest.new(created_at: 1_i64, scheme: "https", host: "acme.test", port: 443,
          method: "GET", target: target, http_version: "HTTP/1.1", head: head.to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
        {id, Gori::InterceptFilter::Subject.new(method: "GET", host: "acme.test", target: target, scheme: "https", head: head.to_slice, port: 443)}
      end
      store.flush
      matched = 0
      {"path:", "url:", "header:", "", "-path:"}.each do |field|
        terms.each do |term|
          query = "#{field}\"#{term.gsub('"', "\\\"")}\""
          history = store.search(Gori::QL.parse(query), 50, raise_on_error: true).map(&.id).sort!
          filter = Gori::InterceptFilter.new(query)
          flows.select { |(_, subject)| filter.matches?(subject) }.map(&.first).should eq(history), query
          matched += history.size
        end
      end
      matched.should be > 100
    end
  end

  it "matches a held message's body as it reads" do
    message = ws(%q({"m":"user\u0040example.com","q":"say \"hi\"","s":"a+b"}))
    ["body:user@example.com", %q(body:"say \"hi\""), "body:a+b"].each { |q| Gori::InterceptFilter.new("proto:ws #{q}").matches?(message).should be_true, q }
    Gori::InterceptFilter.new(%(proto:ws body:"a b")).matches?(message).should be_false
  end

  it "matches url: against scheme://host + target" do
    f = Gori::InterceptFilter.new("url:acme.test/adm")
    f.matches?(req(host: "acme.test", target: "/admin")).should be_true
    f.matches?(req(host: "acme.test", target: "/login")).should be_false
    # An absolute-form target already carries its authority and must not be doubled.
    f.matches?(req(host: "acme.test", target: "http://acme.test/admin")).should be_true
  end

  it "builds url: with the port and IPv6 brackets, the way QL's URL_EXPR does" do
    s = Gori::InterceptFilter::Subject.new(method: "GET", host: "acme.test", target: "/admin",
      scheme: "https", port: 8443)
    Gori::InterceptFilter.new("url:acme.test:8443").matches?(s).should be_true
    Gori::InterceptFilter.new("url~^https://acme\\.test/admin").matches?(s).should be_false
    v6 = Gori::InterceptFilter::Subject.new(method: "GET", host: "::1", target: "/x", scheme: "https", port: 443)
    Gori::InterceptFilter.new("url:[::1]/x").matches?(v6).should be_true
  end

  describe "~ regex" do
    # `~` used to be a character with no meaning here, so `host~^api\.` was free text and matched
    # nothing real. It is QL's operator on QL's five fields, so a pattern means the same thing in
    # the intercept bar as in the History bar.
    it "applies to host, path, url, header and body" do
      Gori::InterceptFilter.new("host~^api\\.").matches?(req(host: "api.acme.test")).should be_true
      Gori::InterceptFilter.new("host~^api\\.").matches?(req(host: "x.api.test")).should be_false
      Gori::InterceptFilter.new("path~/v\\d+/").matches?(req(target: "/v2/users")).should be_true
      Gori::InterceptFilter.new("url~^https://").matches?(req(scheme: "https")).should be_true
      Gori::InterceptFilter.new("header~(?i)x-trace:\\s*\\w+")
        .matches?(headed("GET / HTTP/1.1\r\nX-Trace: abc\r\n\r\n")).should be_true
      Gori::InterceptFilter.new("body~subscr\\w+").matches?(ws).should be_true
      Gori::InterceptFilter.new("body~unsubscr\\w+").matches?(ws).should be_false
    end

    # `method` and `scheme` take `~` too, as they do in QL — `method~^P(OST|UT)$` is the one-term
    # spelling of "every write verb" that the exact `method:` could only say as a three-way OR.
    it "applies to method and scheme as well" do
      writes = Gori::InterceptFilter.new("method~^P(OST|UT)$")
      writes.matches?(req(method: "POST")).should be_true
      writes.matches?(req(method: "PUT")).should be_true
      writes.matches?(req(method: "GET")).should be_false
      Gori::InterceptFilter.new("scheme~^https$").matches?(req(scheme: "https")).should be_true
      Gori::InterceptFilter.new("scheme~^https$").matches?(req(scheme: "http")).should be_false
    end

    # A `~` on a field this backend HAS but offers no regex on is DROPPED, exactly as
    # `QL.regex_cond` drops it — so the two backends never disagree about what is a regex. It
    # used to free-text the whole token, so `status~5..` searched the target for that literal
    # text: it matched nothing real and looked like a regex that found nothing.
    it "drops a ~ on a field that has no regex form, rather than free-texting it" do
      f = Gori::InterceptFilter.new("status~5..")
      f.blank?.should be_true                               # dropped → no constraint, like a half-typed `host:`
      f.matches?(req(target: "/status~5..")).should be_true # NOT a literal search for the token
      Gori::InterceptFilter.known_field?("status", regex: true).should be_false
      Gori::InterceptFilter.known_field?("method", regex: true).should be_true
      Gori::InterceptFilter.known_field?("status").should be_true
      # An unknown field under `~` is still free text, as before.
      Gori::InterceptFilter.new("foo~bar").matches?(req(target: "/foo~bar")).should be_true
    end

    # An invalid pattern must not raise onto the proxy path. It becomes a never-match term,
    # mirroring QL's never-match clause; the surfaces that let one be SAVED refuse it instead.
    it "never-matches an uncompilable pattern instead of raising" do
      f = Gori::InterceptFilter.new("host~[bad")
      f.blank?.should be_false
      f.matches?(req).should be_false
      Gori::InterceptFilter.new("-host~[bad").matches?(req).should be_true # negation still flips
    end

    # PCRE2 RAISES on invalid UTF-8 rather than not matching, and a target is bytes off the wire.
    # A raise here would kill the connection fiber at a hold gate.
    it "survives an invalid-UTF-8 haystack" do
      f = Gori::InterceptFilter.new("path~admin")
      f.matches?(req(target: String.new(Bytes[0x2F, 0xFF, 0xFE, 0x61]))).should be_false
      f.matches?(req(target: String.new(Bytes[0x2F, 0xFF, 0x61, 0x64, 0x6D, 0x69, 0x6E]))).should be_true
    end
  end

  # What a caller deciding whether to BUFFER a body has to ask. It descends into NOT where
  # `mentions_ws?` does not, and that asymmetry is the point: with nothing buffered `-body:x`
  # evaluates false and negates to a match on everything.
  it "reports whether a condition reads a body, negation included" do
    Gori::InterceptFilter.new("body:secret").mentions_body?.should be_true
    Gori::InterceptFilter.new("-body:secret").mentions_body?.should be_true
    Gori::InterceptFilter.new("NOT (host:a AND body~x)").mentions_body?.should be_true
    Gori::InterceptFilter.new("host:a OR body:b").mentions_body?.should be_true
    Gori::InterceptFilter.new("host:a status:5xx").mentions_body?.should be_false
    Gori::InterceptFilter::EMPTY.mentions_body?.should be_false
  end

  it "matches path as a substring of the target" do
    f = Gori::InterceptFilter.new("path:/api")
    f.matches?(req(target: "/api/v1/users?id=1")).should be_true
    f.matches?(req(target: "/login")).should be_false
  end

  it "matches scheme exactly" do
    Gori::InterceptFilter.new("scheme:https").matches?(req(scheme: "https")).should be_true
    Gori::InterceptFilter.new("scheme:https").matches?(req(scheme: "http")).should be_false
  end

  it "status: only matches a response, never a request (request has no status)" do
    f = Gori::InterceptFilter.new("status:500")
    f.matches?(res(500)).should be_true
    f.matches?(res(404)).should be_false
    f.matches?(req).should be_false # a request can't satisfy a status term
  end

  it "supports status comparisons and classes" do
    Gori::InterceptFilter.new("status:>=500").matches?(res(503)).should be_true
    Gori::InterceptFilter.new("status:>=500").matches?(res(404)).should be_false
    Gori::InterceptFilter.new("status:5xx").matches?(res(500)).should be_true
    Gori::InterceptFilter.new("status:5xx").matches?(res(499)).should be_false
    # status_match? tests a literal lowercase 'x', so an upcased class used to match nothing.
    Gori::InterceptFilter.new("status:5XX").matches?(res(500)).should be_true
    Gori::InterceptFilter.new("status:<400").matches?(res(200)).should be_true
  end

  # `QL.status_below`: 0 is gori's own "no response came".
  it "leaves a failed flow out of an upper bound on status, unless it names 0" do
    ["status:<400", "status:<=404", "status:<4xx", "status:<=5xx"].each do |q|
      Gori::InterceptFilter.new(q).matches?(res(0)).should be_false, q
      Gori::InterceptFilter.new("-#{q}").matches?(res(0)).should be_true, q
    end
    ["status:0", "status:<1", "status:<=0", "status:>=0"].each { |q| Gori::InterceptFilter.new(q).matches?(res(0)).should be_true, q }
  end

  it "matches port: with comparisons, and does not refuse it as a field it cannot answer" do
    on = ->(port : Int32?) { Gori::InterceptFilter::Subject.new(method: "GET", host: "acme.test", target: "/", scheme: "http", port: port) }
    Gori::InterceptFilter.new("port:8080").matches?(on.call(8080)).should be_true
    Gori::InterceptFilter.new("port:8080").matches?(on.call(9090)).should be_false
    Gori::InterceptFilter.new("port:>=9000").matches?(on.call(9090)).should be_true
    Gori::InterceptFilter.unsupported_field_reason("port:8080").should be_nil
  end

  it "ANDs terms within a group, ORs across OR" do
    f = Gori::InterceptFilter.new("method:POST host:acme")
    f.matches?(req(method: "POST", host: "acme.test")).should be_true
    f.matches?(req(method: "POST", host: "other.test")).should be_false

    g = Gori::InterceptFilter.new("host:acme OR host:shop")
    g.matches?(req(host: "acme.test")).should be_true
    g.matches?(req(host: "shop.test")).should be_true
    g.matches?(req(host: "other.test")).should be_false
  end

  it "negates a term with a leading -" do
    f = Gori::InterceptFilter.new("-host:acme")
    f.matches?(req(host: "acme.test")).should be_false
    f.matches?(req(host: "evil.test")).should be_true
  end

  it "treats a bare word as free text over method/host/target" do
    f = Gori::InterceptFilter.new("login")
    f.matches?(req(target: "/login")).should be_true
    f.matches?(req(target: "/home")).should be_false
  end

  it "drops empty-valued terms (so `host:` while typing matches all)" do
    Gori::InterceptFilter.new("host:").blank?.should be_true
    Gori::InterceptFilter.new("host:").matches?(req).should be_true
  end

  # A field QL implements and this backend cannot answer (#754). The two things that must be
  # true, and the one consequence that must be stated rather than fixed:
  #   * it does NOT free-text. `scope:in` searching method/host/target for the literal string
  #     would match nothing and read as "no traffic is in scope" — the silent answer.
  #   * negated, a never-match holds EVERYTHING. That is why the surfaces where such a condition
  #     can be typed or saved refuse it (`ExtractRuleOverlay#invalid_reason`, the intercept bar's
  #     note), and it is pinned here so the refusals are not quietly deleted as belt-and-braces.
  describe "a field this backend refuses (scope:)" do
    it "compiles to a never-match instead of free-texting the token" do
      Gori::InterceptFilter.new("scope:in").matches?(req).should be_false
      Gori::InterceptFilter.new("scope:out").matches?(req).should be_false
      Gori::InterceptFilter.new("scope~in").matches?(req).should be_false
      # …and it is not free text: a subject whose target CONTAINS the token still fails, where
      # the unknown-field fallback would have matched it.
      Gori::InterceptFilter.new("scope:in").matches?(req(target: "/x?q=scope:in")).should be_false
      # An unknown field is UNCHANGED — it still free-texts the whole token.
      Gori::InterceptFilter.new("hsot:acme").matches?(req(target: "/hsot:acme")).should be_true
    end

    it "holds everything when negated — the consequence the save/type surfaces refuse" do
      Gori::InterceptFilter.new("-scope:in").matches?(req).should be_true
    end

    # The mid-type contract `parse_term`'s header states, and this bar applies its condition on
    # EVERY keystroke: an empty value DROPS, like `host:` does, so the `:` in `scope:` cannot stop
    # the gate holding (or, under `-`, make it hold everything) before the value that makes the
    # term refusable has been typed.
    it "drops an empty value while it is being typed, like every other field" do
      Gori::InterceptFilter.new("scope:").blank?.should be_true
      Gori::InterceptFilter.new("scope:").matches?(req).should be_true
      Gori::InterceptFilter.new("-scope:").matches?(req).should be_true
      Gori::InterceptFilter.new("scope~").blank?.should be_true
      # …and the refusal is back the moment there IS a value.
      Gori::InterceptFilter.new("scope:i").matches?(req).should be_false
    end

    it "names itself for the surfaces that have to say so" do
      Gori::InterceptFilter.unsupported_fields("host:acme scope:in").should eq(["scope"])
      Gori::InterceptFilter.unsupported_fields("scope~in").should eq(["scope"])
      Gori::InterceptFilter.unsupported_fields("host:acme").should be_empty
      # QL's other spellings of a field this gate has are that field, not text to search for.
      Gori::InterceptFilter.unsupported_fields("resp.status:200 req.host:acme").should be_empty
      Gori::InterceptFilter.response_fields("response.status:200").should eq(["response.status"])
      Gori::InterceptFilter.known_field?("resp.status").should be_true
      Gori::InterceptFilter.known_field?("resp.header").should be_false
      # Not offered, not described, not completed — the three lists a completion row reads.
      Gori::InterceptFilter::FIELDS.should_not contain("scope")
      Gori::InterceptFilter::FIELD_HELP.has_key?("scope").should be_false
      Gori::InterceptFilter.suggestions("scope:i", 7).should be_empty
      # …but the SAME value table serves the colour-rule overlay, which passes QL's wider pool.
      Gori::InterceptFilter.suggestions("scope:i", 7, fields: Gori::QL::FIELDS)
        .should contain("scope:in")
      # One pool for the field, read by both completion backends (History has its own value
      # table) — not two literal copies that drift the day the field learns a third spelling.
      Gori::QL::SCOPE_VALUES.should eq(["in", "out"])
    end
  end

  describe ".suggestions" do
    it "completes field names, then that field's values" do
      Gori::InterceptFilter.suggestions("me", 2).should eq(["method:"])
      Gori::InterceptFilter.suggestions("s", 1).should eq(["scheme:", "status:"])
      Gori::InterceptFilter.suggestions("method:P", 8).should eq(["method:POST", "method:PUT", "method:PATCH"])
      Gori::InterceptFilter.suggestions("scheme:h", 8).should eq(["scheme:http", "scheme:https"])
      Gori::InterceptFilter.suggestions("status:4", 8).should contain("status:4xx")
    end

    it "only offers fields this parser understands (no History-only size:/dur:)" do
      # The list is what a LIVE message can answer. `body:` joined with #500 step 2 (a held WS
      # message carries its payload); `header:`/`url:` joined when the gates began passing the
      # head they already had. What is still missing needs an exchange that has FINISHED —
      # `size:`/`respsize:`/`dur:` — or a capture decision not yet made (`stub:`).
      Gori::InterceptFilter::FIELDS.should eq(%w(host port path url method scheme status proto header body))
      Gori::InterceptFilter.suggestions("s", 1).should eq(["scheme:", "status:"]) # not size:
      Gori::InterceptFilter.suggestions("d", 1).should be_empty
      Gori::InterceptFilter.suggestions("he", 2).should eq(["header:"])
      # `path:`/`header:`/`body:` complete the field but have no value pool — all unbounded.
      Gori::InterceptFilter.suggestions("pa", 2).should eq(["path:"])
      Gori::InterceptFilter.suggestions("path:/ap", 8).should be_empty
      Gori::InterceptFilter.suggestions("body:tra", 8).should be_empty
      Gori::InterceptFilter.suggestions("header:x-", 9).should be_empty
    end

    it "offers only the proto values a hold gate can ever answer (no grpc/sse)" do
      # A gate knows its leg — Ws for a held WebSocket message, Http for everything else — and
      # `grpc`/`sse` are read off a CAPTURED response's Content-Type, which does not exist yet
      # when the message is being held. Completing them handed the operator a condition that
      # silently holds nothing, which reads as intercept being broken.
      Gori::InterceptFilter.suggestions("proto:", 6).should eq(["proto:ws", "proto:http"])
      Gori::InterceptFilter.suggestions("proto:g", 7).should be_empty
      Gori::InterceptFilter.suggestions("proto:s", 7).should be_empty
    end

    it "takes host values from the injected pool and preserves a leading -" do
      hosts = ["api.acme.test", "app.acme.test"]
      Gori::InterceptFilter.suggestions("host:ap", 7, hosts).should eq(["host:api.acme.test", "host:app.acme.test"])
      Gori::InterceptFilter.suggestions("-host:ap", 8, hosts).should eq(["-host:api.acme.test", "-host:app.acme.test"])
      Gori::InterceptFilter.suggestions("-me", 3).should eq(["-method:"])
    end

    it "completes the token under the caret, not the whole query" do
      # Caret sits inside "me" (offset 15), with a trailing term after it.
      q = "host:acme.test me path:/x"
      Gori::InterceptFilter.suggestions(q, 17).should eq(["method:"])
      cur = Gori::FilterAst.token_at(q, 17)
      {cur.core, cur.start, cur.stop}.should eq({"me", 15, 17})
    end

    it "carries an opening paren through the completion" do
      # Grouping punctuation must survive Tab, or completing inside `(host:a OR (me`
      # would silently drop the group the user just opened.
      Gori::InterceptFilter.suggestions("(me", 3).should eq(["(method:"])
      Gori::InterceptFilter.suggestions("(-me", 4).should eq(["(-method:"])
      hosts = ["api.acme.test"]
      Gori::InterceptFilter.suggestions("host:a OR (host:ap", 18, hosts).should eq(["(host:api.acme.test"])
    end

    it "completes through a half-typed opening quote" do
      hosts = ["api.acme.test"]
      Gori::InterceptFilter.suggestions(%(host:"ap), 8, hosts).should eq(["host:api.acme.test"])
    end

    it "stays quiet on blank space and on an unmatched free-text word" do
      Gori::InterceptFilter.suggestions("", 0).should be_empty
      Gori::InterceptFilter.suggestions("host:acme ", 10).should be_empty
      Gori::InterceptFilter.suggestions("login", 5).should be_empty
    end
  end

  describe "the WebSocket terms (#500 step 2)" do
    it "matches proto: against the subject's protocol, canonicalising the alias" do
      Gori::InterceptFilter.new("proto:ws").matches?(ws).should be_true
      Gori::InterceptFilter.new("proto:WebSocket").matches?(ws).should be_true
      Gori::InterceptFilter.new("proto:ws").matches?(req).should be_false
      # An HTTP hold gate has no status to classify with, so `proto:` resolves to Http
      # there — which is why `proto:ws` never matches the 101 handshake REQUEST itself.
      Gori::InterceptFilter.new("proto:http").matches?(req).should be_true
    end

    it "matches body: over the raw payload, ASCII-case-insensitively" do
      Gori::InterceptFilter.new("body:SUBSCRIBE").matches?(ws(payload: %({"op":"subscribe"}))).should be_true
      Gori::InterceptFilter.new("body:unsubscribe").matches?(ws(payload: %({"op":"subscribe"}))).should be_false
    end

    it "searches body: WITHOUT decoding, so a non-UTF-8 payload still matches" do
      # The point of the byte scan: `String.new(payload)` would turn 0xFF into U+FFFD and
      # both allocate a copy per message and mangle what it is searching.
      payload = Bytes[0xFF, 0x00, 'h'.ord.to_u8, 'i'.ord.to_u8, 0xFE]
      s = Gori::InterceptFilter::Subject.new(method: "GET", host: "acme.test", target: "/ws",
        scheme: "http", proto: Gori::Proto::Kind::Ws, payload: payload)
      Gori::InterceptFilter.new("body:hi").matches?(s).should be_true
      Gori::InterceptFilter.new("body:no").matches?(s).should be_false
    end

    it "never matches body: at an HTTP gate, where the raw bytes do not exist yet" do
      Gori::InterceptFilter.new("body:anything").matches?(req).should be_false
      Gori::InterceptFilter.new("body:anything").matches?(res(200)).should be_false
    end
  end

  describe "#mentions_ws? — the hold's opt-in, not a narrowing term" do
    it "is false for a blank filter, which is the exact inverse of the HTTP default" do
      # A blank filter matches EVERYTHING (`blank?` is true), and still arms nothing on WS.
      Gori::InterceptFilter::EMPTY.blank?.should be_true
      Gori::InterceptFilter::EMPTY.mentions_ws?.should be_false
    end

    it "is false for an ordinary HTTP condition, however permissive" do
      Gori::InterceptFilter.new("host:acme").mentions_ws?.should be_false
      Gori::InterceptFilter.new("host:acme OR method:POST").mentions_ws?.should be_false
      Gori::InterceptFilter.new("proto:grpc").mentions_ws?.should be_false
    end

    it "is true for an explicit proto:ws, through AND, OR and the alias" do
      Gori::InterceptFilter.new("proto:ws").mentions_ws?.should be_true
      Gori::InterceptFilter.new("host:acme proto:ws").mentions_ws?.should be_true
      Gori::InterceptFilter.new("proto:ws OR host:acme").mentions_ws?.should be_true
      Gori::InterceptFilter.new("proto:websocket").mentions_ws?.should be_true
    end

    it "is false when the term is negated — `-proto:ws` asks to leave WS alone" do
      Gori::InterceptFilter.new("-proto:ws").mentions_ws?.should be_false
      Gori::InterceptFilter.new("NOT proto:ws").mentions_ws?.should be_false
      Gori::InterceptFilter.new("host:acme AND NOT (proto:ws)").mentions_ws?.should be_false
    end
  end

  # `UNSUPPORTED_FIELDS` said "and the whole of that list" while holding `scope` alone, so the
  # other eleven QL fields a live message cannot answer — the ones `FIELDS`' own comment already
  # names — fell through `field_symbol`'s else to FREE TEXT: `dur:>500` searched method/host/target
  # for the literal string, held nothing, and read as intercept being broken. Deriving the list
  # from `QL::FIELDS - FIELDS` is what keeps the two from disagreeing again.
  describe "every QL field a live message cannot answer" do
    it "is refused by name rather than degraded to free text" do
      %w[size reqsize respsize dur duration ttfb stub static src via scope req.header resp.header req.body resp.body].each do |f|
        Gori::InterceptFilter::UNSUPPORTED_FIELDS.should contain(f)
      end
      # An alias resolves before the check, so `res.body:` cannot free-text past it.
      %w[res.body res.header req.size resp.size res.size source].each do |f|
        Gori::InterceptFilter::UNSUPPORTED_FIELDS.should contain(f)
      end
    end

    it "refuses nothing this backend actually implements" do
      Gori::InterceptFilter::FIELDS.each do |f|
        Gori::InterceptFilter::UNSUPPORTED_FIELDS.should_not contain(f)
      end
    end

    it "holds nothing rather than everything the token happens to appear in" do
      Gori::InterceptFilter.new("dur:>500").matches?(req(target: "/x?q=dur:>500")).should be_false
      # Same caveat the `scope:` case carries: negated, a never-match holds EVERYTHING, which is
      # why the doors that submit a complete condition refuse the term instead of compiling it.
      Gori::InterceptFilter.new("-dur:>500").matches?(req).should be_true
    end

    it "says WHY, per field, in the one sentence the five refusing surfaces share" do
      Gori::InterceptFilter.unsupported_field_reason("dur:>500")
        .not_nil!.should contain("has no size or duration yet")
      Gori::InterceptFilter.unsupported_field_reason("ttfb:>500")
        .not_nil!.should contain("has no size or duration yet")
      Gori::InterceptFilter.unsupported_field_reason("stub:yes")
        .not_nil!.should contain("CAPTURE decision")
      Gori::InterceptFilter.unsupported_field_reason("static:true")
        .not_nil!.should contain("finished response")
      Gori::InterceptFilter.unsupported_field_reason("src:proxy")
        .not_nil!.should contain("recorded when it is captured")
      Gori::InterceptFilter.unsupported_field_reason("resp.body:x")
        .not_nil!.should contain("`body:` already means the message in hand")
      Gori::InterceptFilter.unsupported_field_reason("scope:in")
        .not_nil!.should contain("scope rules are not part of a message")
      Gori::InterceptFilter.unsupported_field_reason("cache:hit")
        .not_nil!.should contain("cannot gate a request before its response exists")
      Gori::InterceptFilter.unsupported_field_reason("proto:ws ws:admin")
        .not_nil!.should contain("not a transcript")
      Gori::InterceptFilter.unsupported_field_reason("host:acme method:POST").should be_nil
    end

    it "refuses an unsupported field or a regex that will not compile, in that order" do
      Gori::InterceptFilter.refusal("path~(echo").not_nil!.should contain("`path~(echo` is not a valid regex")
      Gori::InterceptFilter.refusal("scope:in path~(echo").not_nil!.should contain("scope rules")
      Gori::InterceptFilter.refusal("host:acme path~^/api").should be_nil
    end

    # `status:>=foo` never matched a message and `-status:>=foo` matched every one, saved as a
    # working rule either way. Colour rules and views refused both.
    it "refuses a term whose value its field cannot have" do
      {
        "status:>=foo"          => "`status:>=foo` cannot be used — status expects a number or class",
        "host:a -status:>=foo"  => "`-status:>=foo` cannot be used — status expects",
        "port:http"             => "`port:http` cannot be used — port expects a number",
        "port:8xx"              => "port expects a number",
        "proto:grpc"            => "`proto:grpc` cannot be used — proto is ws or http here",
        "proto:zzz"             => "proto is ws or http here",
        "host: path:/login"     => "`host:` cannot be used — `host:` requires a value",
        "status~5.."            => "regex matching (`~`) not supported for `status`",
        "path:/a OR (status:x)" => "`status:x` cannot be used",
      }.each { |q, why| Gori::InterceptFilter.refusal(q).to_s.should contain(why) }
    end

    it "refuses a field nobody implements, and names the one that was meant" do
      Gori::InterceptFilter.refusal("hsot:acme").should eq("unknown field `hsot:` — did you mean `host:`?")
      Gori::InterceptFilter.refusal("-tag:abc").not_nil!.should start_with("unknown field `tag:` — a live-message condition knows host: port:")
    end

    it "keeps every condition that works, free text and an address included" do
      ["", "  ", "login", "status:200", "status:5XX", "status:>=4xx", "resp.status:<500", "port:>=8000", "PROTO:WebSocket",
       "proto:ws body:subscribe", "-method:GET", "host:a OR host:b", "NOT (status:404)", "localhost:8080",
       "http://acme.test/x", "url~https?://x", "body:\"a b\"", "body:a\tb", "header:x-id:"].each do |q|
        Gori::InterceptFilter.refusal(q).should be_nil, q
      end
    end
  end

  describe "completion" do
    it "offers the two new fields and the proto: value pool" do
      Gori::InterceptFilter.suggestions("pro", 3).should eq(["proto:"])
      Gori::InterceptFilter.suggestions("bo", 2).should eq(["body:"])
      Gori::InterceptFilter.suggestions("proto:w", 7).should eq(["proto:ws"])
    end
  end
end
