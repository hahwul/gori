require "./spec_helper"

private def capture(store, host, target = "/", scheme = "http")
  store.insert_flow(Gori::Store::CapturedRequest.new(
    created_at: 1_i64, scheme: scheme, host: host, port: scheme == "https" ? 443 : 80,
    method: "GET", target: target, http_version: "HTTP/1.1",
    head: "GET #{target} HTTP/1.1\r\nHost: #{host}\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
end

# The URL the Scope filter + in_scope_url? both build: scheme://host + stored target.
private def url_of(scheme, host, target)
  "#{scheme}://#{host}#{target}"
end

describe Gori::Scope do
  it "is inactive (matches all) until enabled with at least one rule" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.active?.should be_false
      scope.filter.sql.should eq("1") # QL::EMPTY

      scope.add("include", "host", "acme.test")
      scope.active?.should be_false # has a rule but disabled
      scope.enable
      scope.active?.should be_true
    end
  end

  it "filter(force: true) builds the include/exclude SQL even with the display lens OFF" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "acme.test")
      scope.active?.should be_false                    # never enabled — the `s` lens is off
      scope.filter.sql.should eq("1")                  # so the ordinary filter is match-all
      scope.filter(force: true).sql.should_not eq("1") # …but the opt-in --in-scope filter is real

      capture(store, "acme.test", "/x")
      capture(store, "other.test", "/y")
      hosts = store.search(scope.filter(force: true), 50).map(&.host).sort
      hosts.should eq(["acme.test"])
    end
  end

  # `ql_lens` is what a QL `scope:` term compiles against, and the whole value of threading it
  # (rather than respelling the predicate inside QL) is that it IS `filter(force: true)` — so the
  # SQL⇄in-memory parity audited in PR #688 is inherited. Pinned as an equality, not as a shape.
  it "ql_lens is filter(force: true), lens flag or no lens flag" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "acme.test")
      scope.add("exclude", "host", "cdn.acme.test")

      scope.active?.should be_false # `s` off — a filter TERM is a question, not a mode
      lens = scope.ql_lens
      lens.configured?.should be_true
      lens.predicate.should eq(scope.filter(force: true))

      scope.enable # …and switching the lens on changes nothing about the term
      scope.ql_lens.predicate.should eq(scope.filter(force: true))
    end
  end

  # Nothing is in scope, so a `scope:` term has no answer — and `QL.scope_cond` turns that into a
  # never-match rather than into `filter`'s MATCH-ALL. `filter(force: true)` deliberately keeps
  # answering match-all here (its own comment says a caller wanting "nothing" must check
  # `configured?`), which is exactly the check this method exists to have already made.
  it "ql_lens is UNCONFIGURED with no rules, where filter(force: true) is still match-all" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.configured?.should be_false
      scope.filter(force: true).sql.should eq("(1)") # every flow — the opposite of the term

      lens = scope.ql_lens
      lens.configured?.should be_false
      lens.predicate.should be_nil
      Gori::QL.parse("scope:in", scope: lens).sql.should eq("(0)")
      Gori::QL.parse("scope:out", scope: lens).sql.should eq("(0)")
    end
  end

  # The class form, for a caller holding only a store (`Colormarker`, the one-shot CLI/MCP
  # surfaces). Reads the rules where they LIVE, so it cannot answer about a stale snapshot.
  it "Scope.ql_lens(store) reads the rules out of the store" do
    with_store do |store|
      Gori::Scope.ql_lens(store).configured?.should be_false
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "acme.test")
      Gori::Scope.ql_lens(store).predicate.should eq(scope.filter(force: true))
    end
  end

  it "active? counts ANY rule and excludes-only emits (1 AND NOT (...)), never NOT ()" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.add("exclude", "host", "cdn.test")
      scope.enable
      scope.active?.should be_true # an exclude alone is active (Burp excludes-only)
      f = scope.filter
      f.sql.should start_with("(1 AND NOT (")
      f.sql.should_not contain("NOT ()")
    end
  end

  it "host_in_scope? + configured? evaluate the rules regardless of the enabled flag" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.configured?.should be_false
      scope.host_in_scope?("acme.test").should be_false # no rules → nothing to mark

      scope.add("include", "host", "acme.test")
      scope.active?.should be_false # configured but the lens is OFF…
      scope.configured?.should be_true
      scope.host_in_scope?("acme.test").should be_true     # …marking still works
      scope.host_in_scope?("api.acme.test").should be_true # subdomain
      scope.host_in_scope?("other.test").should be_false

      scope.add("exclude", "host", "internal.acme.test")
      scope.host_in_scope?("internal.acme.test").should be_false # host exclude carves out
    end
  end

  # matches_url? is the Probe Active gate: include rules define the probe target set
  # even when the `s` display lens is off (in_scope_url? is permissive when inactive).
  it "matches_url? evaluates include rules with the lens off; false without includes" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.matches_url?(url_of("https", "xss-game.appspot.com", "/level1/frame?query=12"),
        "xss-game.appspot.com").should be_false # no rules

      # Excludes-only is a valid DISPLAY filter but must NOT arm Active (would probe everything).
      scope.add("exclude", "host", "cdn.test")
      scope.matches_url?(url_of("https", "acme.test", "/"), "acme.test").should be_false

      scope.add("include", "host", "xss-game.appspot.com")
      scope.active?.should be_false # lens OFF
      # in_scope_url? is permissive when inactive (intercept/display semantics)…
      scope.in_scope_url?(url_of("https", "other.test", "/"), "other.test").should be_true
      # …but matches_url? still applies the include rules (Active probe semantics).
      scope.matches_url?(url_of("https", "xss-game.appspot.com", "/level1/frame?query=12"),
        "xss-game.appspot.com").should be_true
      scope.matches_url?(url_of("https", "other.test", "/"), "other.test").should be_false
      scope.matches_url?(url_of("https", "cdn.test", "/"), "cdn.test").should be_false # exclude

      scope.enable
      scope.matches_url?(url_of("https", "xss-game.appspot.com", "/x"),
        "xss-game.appspot.com").should be_true
      scope.in_scope_url?(url_of("https", "xss-game.appspot.com", "/x"),
        "xss-game.appspot.com").should be_true # agrees when lens is on
    end
  end

  it "host include matches host + subdomain; a host exclude carves out" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "acme.test")
      scope.add("exclude", "host", "internal.acme.test")
      scope.enable
      scope.in_scope_url?(url_of("https", "acme.test", "/"), "acme.test").should be_true
      scope.in_scope_url?(url_of("https", "api.acme.test", "/x"), "api.acme.test").should be_true
      scope.in_scope_url?(url_of("https", "internal.acme.test", "/x"), "internal.acme.test").should be_false
      scope.in_scope_url?(url_of("https", "other.test", "/"), "other.test").should be_false
    end
  end

  it "empty includes + one exclude ⇒ everything except the excluded (Burp excludes-only)" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.add("exclude", "host", "cdn.test")
      scope.enable
      scope.in_scope_url?(url_of("https", "api.acme.test", "/x"), "api.acme.test").should be_true
      scope.in_scope_url?(url_of("https", "cdn.test", "/y"), "cdn.test").should be_false
    end
  end

  it "string include matches the FULL url (case-insensitive), not just the host" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.add("include", "string", "/ADMIN")
      scope.enable
      scope.in_scope_url?(url_of("https", "x.test", "/admin/users"), "x.test").should be_true
      scope.in_scope_url?(url_of("https", "x.test", "/public"), "x.test").should be_false
    end
  end

  it "regex include is case-SENSITIVE by default; inline (?i) opts in" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.add("include", "regex", "/API/v\\d")
      scope.enable
      scope.in_scope_url?(url_of("https", "x.test", "/API/v2"), "x.test").should be_true
      scope.in_scope_url?(url_of("https", "x.test", "/api/v2"), "x.test").should be_false

      scope2 = Gori::Scope.load(store) # fresh
      scope2.add("include", "regex", "(?i)/api/v\\d")
      scope2.enable
      scope2.in_scope_url?(url_of("https", "x.test", "/API/v2"), "x.test").should be_true
    end
  end

  it "rejects an invalid regex at add (never persisted) and never raises while matching" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.add("include", "regex", "(unterminated").should be_false
      store.scope_rules.should be_empty
      # A Rule built directly from a bad pattern degrades to never-match, no raise.
      bad = Gori::Scope::Rule.new(1_i64, "include", "regex", "(unterminated")
      bad.matches?("https://x.test/y", "x.test").should be_false
    end
  end

  # A target padded past PCRE2's JIT stack made the match raise, and the rescue read it as "no
  # match": an exclude that cannot finish must still exclude (fail closed), an include must not.
  it "fails closed when a regex rule cannot finish matching" do
    url = "https://x.test/" + "ab" * 40_000 + "!"
    Gori::Scope::Rule.new(1_i64, "exclude", "regex", "/(?:a|b)*!").matches?(url, "x.test").should be_true
    Gori::Scope::Rule.new(2_i64, "include", "regex", "/(?:a|b)*!").matches?(url, "x.test").should be_false
  end

  # The bare-host suggestion split the pattern on a PCRE2 regex, which RAISES on a subject that
  # is not UTF-8: `gori run project scope add --pattern $'http://h/\xff'` printed a backtrace
  # out of `main`, and MCP add_scope_rule answered INTERNAL instead of the refusal.
  it "refuses a URL-shaped host pattern carrying a non-UTF-8 byte instead of raising" do
    pattern = String.new("http://127.0.0.1/".to_slice + Bytes[0xff])
    err = Gori::Scope.validation_error("host", pattern).not_nil!
    err.should contain("bare host")
    err.should contain("127.0.0.1")
  end

  it "rejects a host pattern carrying a port at add/update (never stored; points at the bare host)" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      # A host rule matches the bare host on ANY port, so a :PORT can never match → reject.
      Gori::Scope.valid?("host", "127.0.0.1:9091").should be_false
      err = Gori::Scope.validation_error("host", "127.0.0.1:9091").not_nil!
      err.should contain("port")
      err.should contain("127.0.0.1") # bare-host suggestion (port stripped)
      err.should_not contain("9091")

      # A bracketed IPv6 + port is rejected too, and the suggestion points at the BARE
      # stored form ("::1"), NOT the bracketed one — following the old bracketed advice
      # produced a rule that could never match the bare host the tunnel path stores.
      err6 = Gori::Scope.validation_error("host", "[::1]:9091").not_nil!
      err6.should contain("::1")
      err6.should_not contain("[::1]") # bare form recommended, not bracketed
      err6.should_not contain("9091")

      scope.add("include", "host", "127.0.0.1:9091").should be_false
      store.scope_rules.should be_empty

      # An existing bare-host rule cannot be EDITED into a port'd one either.
      scope.add("include", "host", "acme.test").should be_true
      id = scope.rules.first.id
      scope.update(id, "include", "host", "acme.test:8080").should be_false
      scope.rules.first.pattern.should eq("acme.test") # unchanged

      # Bare host + bare IPv6 stay valid; only host-type is porting-checked.
      Gori::Scope.valid?("host", "127.0.0.1").should be_true
      Gori::Scope.valid?("host", "::1").should be_true # bare IPv6, colons ≠ port
      Gori::Scope.valid?("host", "fe80::1").should be_true
      Gori::Scope.valid?("host", "[::1]:9091").should be_false # bracketed IPv6 + port
      Gori::Scope.valid?("host", "[::1]").should be_true
      Gori::Scope.valid?("host", "*.acme.test:8080").should be_false # host glob + port
      Gori::Scope.valid?("string", "acme.test:8080").should be_true  # port fine in string/regex
      Gori::Scope.valid?("regex", ":8080$").should be_true
    end
  end

  # Any page can make the browser ask for `http://*/` or `http://com/`, and "Add host to scope"
  # takes the host of a captured flow.
  it "tells a captured host that would let in more than itself" do
    Gori::Scope.captured_host_rule?("api.acme.test").should be_true
    Gori::Scope.captured_host_rule?("[::1]").should be_true
    ["*", "*.com", "", "a/b"].each { |host| Gori::Scope.captured_host_rule?(host).should be_false }
    ["com", "COM.", "intranet"].each { |host| Gori::Scope.one_label?(host).should be_true }
    ["acme.test", "localhost", "127.0.0.1", "2130706433", "[::1]"].each { |host| Gori::Scope.one_label?(host).should be_false }
  end

  # `validation_error`'s `case match_type` had no `else`, so an unrecognised type returned nil
  # and `valid?` said yes — `Scope#add` stored it and `Rule#matches?` (whose own case DOES end
  # in `else false`) then never matched it. The dangerous direction is EXCLUDE: a typo'd
  # `exclude strng logout` sat in the operator's listed scope and excluded nothing, which is
  # fail-OPEN, and is exactly the "silent dead rule" the host:port check above exists to stop.
  # Every write path validates membership itself today, so this is the guarantee
  # `validation_error`'s own doc already claimed rather than a live hole being closed.
  it "refuses a match_type outside TYPES instead of storing a rule that can never match" do
    Gori::Scope.valid?("strng", "logout").should be_false
    Gori::Scope.validation_error("strng", "logout").not_nil!
      .should contain("unknown match type")
    # …and it names what IS accepted, so the message is actionable.
    Gori::Scope::TYPES.each do |t|
      Gori::Scope.validation_error("strng", "x").not_nil!.should contain(t)
    end
    # All three real types still pass through untouched.
    Gori::Scope.valid?("host", "acme.test").should be_true
    Gori::Scope.valid?("string", "logout").should be_true
    Gori::Scope.valid?("regex", "^/api/").should be_true
  end

  it "says why a regex rule does not compile" do
    Gori::Scope.validation_error("regex", "(abc").not_nil!
      .should match(/\Ainvalid regex \(failed to compile: .*missing closing parenthesis/)
  end

  it "keeps a dead-on-arrival exclude rule out of the store" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.add("exclude", "strng", "logout").should be_false
      scope.rules.should be_empty
      # The correctly-spelled rule is unaffected.
      scope.add("exclude", "string", "logout").should be_true
      scope.rules.map(&.match_type).should eq(["string"])
    end
  end

  it "normalizes IPv6 brackets so [::1] and ::1 match a host rule interchangeably" do
    # The CONNECT/tunnel path (the dominant HTTPS-MITM case) stores the flow host bare,
    # so a bracketed rule (the form the old suggestion recommended) must still match it —
    # and a bare rule must match a bracketed flow host.
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "[::1]").should be_true # bracketed rule
      scope.host_in_scope?("::1").should be_true           # matches the bare stored host
      scope.host_in_scope?("::2").should be_false          # negative control (still precise)
    end

    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "::1").should be_true # bare rule
      scope.host_in_scope?("[::1]").should be_true       # matches a bracketed flow host
    end
  end

  it "treats LIKE metacharacters in a string rule as literal (ESCAPE)" do
    with_store do |store|
      capture(store, "x.test", "/a%b")
      capture(store, "x.test", "/axxb")
      scope = Gori::Scope.load(store)
      scope.add("include", "string", "/a%b")
      scope.enable
      hosts_targets = store.search(scope.filter, 50).map { |r| r.target }
      hosts_targets.should contain("/a%b")
      hosts_targets.should_not contain("/axxb") # % is literal, not a wildcard
    end
  end

  it "escapes LIKE metacharacters in a host subdomain rule (parity with literal in-memory match)" do
    with_store do |store|
      capture(store, "sub.a_b.test", "/") # literal underscore host
      capture(store, "sub.aYb.test", "/") # would match if `_` were a wildcard
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "a_b.test")
      scope.enable
      store.search(scope.filter, 50).map(&.host).sort.should eq(["sub.a_b.test"]) # `_` literal, not wildcard
      scope.in_scope_url?(url_of("https", "sub.aYb.test", "/"), "sub.aYb.test").should be_false
    end
  end

  # `Rule#host_match?` peels a surrounding bracket pair off the FLOW HOST as well as off the
  # pattern; `host_cond` peeled the pattern only. A plain-HTTP forward-proxy request to an
  # IPv6 literal is captured with host `[::1]` (resolve_forward → URI#host, stored verbatim by
  # FlowMapper), so it was in scope at EVERY live gate while the SQL lens hid it — and there
  # was no pattern that could reach it, since `[::1]` is bared to `::1` on the way in too.
  it "SQL filter reaches a BRACKETED IPv6 flow host, like every live gate does" do
    with_store do |store|
      capture(store, "[::1]", "/admin")
      capture(store, "::1", "/admin") # the bare form the CONNECT/tunnel path stores

      scope = Gori::Scope.load(store)
      scope.add("include", "host", "::1")
      scope.enable

      store.search(scope.filter, 50).map(&.host).sort.should eq(["::1", "[::1]"])
      scope.in_scope_url?(url_of("http", "[::1]", "/admin"), "[::1]").should be_true
      # …and a BRACKETED pattern reaches both spellings too (it is bared on the way in).
      scope2 = Gori::Scope.load(store)
      scope2.rules.each { |r| scope2.remove(r.id) }
      scope2.add("include", "host", "[::1]")
      scope2.enable
      store.search(scope2.filter, 50).map(&.host).sort.should eq(["::1", "[::1]"])
    end
  end

  # A TRAILING ROOT DOT is the same name to every resolver and reaches the store verbatim —
  # gori captures the `Host:` bytes, and a browser sends the dot when the user types one. The
  # dialect folds it now, so the SQL lens has to fold it in the same place or a flow is in
  # scope at every live gate and hidden from History (the failure the bracket example below
  # pins, one spelling over).
  it "SQL filter reaches a trailing-root-dot flow host, like every live gate does" do
    with_store do |store|
      flows = [{"acme.test.", "/a"}, {"api.acme.test.", "/b"}, {"acme.test", "/c"},
               {"other.test.", "/d"}]
      flows.each { |(h, t)| capture(store, h, t) }

      scope = Gori::Scope.load(store)
      scope.add("include", "host", "acme.test")
      scope.enable

      sql = store.search(scope.filter, 50).map(&.host).sort!
      mem = flows.select { |(h, t)| scope.in_scope_url?(url_of("http", h, t), h) }.map(&.[0]).sort!
      sql.should eq(mem)
      mem.should eq(["acme.test", "acme.test.", "api.acme.test."])
    end
  end

  # The EXCLUDE direction is the one that matters: a carve-out an operator wrote to keep a
  # host OUT stopped holding for the dotted spelling, so the request reached the origin under
  # a Sandbox that had been told not to allow it.
  it "an EXCLUDE host rule covers the trailing-root-dot spelling too" do
    with_store do |store|
      flows = [{"prod.corp", "/x"}, {"prod.corp.", "/x"}, {"stage.corp", "/x"}]
      flows.each { |(h, t)| capture(store, h, t) }

      scope = Gori::Scope.load(store)
      scope.add("include", "string", "corp") # a URL include the dotted host still matches
      scope.add("exclude", "host", "prod.corp")
      scope.enable

      sql = store.search(scope.filter, 50).map(&.host).sort!
      mem = flows.select { |(h, t)| scope.in_scope_url?(url_of("http", h, t), h) }.map(&.[0]).sort!
      sql.should eq(mem)
      mem.should eq(["stage.corp"])
      scope.excluded?(url_of("http", "prod.corp.", "/x"), "prod.corp.").should be_true
    end
  end

  # A PATTERN carrying the dot was the mirror: storable, and matching nothing at all.
  it "a host rule typed WITH the root dot is not a dead rule" do
    with_store do |store|
      flows = [{"acme.test", "/a"}, {"api.acme.test", "/b"}, {"other.test", "/c"}]
      flows.each { |(h, t)| capture(store, h, t) }

      scope = Gori::Scope.load(store)
      scope.add("include", "host", "acme.test.")
      scope.enable

      sql = store.search(scope.filter, 50).map(&.host).sort!
      mem = flows.select { |(h, t)| scope.in_scope_url?(url_of("http", h, t), h) }.map(&.[0]).sort!
      sql.should eq(mem)
      mem.should eq(["acme.test", "api.acme.test"])
    end
  end

  # A half-bracketed oddity must peel the same on both sides — the reason HOST_BARE is the
  # pair test and not `trim(host, '[]')`, which would have peeled one and left the other.
  it "peels a bracket pair the way HostPattern.bare does, not one bracket at a time" do
    with_store do |store|
      capture(store, "[::1", "/x")
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "::1")
      scope.enable
      store.search(scope.filter, 50).map(&.host).should be_empty
      scope.in_scope_url?(url_of("http", "[::1", "/x"), "[::1").should be_false
    end
  end

  # A bracketed IPv6 glob used to be read as a character class by `File.match?` and matched
  # nothing, so as an EXCLUDE it let the whole range through. It now matches the bare hosts, and
  # the SQL lens (which routes it through the same `HostPattern::Compiled`) agrees.
  it "SQL filter agrees with in_scope_url? on a BRACKETED host glob, and the glob matches" do
    with_store do |store|
      flows = [{"2001:db8::2", "/x"}, {"[2001:db8::1]", "/x"}, {"2001:db9::1", "/x"}]
      flows.each { |(h, t)| capture(store, h, t) }

      scope = Gori::Scope.load(store)
      Gori::Scope.valid?("host", "[2001:db8::*]").should be_true
      scope.add("include", "host", "*")
      scope.add("exclude", "host", "[2001:db8::*]")
      scope.enable

      sql = store.search(scope.filter, 50).map(&.host).sort
      mem = flows.select { |(h, t)| scope.in_scope_url?(url_of("http", h, t), h) }.map(&.[0]).sort
      sql.should eq(mem)
      mem.should eq(["2001:db9::1"])
    end
  end

  # Crystal's `File.match?` reads `{a,b}` as brace alternation; SQLite's GLOB reads the braces
  # literally. The include direction hid three matching hosts from History; the EXCLUDE
  # direction was worse — it carved out nothing in SQL, so out-of-scope hosts stayed listed.
  it "SQL filter agrees with in_scope_url? on a brace-alternation host glob" do
    with_store do |store|
      flows = [{"api.acme.test", "/x"}, {"api.acme.dev", "/x"}, {"api.acme.org", "/x"}]
      flows.each { |(h, t)| capture(store, h, t) }

      scope = Gori::Scope.load(store)
      scope.add("include", "host", "*.acme.{test,dev}")
      scope.enable

      sql = store.search(scope.filter, 50).map(&.host).sort
      mem = flows.select { |(h, t)| scope.in_scope_url?(url_of("http", h, t), h) }.map(&.[0]).sort
      sql.should eq(mem)
      mem.should eq(["api.acme.dev", "api.acme.test"])
    end
  end

  it "SQL filter agrees with in_scope_url? on a brace-alternation host EXCLUDE" do
    with_store do |store|
      flows = [{"api.acme.test", "/x"}, {"secret.corp.test", "/x"}]
      flows.each { |(h, t)| capture(store, h, t) }

      scope = Gori::Scope.load(store)
      scope.add("include", "host", "test")
      scope.add("exclude", "host", "*.{corp,internal}.test")
      scope.enable

      sql = store.search(scope.filter, 50).map(&.host).sort
      mem = flows.select { |(h, t)| scope.in_scope_url?(url_of("http", h, t), h) }.map(&.[0]).sort
      sql.should eq(mem)
      mem.should eq(["api.acme.test"]) # the exclude carves out in SQL too, not just in memory
    end
  end

  # SQLite's built-in `lower()` folds ASCII only; Crystal's `String#downcase` folds all of
  # Unicode. Both rule kinds that case-fold were affected.
  it "SQL filter agrees with in_scope_url? on a non-ASCII string rule" do
    with_store do |store|
      capture(store, "acme.test", "/Über")
      scope = Gori::Scope.load(store)
      scope.add("include", "string", "/über")
      scope.enable
      store.search(scope.filter, 50).map(&.target).should eq(["/Über"])
      scope.in_scope_url?(url_of("http", "acme.test", "/Über"), "acme.test").should be_true
    end
  end

  it "SQL filter agrees with in_scope_url? on a non-ASCII host rule" do
    with_store do |store|
      capture(store, "ÄCME.test", "/x")
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "äcme.test")
      scope.enable
      store.search(scope.filter, 50).map(&.host).should eq(["ÄCME.test"])
      scope.in_scope_url?(url_of("http", "ÄCME.test", "/x"), "ÄCME.test").should be_true
    end
  end

  # The string arm no longer builds a LIKE pattern, so the % / _ literalness it used to get
  # from QL.like has to come from the substring match itself.
  it "keeps % and _ literal in a string rule now that it matches by substring" do
    with_store do |store|
      capture(store, "x.test", "/a%b")
      capture(store, "x.test", "/axxb")
      capture(store, "x.test", "/a_b")
      capture(store, "x.test", "/aYb")
      scope = Gori::Scope.load(store)
      scope.add("include", "string", "/a%b")
      scope.add("include", "string", "/a_b")
      scope.enable
      store.search(scope.filter, 50).map(&.target).sort.should eq(["/a%b", "/a_b"])
    end
  end

  it "refuses a rule whose kind is neither include nor exclude" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      # Neither include? nor exclude?: it would be counted by `size` and drawn in the SCOPE
      # card while matches_url_unlocked? read ZERO includes and passed everything.
      scope.add("Include", "host", "acme.test").should be_false
      scope.rules.should be_empty
      scope.add("include", "host", "acme.test").should be_true
      id = scope.rules.first.id
      scope.update(id, "EXCLUDE", "host", "acme.test").should be_false
      scope.rules.first.kind.should eq("include")
    end
  end

  it "SQL filter agrees with in_scope_url? when an EXCLUDE rule was stored before the INCLUDE" do
    # #filter emits placeholders include-first, exclude-second, but used to bind values in
    # rule-id order. Add the exclude first and the two orders diverge: the include's `?`
    # takes the exclude's pattern and vice versa, so History/Sitemap silently show a
    # different set than in_scope_url? computes. Rule ORDER, not rule content, is the
    # trigger — the existing parity test above adds its include first and cannot see it.
    with_store do |store|
      flows = [
        {"https", "api.acme.test", "/v1/users"},
        {"https", "api.acme.test", "/static/app.js"},
        {"https", "other.test", "/v1/users"},
      ]
      flows.each { |(sc, h, t)| capture(store, h, t, sc) }

      scope = Gori::Scope.load(store)
      scope.add("exclude", "string", "/static/") # exclude FIRST — lower rule id
      scope.add("include", "host", "acme.test")
      scope.enable

      sql_set = store.search(scope.filter, 50).map { |r| {r.scheme, r.host, r.target} }.to_set
      mem_set = flows.select { |(sc, h, t)| scope.in_scope_url?(url_of(sc, h, t), h) }
        .map { |(sc, h, t)| {sc, h, t} }.to_set
      sql_set.should eq(mem_set)
      mem_set.should eq([{"https", "api.acme.test", "/v1/users"}].to_set)
    end
  end

  it "SQL filter agrees with in_scope_url? over Store#search (host/string/regex, incl/excl)" do
    with_store do |store|
      flows = [
        {"https", "api.acme.test", "/v1/users"},
        {"https", "api.acme.test", "/static/app.js"},
        {"https", "www.acme.test", "/login"},
        {"http", "cdn.acme.test", "/img/a.png"},
        {"https", "other.test", "/v1/users"},
      ]
      flows.each { |(sc, h, t)| capture(store, h, t, sc) }

      scope = Gori::Scope.load(store)
      scope.add("include", "host", "acme.test")  # the *.acme.test family
      scope.add("exclude", "string", "/static/") # carve out static
      scope.add("exclude", "regex", "\\.png$")   # carve out images
      scope.enable

      sql_set = store.search(scope.filter, 50).map { |r| {r.scheme, r.host, r.target} }.to_set
      mem_set = flows.select { |(sc, h, t)| scope.in_scope_url?(url_of(sc, h, t), h) }
        .map { |(sc, h, t)| {sc, h, t} }.to_set
      sql_set.should eq(mem_set)
      # sanity: the /v1/users + /login under acme.test survive; static/png/other.test don't
      mem_set.should eq([
        {"https", "api.acme.test", "/v1/users"},
        {"https", "www.acme.test", "/login"},
      ].to_set)
    end
  end

  # A stored `target` that already starts with "http://"/"https://" is an ABSOLUTE-FORM
  # capture — the wire shape a plain-HTTP forward-proxy request arrives in (curl -x
  # http://proxy http://site/path, or any client proxying a non-TLS site). The SQL
  # URL_EXPR must recognise it instead of re-prepending scheme://host (which would
  # double it into "http://hosthttp://host/path" and break an anchored/exact-match rule).
  it "SQL filter matches an absolute-form-captured target against an anchored regex include" do
    with_store do |store|
      capture(store, "acme.test", "http://acme.test/dashboard", "http") # absolute-form
      capture(store, "acme.test", "/dashboard", "http")                 # origin-form, same logical endpoint

      scope = Gori::Scope.load(store)
      scope.add("include", "regex", "^http://acme\\.test/")
      scope.enable

      rows = store.search(scope.filter, 50).map { |r| r.target }
      rows.should contain("http://acme.test/dashboard")
      rows.should contain("/dashboard")
    end
  end

  # #884. The live gate and the History lens are promised to be the same rule, and the port is
  # where they both used to lose the TLS half: a CONNECT-tunnelled flow is stored origin-form,
  # so URL_EXPR rebuilt a port-FREE url and a `:19316` rule matched only the plaintext row.
  it "SQL filter matches a port rule on the origin-form (tunnelled) capture too" do
    with_store do |store|
      # same origin, same port, the two wire shapes gori captures
      store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "http", host: "127.0.0.1", port: 19316, method: "GET",
        target: "http://127.0.0.1:19316/x", http_version: "HTTP/1.1",
        head: "GET http://127.0.0.1:19316/x HTTP/1.1\r\n\r\n".to_slice, body: nil,
        source: Gori::FlowSource::Kind::Proxy))
      store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 2_i64, scheme: "https", host: "127.0.0.1", port: 19316, method: "GET",
        target: "/x", http_version: "HTTP/1.1",
        head: "GET /x HTTP/1.1\r\n\r\n".to_slice, body: nil,
        source: Gori::FlowSource::Kind::Proxy))

      scope = Gori::Scope.load(store)
      scope.add("include", "host", "127.0.0.1")
      scope.add("exclude", "string", ":19316")
      scope.enable

      store.search(scope.filter, 50).should be_empty

      # ...and the live gate agrees with the lens, which is the whole promise of one rule.
      scope.excluded?(Gori::Url.request_url("https", "127.0.0.1", "/x", 19316), "127.0.0.1")
        .should be_true
    end
  end

  # The live gate asks an EXCLUDE about the port-free url as well as the ported one, so a
  # carve-out written without a port still removes the same path on :8443 from the lens.
  it "SQL filter applies a port-free exclude to a non-default-port flow, like the live gate" do
    with_store do |store|
      {"/logout", "/admin"}.each do |target|
        store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_i64, scheme: "https", host: "acme.test", port: 8443, method: "GET",
          target: target, http_version: "HTTP/1.1",
          head: "GET #{target} HTTP/1.1\r\n\r\n".to_slice, body: nil,
          source: Gori::FlowSource::Kind::Proxy))
      end
      capture(store, "acme.test", "/home", "https")

      scope = Gori::Scope.load(store)
      scope.add("include", "host", "acme.test")
      scope.add("exclude", "string", "acme.test/logout")
      scope.add("exclude", "regex", "^https://acme\\.test/admin$")
      scope.enable

      store.search(scope.filter, 50).map(&.target).should eq(["/home"])
      {"/logout", "/admin"}.each do |target|
        scope.excluded?(Gori::Scope.request_url("https", "acme.test", target), "acme.test").should be_true
      end
    end
  end

  it "SQL filter recognises an UPPERCASE-scheme absolute-form target as absolute-form too" do
    with_store do |store|
      # RFC 3986 §3.1: URI schemes are case-insensitive. A case-SENSITIVE absolute-form
      # check would fall through to the ELSE branch here and double this into
      # "http://acme.testHTTP://acme.test/dashboard", which this anchored, case-sensitive
      # regex (matching only the un-doubled exact string) would never match.
      capture(store, "acme.test", "HTTP://acme.test/dashboard", "http")

      scope = Gori::Scope.load(store)
      scope.add("include", "regex", "^HTTP://acme\\.test/dashboard$")
      scope.enable

      store.search(scope.filter, 50).map(&.target).should contain("HTTP://acme.test/dashboard")
    end
  end

  it "may_match_host? is conservative for the Tunnel (host gate, pre-request)" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "acme.test")
      scope.add("include", "regex", "/secret") # a url-level include
      scope.add("exclude", "host", "cdn.acme.test")
      scope.add("exclude", "regex", "/private") # a url-level exclude
      scope.enable

      # a matching host exclude fully removes the host even though a url-include exists
      scope.may_match_host?("cdn.acme.test").should be_false
      # a host-include matches → in
      scope.may_match_host?("api.acme.test").should be_true
      # a url-level include exists, so even a non-host-include host can't be ruled out
      scope.may_match_host?("random.test").should be_true
      # url-level excludes never remove a whole host
      scope.may_match_host?("acme.test").should be_true
    end
  end

  it "tolerates a malformed glob instead of raising (would drop proxy connections)" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "*.acme[.test") # unterminated set — File.match? would raise
      scope.add("include", "host", "good.test")
      scope.enable
      scope.in_scope_url?(url_of("https", "x.acme.test", "/"), "x.acme.test").should be_false
      scope.in_scope_url?(url_of("https", "good.test", "/"), "good.test").should be_true
    end
  end

  it "persists rules (kind/type/pattern) + enabled across reload, dedupes the triple" do
    with_store do |store|
      s1 = Gori::Scope.load(store)
      s1.add("include", "host", "acme.test")
      s1.add("exclude", "regex", "\\.png$")
      s1.add("include", "host", "acme.test").should be_false # duplicate triple
      s1.enable
      s2 = Gori::Scope.load(store)
      s2.rules.map { |r| {r.kind, r.match_type, r.pattern} }.should eq([
        {"include", "host", "acme.test"},
        {"exclude", "regex", "\\.png$"},
      ])
      s2.enabled?.should be_true

      # remove by id
      first = s2.rules.first.id
      s2.remove(first)
      Gori::Scope.load(store).rules.map(&.pattern).should eq(["\\.png$"])
    end
  end

  # #1693: the duplicate question the CLI and MCP ask before `add`/`update`, whose one `false`
  # cannot tell a duplicate from a busy store. `except` is the rule being edited.
  it "find_rule names the rule holding a triple, other than the one being edited" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "acme.test").should be_true
      rule = scope.rules.first
      scope.find_rule("include", "host", " acme.test ").try(&.id).should eq(rule.id) # stripped like `add`
      scope.find_rule("exclude", "host", "acme.test").should be_nil
      scope.find_rule("include", "host", "acme.test", except: rule.id).should be_nil
    end
  end

  it "reload picks up an external scope edit on the SAME live instance (Sitemap's data_version " \
     "poll / headless capture's periodic reload)" do
    with_store do |store|
      # `live` stands in for the Scope object a Session hands to the Sitemap/Interceptor/
      # Sandbox gate — held for a while, never re-`load`ed. `editor` stands in for a
      # separate `gori run project scope add/rm` process (or another instance's TUI)
      # writing to the SAME store.
      live = Gori::Scope.load(store)
      live.host_in_scope?("acme.test").should be_false # no rules yet → nothing to mark

      editor = Gori::Scope.load(store)
      editor.add("include", "host", "acme.test")

      # the external add is invisible to `live` until it reloads
      live.host_in_scope?("acme.test").should be_false
      live.configured?.should be_false

      live.reload
      live.configured?.should be_true
      live.host_in_scope?("acme.test").should be_true

      # removing externally is picked up the same way
      id = live.rules.first.id
      editor.remove(id)
      live.host_in_scope?("acme.test").should be_true # still stale
      live.reload
      live.host_in_scope?("acme.test").should be_false
      live.configured?.should be_false
    end
  end

  it "reload picks up an external enabled/sandbox flag flip alongside rule edits" do
    with_store do |store|
      live = Gori::Scope.load(store)
      live.enabled?.should be_false
      live.sandbox?.should be_false

      editor = Gori::Scope.load(store)
      editor.add("include", "host", "acme.test")
      editor.enable
      editor.enable_sandbox

      live.enabled?.should be_false # stale
      live.sandbox?.should be_false
      live.reload
      live.enabled?.should be_true
      live.sandbox?.should be_true
      live.active?.should be_true

      editor.disable_sandbox
      editor.disable
      live.sandbox?.should be_true # still stale
      live.reload
      live.enabled?.should be_false
      live.sandbox?.should be_false
    end
  end

  it "migrates pre-V13 bare host patterns to include/host rows" do
    with_store do |store|
      store.add_scope_rule("include", "host", "legacy.test")
      Gori::Scope.load(store).rules.map { |r| {r.kind, r.match_type, r.pattern} }
        .should eq([{"include", "host", "legacy.test"}])
    end
  end

  describe "sandbox (hard block gate)" do
    it "is off by default and never blocks while off" do
      with_store do |store|
        scope = Gori::Scope.load(store)
        scope.sandbox?.should be_false
        scope.add("include", "host", "acme.test")
        # Off ⇒ even an out-of-scope url is NOT blocked (the sandbox does nothing).
        scope.sandbox_blocks?(url_of("https", "evil.test", "/"), "evil.test").should be_false
        scope.sandbox_blocks_host?("evil.test").should be_false
      end
    end

    it "on with NO include rules blocks EVERYTHING (empty allowlist is not allow-all)" do
      with_store do |store|
        scope = Gori::Scope.load(store)
        scope.enable_sandbox
        scope.sandbox_blocks?(url_of("https", "anything.test", "/"), "anything.test").should be_true
        scope.sandbox_blocks_host?("anything.test").should be_true
        # An EXCLUDES-only scope is still not an allowlist ⇒ still blocks all (unlike the Burp lens).
        scope.add("exclude", "host", "ads.test")
        scope.sandbox_blocks?(url_of("https", "acme.test", "/"), "acme.test").should be_true
      end
    end

    it "on allows only what the scope includes and blocks the rest" do
      with_store do |store|
        scope = Gori::Scope.load(store)
        scope.add("include", "host", "acme.test")
        scope.enable_sandbox
        scope.sandbox_blocks?(url_of("https", "api.acme.test", "/x"), "api.acme.test").should be_false
        scope.sandbox_blocks?(url_of("https", "evil.test", "/x"), "evil.test").should be_true
      end
    end

    it "on honours excludes (an included host with an excluded path is blocked)" do
      with_store do |store|
        scope = Gori::Scope.load(store)
        scope.add("include", "host", "acme.test")
        scope.add("exclude", "string", "/logout")
        scope.enable_sandbox
        scope.sandbox_blocks?(url_of("https", "acme.test", "/home"), "acme.test").should be_false
        scope.sandbox_blocks?(url_of("https", "acme.test", "/logout"), "acme.test").should be_true
      end
    end

    it "is INDEPENDENT of the display lens (blocks with lens off; off never blocks with lens on)" do
      with_store do |store|
        scope = Gori::Scope.load(store)
        scope.add("include", "host", "acme.test")
        # Sandbox on, lens OFF ⇒ still blocks out-of-scope.
        scope.enable_sandbox
        scope.enabled?.should be_false
        scope.sandbox_blocks?(url_of("https", "evil.test", "/"), "evil.test").should be_true
        # Sandbox off, lens ON ⇒ never blocks.
        scope.disable_sandbox
        scope.enable
        scope.sandbox_blocks?(url_of("https", "evil.test", "/"), "evil.test").should be_false
      end
    end

    it "host-gate is conservative: a url-level include keeps every host tunnellable" do
      with_store do |store|
        scope = Gori::Scope.load(store)
        scope.add("include", "string", "/admin") # url-level: path unknown at CONNECT
        scope.enable_sandbox
        # Can't rule out ANY host at the host level (some path might match), so don't block the tunnel.
        scope.sandbox_blocks_host?("evil.test").should be_false
        # But the precise per-request gate still blocks the non-matching path.
        scope.sandbox_blocks?(url_of("https", "evil.test", "/public"), "evil.test").should be_true
        scope.sandbox_blocks?(url_of("https", "evil.test", "/admin"), "evil.test").should be_false
      end
    end

    it "host-gate blocks a host that host-includes rule out, and a host-excluded one" do
      with_store do |store|
        scope = Gori::Scope.load(store)
        scope.add("include", "host", "acme.test")
        scope.enable_sandbox
        scope.sandbox_blocks_host?("acme.test").should be_false     # included
        scope.sandbox_blocks_host?("api.acme.test").should be_false # subdomain of an include
        scope.sandbox_blocks_host?("evil.test").should be_true      # no include covers it
        scope.add("exclude", "host", "cdn.acme.test")
        scope.sandbox_blocks_host?("cdn.acme.test").should be_true # host-level exclude
      end
    end

    it "persists the sandbox flag across reload, independently of the lens flag" do
      with_store do |store|
        s1 = Gori::Scope.load(store)
        s1.enable_sandbox
        s1.enabled?.should be_false
        Gori::Scope.load(store).sandbox?.should be_true
        # toggle back off
        s2 = Gori::Scope.load(store)
        s2.toggle_sandbox
        s2.sandbox?.should be_false
        Gori::Scope.load(store).sandbox?.should be_false
      end
    end

    it "include_count reflects only include rules (drives the guidance note)" do
      with_store do |store|
        scope = Gori::Scope.load(store)
        scope.include_count.should eq(0)
        scope.add("include", "host", "acme.test")
        scope.add("exclude", "host", "ads.test")
        scope.add("include", "string", "/api")
        scope.include_count.should eq(2)
      end
    end
  end
end

# A `host` rule folds the host (case, root dot); a `string`/`regex` rule reads the url, which
# carries the host as typed. The EXCLUDE side is asked of the folded spelling too, so a
# carve-out cannot be dodged by re-spelling the host a host include still admits.
describe "Gori::Scope url-level excludes and the host's spelling" do
  it "holds a string and a regex exclude against a re-cased or root-dotted host" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "acme.test").should be_true
      scope.add("exclude", "string", "acme.test/admin").should be_true
      scope.add("exclude", "regex", "^https://acme\\.test/internal").should be_true
      scope.enable
      scope.enable_sandbox
      ["https://acme.test./admin", "https://ACME.test/admin", "https://acme.test/internal",
       "https://ACME.test/internal", "https://acme.test./internal", "https://Acme.Test../admin",
       "http://u@ACME.test./admin"].each do |url|
        host = url.split("://")[1].split('/')[0].split('@').last.split(':')[0]
        scope.excluded?(url, host).should be_true
        scope.in_scope_url?(url, host).should be_false
        scope.matches_url?(url, host).should be_false
        scope.sandbox_blocks?(url, host).should be_true
      end
      scope.in_scope_url?("https://ACME.test./public", "ACME.test.").should be_true
      scope.sandbox_blocks?("https://ACME.test./public", "ACME.test.").should be_false
    end
  end

  it "keeps an include matching the raw spelling only" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.add("include", "regex", "^https://acme\\.test/").should be_true
      scope.matches_url?("https://acme.test/x", "acme.test").should be_true
      scope.matches_url?("https://ACME.test/x", "ACME.test").should be_false
      scope.matches_url?("https://acme.test./x", "acme.test.").should be_false
    end
  end

  it "canonicalises only the authority, and answers nil when it already is canonical" do
    Gori::Scope.canonical_url("https://ACME.test./A?B#C").should eq("https://acme.test/A?B#C")
    Gori::Scope.canonical_url("https://ACME.test.:8443/x").should eq("https://acme.test:8443/x")
    Gori::Scope.canonical_url("https://[::1]:8443/X").should be_nil
    Gori::Scope.canonical_url("https://[FE80::A]/x").should eq("https://[fe80::a]/x")
    Gori::Scope.canonical_url("https://acme.test/ADMIN").should be_nil
    Gori::Scope.canonical_url("not a url").should be_nil
    Gori::Scope.canonical_url("HTTP://acme.test/x").should eq("http://acme.test/x")
    Gori::Scope.canonical_url("http://acme.test:80/x").should eq("http://acme.test/x")
    Gori::Scope.canonical_url("https://acme.test:0443/x").should eq("https://acme.test/x")
    Gori::Scope.canonical_url("http://acme.test:/x").should eq("http://acme.test/x")
    Gori::Scope.canonical_url("http://acme.test:443/x").should be_nil
    Gori::Scope.canonical_url("http://acme.test:0/x").should be_nil
    Gori::Scope.canonical_url("http://u:p@ACME.test:80/x?y@z").should eq("http://acme.test/x?y@z")
    Gori::Scope.canonical_url("http://[::1]:80/x").should eq("http://[::1]/x")
    # A digits-only port is the decimal `URI.parse` dials; anything else is left as written.
    Gori::Scope.canonical_url("http://h.test:08080/admin").should eq("http://h.test:8080/admin")
    Gori::Scope.canonical_url("http://h.test:00/x").should eq("http://h.test:0/x")
    Gori::Scope.canonical_url("http://h.test:8080/admin").should be_nil
    Gori::Scope.canonical_url("https://h.test:8443/x").should be_nil
    Gori::Scope.canonical_url("http://h.test:+80/x").should be_nil
  end

  # A forward-proxy request's absolute-form target is the url the gate reads, so its scheme
  # case, a default port and a userinfo dodged a url-level exclude a host include admitted.
  it "holds a regex exclude against a re-spelled scheme, default port or userinfo" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "acme.test").should be_true
      scope.add("exclude", "regex", "^http://acme\\.test/internal").should be_true
      scope.enable_sandbox
      {"HTTP://acme.test/internal", "http://acme.test:80/internal", "http://u@acme.test/internal",
       "Http://u:p@ACME.test.:080/internal"}.each do |url|
        scope.excluded?(url, "acme.test").should be_true
        scope.sandbox_blocks?(url, "acme.test").should be_true
      end
      scope.sandbox_blocks?("http://acme.test:8080/internal", "acme.test").should be_false
    end
  end
end

# The per-request evaluators reduce the url and the host ONCE for a whole rule walk instead of
# once per rule — `url_down` only when a `string` rule can read it (nothing else does), and the
# host through `HostPattern.normalize`. Both are allocation changes and neither may move a
# verdict, so these pin the verdicts across the shapes the two reductions touch: a scope with no
# string rule (where `url_down` is now the raw url), a mixed-case url against a string rule, and
# the host spellings `normalize` folds.
describe "Gori::Scope hot-path reductions" do
  it "keeps a string rule case-insensitive when the url arrives mixed-case" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "acme.test")
      scope.add("exclude", "string", "/LogOut")
      scope.enable
      # The rule pattern and the url differ in case on BOTH sides; only `url_down` can bridge it.
      scope.in_scope_url?("https://acme.test/LOGOUT", "acme.test").should be_false
      scope.in_scope_url?("https://acme.test/logout", "acme.test").should be_false
      scope.excluded?("https://acme.test/LogOut?x=1", "acme.test").should be_true
      scope.in_scope_url?("https://acme.test/dashboard", "acme.test").should be_true
    end
  end

  it "a HOST-only scope (no string rule) judges a mixed-case url exactly as before" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "*.acme.test")
      scope.add("exclude", "host", "telemetry.acme.test")
      scope.enable
      scope.enable_sandbox
      # Nothing here reads url_down, so the url goes through un-lowered — the verdict is the
      # host's either way, whatever case the path arrived in.
      scope.in_scope_url?("https://API.Acme.Test/Admin", "API.Acme.Test").should be_true
      scope.in_scope_url?("https://API.Acme.Test/Admin", "api.acme.test").should be_true
      scope.sandbox_blocks?("https://Telemetry.Acme.Test/Beacon", "Telemetry.Acme.Test").should be_true
      scope.sandbox_blocks?("https://api.acme.test/x", "api.acme.test").should be_false
      scope.matching_include_id("https://API.Acme.Test/x", "API.Acme.Test").should_not be_nil
    end
  end

  it "folds the host spellings HostPattern.normalize folds, at every gate" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "acme.test")
      scope.add("include", "host", "[::1]")
      scope.enable
      scope.enable_sandbox
      # bracketed/bare IPv6, a trailing root dot and mixed case are one host to every gate.
      ["ACME.test", "acme.test.", "api.ACME.test."].each do |h|
        scope.in_scope_url?("http://#{h}/x", h).should be_true
        scope.may_match_host?(h).should be_true
        scope.sandbox_blocks_host?(h).should be_false
        scope.host_in_scope?(h).should be_true
      end
      # NOT "[::1]." — `bare` peels a bracket pair only when the string ENDS with `]`, so the
      # dotted-bracketed spelling keeps its brackets and matches nothing. Long-standing, and
      # unchanged by hoisting the reduction: the old per-rule path computed the same string.
      ["::1", "[::1]", "::1."].each do |h|
        scope.may_match_host?(h).should be_true
        scope.sandbox_blocks_host?(h).should be_false
      end
      scope.may_match_host?("evil.test").should be_false
      scope.sandbox_blocks_host?("evil.test").should be_true
    end
  end

  it "a REGEX rule stays case-SENSITIVE — it never read url_down" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "acme.test")
      scope.add("exclude", "regex", "/admin(/|$)")
      scope.enable
      scope.in_scope_url?("http://acme.test/admin", "acme.test").should be_false
      scope.in_scope_url?("http://acme.test/ADMIN", "acme.test").should be_true
    end
  end
end

# A host rule matches the BARE host, so a pattern carrying a scheme/path/userinfo/whitespace
# can never fire — the same silent-dead-rule failure the :PORT check prevents, reached by the
# same mistake (pasting a URL where a host goes). Only the port shape was checked, so
# `include host https://acme.test/admin` was stored, listed as configured scope, and matched
# nothing: fail-CLOSED under the Sandbox (every request blocked while include_count stays
# non-zero, so even the "blocks everything" warning stays quiet) and fail-OPEN as an exclude.
describe "Gori::Scope host-rule shape validation" do
  it "proves the URL-shaped host pattern it now rejects could never have matched" do
    # Built directly (bypassing validation), the way a pre-existing stored row would be.
    rule = Gori::Scope::Rule.new(1_i64, "include", "host", "https://acme.test/admin")
    rule.matches?("https://acme.test/admin", "acme.test").should be_false
    rule.matches?("https://acme.test/", "acme.test").should be_false
  end

  it "rejects a scheme/path/userinfo/whitespace host pattern and names the bare host to use" do
    {
      "https://acme.test"          => "acme.test",
      "http://acme.test/admin"     => "acme.test",
      "acme.test/admin"            => "acme.test",
      "https://user@acme.test/x"   => "acme.test",
      "https://acme.test:8443/api" => "acme.test", # scheme AND port peeled for the suggestion
      "https://[::1]:8443/api"     => "::1",       # bare IPv6 form, matching the port check's advice
      "acme.test?q=1"              => "acme.test",
      "https://*.acme.test/"       => "*.acme.test", # a glob survives the peel
    }.each do |pattern, suggestion|
      Gori::Scope.valid?("host", pattern).should be_false
      err = Gori::Scope.validation_error("host", pattern).not_nil!
      err.should contain("bare host")
      err.should contain(suggestion.inspect)
      # The suggestion is itself storable — following the advice must not land on a second
      # rejection (this is what the :PORT check's "use the bare host" contract already promises).
      Gori::Scope.valid?("host", suggestion).should be_true
    end
  end

  it "rejects whitespace but suggests nothing rather than guessing which half was meant" do
    err = Gori::Scope.validation_error("host", "acme.test admin").not_nil!
    err.should contain("whitespace")
    err.should contain("string or regex") # points at the rule types that CAN match a URL
    err.should_not contain("\"acme.test\"")
  end

  it "leaves every legitimate host pattern (and string/regex rules) alone" do
    ["acme.test", "*.acme.test", "api.acme.test", "127.0.0.1", "::1", "fe80::1", "[::1]",
     "under_score.test", "xn--9n2bp8q.test", "한국.test"].each do |p|
      Gori::Scope.validation_error("host", p).should be_nil
    end
    # string/regex rules match the whole URL, so URL syntax is exactly what belongs there.
    Gori::Scope.valid?("string", "https://acme.test/admin").should be_true
    Gori::Scope.valid?("regex", "^https://acme\\.test/admin").should be_true
  end

  it "keeps the dead rule out of the store on add AND on update" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "https://acme.test/admin").should be_false
      store.scope_rules.should be_empty

      scope.add("include", "host", "acme.test").should be_true
      id = scope.rules.first.id
      scope.update(id, "include", "host", "https://acme.test/admin").should be_false
      scope.rules.first.pattern.should eq("acme.test") # still gating traffic, unchanged
    end
  end
end

describe Gori::QL do
  it "ANDs two filters and absorbs the empty filter" do
    a = Gori::QL::Filter.new("host = ?", ["x"] of DB::Any)
    b = Gori::QL::Filter.new("status = ?", [200] of DB::Any)
    Gori::QL.and(a, b).sql.should eq("(host = ?) AND (status = ?)")
    Gori::QL.and(a, b).args.should eq(["x", 200])
    Gori::QL.and(Gori::QL::EMPTY, b).sql.should eq("status = ?")
    Gori::QL.and(a, Gori::QL::EMPTY).sql.should eq("host = ?")
  end
end

describe "Gori::Scope#sync" do
  it "makes the scope exactly the document's, keeps the ids of rules that stay, and is idempotent" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "acme.test")
      scope.add("exclude", "string", "/logout")
      kept = scope.rules.find!(&.pattern.==("acme.test")).id

      wanted = [{"include", "host", "acme.test"}, {"include", "host", "*.shop.test"}]
      diff = scope.sync(wanted, sandbox: true).not_nil!
      diff.add.should eq([{"include", "host", "*.shop.test"}])
      diff.remove.map(&.pattern).should eq(["/logout"])
      diff.sandbox.should eq({false, true})
      scope.rules.map { |r| {r.kind, r.match_type, r.pattern} }.sort!.should eq(wanted.sort)
      scope.rules.find!(&.pattern.==("acme.test")).id.should eq(kept)
      scope.sandbox?.should be_true

      again = scope.sync(wanted, sandbox: true).not_nil!
      again.none?.should be_true

      # Another instance reading the same project sees the whole new set.
      Gori::Scope.load(store).rules.size.should eq(2)
      Gori::Scope.load(store).sandbox?.should be_true
    end
  end

  it "previews a change without writing it, and leaves a flag the document omits alone" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.enable_sandbox
      diff = scope.sync_diff([{"include", "host", "a.test"}])
      diff.add.size.should eq(1)
      diff.sandbox.should be_nil
      scope.rules.should be_empty
      scope.sync([{"include", "host", "a.test"}]).not_nil!
      scope.sandbox?.should be_true
      scope.sync([] of {String, String, String}).not_nil!.remove.size.should eq(1)
      scope.rules.should be_empty
    end
  end
end

private def sandbox_scope(store, rules : Array({String, String, String}))
  scope = Gori::Scope.load(store)
  rules.each { |(k, t, p)| scope.add(k, t, p).should be_true }
  scope.enable_sandbox
  {scope, Gori::Interceptor.new(scope)}
end

describe "Sandbox correctness for a host harness" do
  it "admits a port an include names and no other, on HTTPS too" do
    with_store do |store|
      scope, ic = sandbox_scope(store, [{"include", "regex", "^https://shop\\.acme\\.test:8443/"}])
      ic.sandbox_blocks?("https", "shop.acme.test", "/x", 8443).should be_false
      ic.sandbox_blocks?("https", "shop.acme.test", "/x", 443).should be_true
      ic.sandbox_blocks?("https", "shop.acme.test", "/x", 8080).should be_true
      # Before any request: the CONNECT itself is refused on a port the rule does not name.
      scope.connect_verdict("shop.acme.test", 8443).should eq(:admitted)
      scope.connect_verdict("shop.acme.test", 443).should eq(:blocked)
      scope.connect_verdict("other.test", 8443).should eq(:blocked)
    end
  end

  it "keeps host-only rules port-agnostic, as they always were" do
    with_store do |store|
      scope, ic = sandbox_scope(store, [{"include", "host", "*.acme.test"}])
      ic.sandbox_blocks?("https", "shop.acme.test", "/x", 8443).should be_false
      ic.sandbox_blocks?("https", "shop.acme.test", "/x", 443).should be_false
      scope.connect_verdict("shop.acme.test", 9999).should eq(:admitted)
    end
  end

  it "does not let an unpinned url-level include justify contacting a host" do
    with_store do |store|
      scope, _ = sandbox_scope(store, [{"include", "string", "/api/"}])
      scope.connect_verdict("anything.test", 443).should eq(:undecided)
      scope.sandbox_host_undecided?("anything.test", 443).should be_true
      scope2, _ = sandbox_scope(store, [{"include", "string", "https://shop.acme.test/api/"}])
      scope2.connect_verdict("shop.acme.test", 443).should eq(:admitted)
      scope2.connect_verdict("other.test", 443).should eq(:undecided) # the /api/ rule above still might
    end
  end

  it "reads the origin a string or regex rule is tied to" do
    Gori::Scope::Rule.pin_of("string", "https://Shop.Acme.test/api/").should eq({"shop.acme.test", nil})
    Gori::Scope::Rule.pin_of("string", "https://shop.acme.test:8443").should eq({"shop.acme.test", 8443})
    Gori::Scope::Rule.pin_of("string", "/api/https://x.test/").should be_nil
    Gori::Scope::Rule.pin_of("string", "acme.test/api").should be_nil
    Gori::Scope::Rule.pin_of("regex", "^https://shop\\.acme\\.test:8443/").should eq({"shop.acme.test", 8443})
    Gori::Scope::Rule.pin_of("regex", "^https?://api\\.acme\\.test(/|$)").should eq({"api.acme.test", nil})
    Gori::Scope::Rule.pin_of("regex", "^https://.*\\.acme\\.test/").should be_nil
    Gori::Scope::Rule.pin_of("regex", "shop\\.acme\\.test").should be_nil
    Gori::Scope::Rule.pin_of("host", "acme.test").should be_nil
  end

  it "folds host case, a trailing dot and IDN for every rule type" do
    with_store do |store|
      _, ic = sandbox_scope(store, [{"include", "host", "*.acme.test"},
                                    {"exclude", "host", "admin.acme.test"},
                                    {"exclude", "string", "https://shop.acme.test/admin"},
                                    {"exclude", "regex", "^https://api\\.acme\\.test/secret"}])
      ic.sandbox_blocks?("https", "Shop.ACME.test.", "/x", 443).should be_false
      ic.sandbox_blocks?("https", "admin.acme.test.", "/x", 443).should be_true
      ic.sandbox_blocks?("https", "ADMIN.acme.test", "/x", 443).should be_true
      ic.sandbox_blocks?("https", "shop.acme.test.", "/admin", 443).should be_true
      ic.sandbox_blocks?("https", "API.acme.test.", "/secret", 443).should be_true
    end
    with_store do |store|
      _, ic = sandbox_scope(store, [{"include", "host", "shöp.test"}])
      ic.sandbox_blocks?("https", "xn--shp-tna.test", "/x", 443).should be_false
    end
  end

  it "lets no spelling walk around an exclude, or sneak past an include for another path" do
    with_store do |store|
      _, ic = sandbox_scope(store, [{"include", "host", "shop.acme.test"},
                                    {"exclude", "string", "https://shop.acme.test/admin"}])
      ["/app/../admin", "/%2e%2e/admin", "//admin", "/x/..;/admin", "/admin;x=1", "/ADMIN", "\\admin",
       "https://shop.acme.test:443/admin", "https://u@shop.acme.test/admin"].each do |target|
        ic.sandbox_blocks?("https", "shop.acme.test", target, 443).should be_true
      end
      ic.sandbox_blocks?("https", "shop.acme.test", "/public/x", 443).should be_false
    end
    with_store do |store|
      _, ic = sandbox_scope(store, [{"include", "string", "https://shop.acme.test/api/"}])
      ic.sandbox_blocks?("https", "shop.acme.test", "/api/users", 443).should be_false
      ic.sandbox_blocks?("https", "shop.acme.test", "/api/../admin", 443).should be_true
      ic.sandbox_blocks?("https", "shop.acme.test", "/api/%2e%2e/admin", 443).should be_true
    end
  end

  it "applies the same exclude folding to gori's own sends" do
    with_store do |store|
      scope, _ = sandbox_scope(store, [{"include", "host", "shop.acme.test"},
                                       {"exclude", "string", "https://shop.acme.test/admin"}])
      scope.excluded?("https://shop.acme.test/app/../admin", "shop.acme.test").should be_true
      scope.sandbox_blocks?("https://shop.acme.test//admin", "shop.acme.test").should be_true
    end
  end
end

describe "Gori::Scope bypass hosts" do
  it "accepts an exact host or *.domain only" do
    Gori::Scope.bypass_pattern_error("api.anthropic.com").should be_nil
    Gori::Scope.bypass_pattern_error("*.openai.com").should be_nil
    Gori::Scope.bypass_pattern_error("chatgpt.com.").should be_nil
    Gori::Scope.bypass_pattern_error("localhost").should be_nil
    Gori::Scope.bypass_pattern_error("api.test:8443").should be_nil
    Gori::Scope.bypass_pattern_error("*.models.test:443").should be_nil
    Gori::Scope.bypass_pattern_error("*.googleapis.com").should be_nil
    Gori::Scope.bypass_pattern_error("bedrock-runtime.us-east-1.amazonaws.com").should be_nil # exact is fine
    {"", "*", "*.com", "api.*.com", "*api.com", "https://api.test", "api.test:0", "api.test:70000", "api.test/x",
     "[::1]", "a b.test", "-bad.test", "^api\\.test$", "*.co.uk", "*.com.au", "*.ac.jp", "*.cloudfront.net",
     "*.s3.amazonaws.com", "*.github.io"}.each do |bad|
      Gori::Scope.bypass_pattern_error(bad).should_not be_nil
    end
  end

  it "matches an exact entry exactly, and a *. entry on subdomains only, folding case, dots and IDN" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.sync([] of {String, String, String}, bypass: ["API.Anthropic.com.", "*.openai.com", "shöp.test"]).not_nil!
      scope.bypass_hosts.should eq(["api.anthropic.com", "*.openai.com", "xn--shp-tna.test"])
      scope.bypass?("api.anthropic.com", 443).should be_true
      scope.bypass?("API.ANTHROPIC.COM.", 443).should be_true
      scope.bypass?("x.api.anthropic.com", 443).should be_false # exact means exact
      scope.bypass?("anthropic.com", 443).should be_false
      scope.bypass?("api.openai.com", 443).should be_true
      scope.bypass?("openai.com", 443).should be_false
      scope.bypass?("evilopenai.com", 443).should be_false
      scope.bypass?("api.openai.com.evil.test", 443).should be_false
      scope.bypass?("xn--shp-tna.test", 443).should be_true
      # Another reader (a running capture's reload) sees the same list.
      Gori::Scope.load(store).bypass?("api.openai.com", 443).should be_true
      scope.sync([] of {String, String, String}, bypass: ["*.openai.com", "api.anthropic.com", "shöp.test"]).not_nil!.none?.should be_true
      scope.sync([] of {String, String, String}).not_nil!.none?.should be_true # absent key: left as is
      scope.sync([] of {String, String, String}, bypass: [] of String).not_nil!.bypass.should_not be_nil
      scope.bypass_hosts.should be_empty
    end
  end

  it "relays port 443 unless an entry names another" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.sync([] of {String, String, String}, bypass: ["api.model.test", "gw.model.test:8443", "*.models.test:443"]).not_nil!
      scope.bypass_hosts.should eq(["api.model.test", "gw.model.test:8443", "*.models.test"])
      scope.bypass?("api.model.test", 443).should be_true
      scope.bypass?("api.model.test", 22).should be_false
      scope.bypass?("gw.model.test", 8443).should be_true
      scope.bypass?("gw.model.test", 443).should be_false
      scope.bypass?("eu.models.test", 443).should be_true
      scope.bypass?("eu.models.test", 8443).should be_false
    end
  end

  it "drops a stored entry the rule refuses rather than widening it" do
    with_store do |store|
      store.set_setting(Gori::Scope::SETTING_BYPASS, %(["ok.test", "*.com", "bad.*.test", 7, "*.good.test"])).should be_true
      Gori::Scope.load(store).bypass_hosts.should eq(["ok.test", "*.good.test"])
      store.set_setting(Gori::Scope::SETTING_BYPASS, "not json").should be_true
      Gori::Scope.load(store).bypass_hosts.should be_empty
    end
  end
end

describe "Sandbox: what an include and an exclude cover" do
  it "holds an origin string include to its origin on every transport" do
    with_store do |store|
      scope, ic = sandbox_scope(store, [{"include", "string", "http://in-scope.test/api/"}])
      ic.sandbox_blocks?("http", "in-scope.test", "/api/x", 80).should be_false
      # The pattern sitting in another host's query is not that host in scope: origin-form with a
      # `Host`, absolute-form, a tunnelled request and gori's own sends alike.
      ic.sandbox_blocks?("http", "127.0.0.1", "/admin?u=http://in-scope.test/api/", 80).should be_true
      ic.sandbox_blocks?("http", "127.0.0.1", "http://127.0.0.1/admin?u=http://in-scope.test/api/", 80).should be_true
      ic.sandbox_blocks?("https", "evil.test", "/x?u=http://in-scope.test/api/", 443).should be_true
      scope.sandbox_blocks?("http://evil.test/?u=http://in-scope.test/api/", "evil.test").should be_true
      # A rule that names no port admits its host on any port, as before.
      ic.sandbox_blocks?("http", "in-scope.test", "/api/x", 8080).should be_false
    end
  end

  it "holds a pinned include to its port, and an anchored regex to its host" do
    with_store do |store|
      _, ic = sandbox_scope(store, [{"include", "string", "https://a.test:8443/"},
                                    {"include", "regex", "^https://b\\.test/"},
                                    {"include", "regex", "^https://c\\.test"}])
      ic.sandbox_blocks?("https", "a.test", "/x", 8443).should be_false
      ic.sandbox_blocks?("https", "a.test", "/x", 443).should be_true
      ic.sandbox_blocks?("https", "b.test", "/x", 443).should be_false
      ic.sandbox_blocks?("https", "c.test", "/x", 443).should be_false
      # The regex text admits `c.test.evil.test` too; the Sandbox reads the name it pins.
      ic.sandbox_blocks?("https", "c.test.evil.test", "/x", 443).should be_true
    end
  end

  it "pins a regex only where the text after the host keeps it one name" do
    Gori::Scope::Rule.pin_of("regex", "^https://a\\.test(?:/|$)").should eq({"a.test", nil})
    Gori::Scope::Rule.pin_of("regex", "^https://a\\.test\\/").should eq({"a.test", nil})
    Gori::Scope::Rule.pin_of("regex", "^https://a\\.test").should eq({"a.test", nil})
    Gori::Scope::Rule.pin_of("regex", "^https://a\\.tests?/").should be_nil
    Gori::Scope::Rule.pin_of("regex", "^https://a\\.test(\\.evil)?/").should be_nil
    Gori::Scope::Rule.pin_of("regex", "^https://a\\.test|b/").should be_nil
  end

  it "leaves an unanchored regex include matching wherever its text appears, as documented" do
    with_store do |store|
      _, ic = sandbox_scope(store, [{"include", "regex", "in-scope\\.test/api/"}])
      Gori::Scope::Rule.pin_of("regex", "in-scope\\.test/api/").should be_nil
      ic.sandbox_blocks?("http", "evil.test", "/?u=in-scope.test/api/", 80).should be_false
    end
  end

  it "lets no encoded slash, backslash or double encoding walk around an exclude" do
    with_store do |store|
      scope, ic = sandbox_scope(store, [{"include", "host", "shop.test"}, {"exclude", "string", "/admin"}])
      ["/x/..%2Fadmin", "/x/..%2fadmin", "/x/%2e%2e%2fadmin", "/x/..%5Cadmin", "/x/%252e%252e/admin",
       "/x/%252e%252e%252fadmin", "/%61dmin"].each do |target|
        ic.sandbox_blocks?("http", "shop.test", target, 80).should be_true
        scope.excluded?("http://shop.test#{target}", "shop.test").should be_true
      end
      ic.sandbox_blocks?("http", "shop.test", "/public/a%2Fb", 80).should be_false
    end
  end

  it "keeps an encoded slash out of an include's resolved path, but not out of an ordinary one" do
    with_store do |store|
      _, ic = sandbox_scope(store, [{"include", "string", "/api/"}])
      ic.sandbox_blocks?("http", "shop.test", "/api/..%2F..%2Fadmin", 80).should be_true
      ic.sandbox_blocks?("http", "shop.test", "/api/%252e%252e/admin", 80).should be_true
      ic.sandbox_blocks?("http", "shop.test", "/api/a%2Fb", 80).should be_false
      ic.sandbox_blocks?("http", "shop.test", "/api/v1%2F..%2Fv2", 80).should be_false # still under /api/
    end
  end

  it "admits an include written with ;params or escapes in its own spelling, and still refuses a walk out" do
    with_store do |store|
      _, ic = sandbox_scope(store, [{"include", "string", "/m;v=1/"}, {"include", "string", "/%7Euser/"},
                                    {"include", "string", "/api/"}])
      ic.sandbox_blocks?("http", "shop.test", "/m;v=1/x", 80).should be_false
      ic.sandbox_blocks?("http", "shop.test", "/%7Euser/x", 80).should be_false
      ic.sandbox_blocks?("http", "shop.test", "/api/x;jsessionid=AB", 80).should be_false
      ic.sandbox_blocks?("http", "shop.test", "/api/x?next=../../admin", 80).should be_false
      ic.sandbox_blocks?("http", "shop.test", "/m;v=1/../admin", 80).should be_true
      ic.sandbox_blocks?("http", "shop.test", "/%7Euser/../../admin", 80).should be_true
      ic.sandbox_blocks?("http", "shop.test", "/api/../admin", 80).should be_true
    end
  end

  it "judges a # in the path both as a fragment and as a path character" do
    with_store do |store|
      _, ic = sandbox_scope(store, [{"include", "host", "shop.test"}, {"exclude", "string", "http://shop.test/admin"}])
      ic.sandbox_blocks?("http", "shop.test", "/api/x#/../../admin", 80).should be_true
      ic.sandbox_blocks?("http", "shop.test", "/api/x", 80).should be_false
    end
    with_store do |store|
      _, ic = sandbox_scope(store, [{"include", "string", "/api/"}])
      ic.sandbox_blocks?("http", "shop.test", "/api/x#/../../admin", 80).should be_true
      ic.sandbox_blocks?("http", "shop.test", "/api/x?q=a#b", 80).should be_false
    end
  end

  it "folds every spelling of an IPv4 address before a host rule compares it" do
    with_store do |store|
      scope, ic = sandbox_scope(store, [{"include", "string", "/api/"}, {"exclude", "host", "127.0.0.1"}])
      ["127.0.0.1", "[::ffff:127.0.0.1]", "::ffff:7f00:1", "[0:0:0:0:0:ffff:7f00:0001]", "2130706433",
       "0x7f000001", "0177.1", "127.1"].each do |host|
        ic.sandbox_blocks?("http", host, "/api/x", 80).should be_true
        scope.connect_verdict(host, 443).should eq(:blocked)
      end
      ic.sandbox_blocks?("http", "127.0.0.2", "/api/x", 80).should be_false
    end
  end

  it "relays blind only to a host a host rule admits, with no url-level exclude on it" do
    with_store do |store|
      scope, _ = sandbox_scope(store, [{"include", "string", "https://pinned.test/api/"},
                                       {"include", "host", "open.test"}, {"include", "host", "carved.test"},
                                       {"exclude", "string", "https://carved.test/admin"}])
      scope.connect_verdict("pinned.test", 443).should eq(:admitted)
      scope.blind_relay_allowed?("pinned.test", 443).should be_false
      scope.blind_relay_allowed?("open.test", 443).should be_true
      scope.blind_relay_allowed?("carved.test", 443).should be_false
      scope.blind_relay_allowed?("evil.test", 443).should be_false
      scope.disable_sandbox
      scope.blind_relay_allowed?("evil.test", 443).should be_true
    end
  end

  it "reads rules and scope settings as one snapshot" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.sync([{"include", "host", "a.test"}], enabled: true, sandbox: true, bypass: ["api.model.test"]).not_nil!
      rows, settings = store.scope_snapshot(Gori::Scope::SNAPSHOT_KEYS)
      rows.map { |r| {r[1], r[2], r[3]} }.should eq([{"include", "host", "a.test"}])
      settings[Gori::Scope::SETTING_SANDBOX].should eq("1")
      settings[Gori::Scope::SETTING_ENABLED].should eq("1")
      fresh = Gori::Scope.load(store)
      fresh.sandbox?.should be_true
      fresh.enabled?.should be_true
      fresh.bypass_hosts.should eq(["api.model.test"])
    end
  end
end

describe "Sandbox: case and default ports in url-level rules" do
  it "reads a pinned regex include against the host in lowercase, keeping the path's case" do
    with_store do |store|
      _, ic = sandbox_scope(store, [{"include", "regex", "^https?://shop\\.acme\\.test/app(?:[/?#]|$)"}])
      ic.sandbox_blocks?("http", "SHOP.acme.test", "/app/x", 8080).should be_false
      ic.sandbox_blocks?("http", "SHOP.acme.test", "http://SHOP.acme.test:8080/app/x", 8080).should be_false
      ic.sandbox_blocks?("https", "Shop.Acme.Test.", "/app", 443).should be_false
      ic.sandbox_blocks?("http", "shop.acme.test", "/APP/x", 80).should be_true # a regex is case-sensitive on the path
    end
  end

  it "holds a regex exclude against every letter case of its path, as a string exclude does" do
    with_store do |store|
      scope, ic = sandbox_scope(store, [{"include", "host", "shop.acme.test"},
                                        {"exclude", "regex", "^https?://shop\\.acme\\.test/app/private(?:[/?#;]|$)"},
                                        {"exclude", "string", "https://shop.acme.test/Billing"}])
      ic.sandbox_blocks?("http", "shop.acme.test", "/APP/PRIVATE/x", 80).should be_true
      ic.sandbox_blocks?("http", "SHOP.acme.test", "/App/Private", 80).should be_true
      ic.sandbox_blocks?("https", "shop.acme.test", "/billing/x", 443).should be_true
      ic.sandbox_blocks?("http", "shop.acme.test", "/app/public", 80).should be_false
      scope.excluded?("http://shop.acme.test/APP/PRIVATE", "shop.acme.test").should be_true
    end
  end

  it "reads an explicit default port in an include's origin as the default" do
    with_store do |store|
      scope, ic = sandbox_scope(store, [{"include", "string", "http://dflt.test:80/"},
                                        {"include", "regex", "^https://rx\\.test:443/"}])
      ic.sandbox_blocks?("http", "dflt.test", "/", 80).should be_false
      ic.sandbox_blocks?("http", "dflt.test", "http://dflt.test/x", 80).should be_false
      ic.sandbox_blocks?("http", "dflt.test", "/", 8080).should be_true # the pin still names port 80
      ic.sandbox_blocks?("https", "rx.test", "/y", 443).should be_false
      ic.sandbox_blocks?("https", "rx.test", "/y", 8443).should be_true
      scope.connect_verdict("rx.test", 443).should eq(:admitted)
    end
  end

  it "folds a default port out of a rule's origin, and only a default one" do
    Gori::Scope::Rule.without_default_port("string", "http://h.test:80/x").should eq("http://h.test/x")
    Gori::Scope::Rule.without_default_port("string", "https://h.test:443").should eq("https://h.test")
    Gori::Scope::Rule.without_default_port("string", "http://h.test:443/").should be_nil
    Gori::Scope::Rule.without_default_port("string", "/api:80/").should be_nil
    Gori::Scope::Rule.without_default_port("regex", "^https?://h\\.test:443/").should eq("^https?://h\\.test/")
    Gori::Scope::Rule.without_default_port("regex", "^http://h\\.test:8080/").should be_nil
  end

  it "lets the History lens find every spelling of an address an IPv4 host rule names" do
    with_store do |store|
      flows = [{"127.0.0.1", "/a"}, {"2130706433", "/b"}, {"[::ffff:127.0.0.1]", "/c"}, {"127.0.0.2", "/d"}]
      flows.each { |(h, t)| capture(store, h, t) }
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "127.0.0.1")
      scope.enable
      sql = store.search(scope.filter, 50).map(&.host).sort!
      mem = flows.select { |(h, t)| scope.in_scope_url?(url_of("http", h, t), h) }.map(&.[0]).sort!
      sql.should eq(mem)
      sql.should eq(["127.0.0.1", "2130706433", "[::ffff:127.0.0.1]"])
    end
  end

  it "lets the History lens find every spelling of an address an IPv6 host rule names" do
    with_store do |store|
      flows = [{"::1", "/a"}, {"[0:0:0:0:0:0:0:1]", "/b"}, {"0::0001", "/c"}, {"::2", "/d"}]
      flows.each { |(h, t)| capture(store, h, t) }
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "::1")
      scope.enable
      sql = store.search(scope.filter, 50).map(&.host).sort!
      mem = flows.select { |(h, t)| scope.in_scope_url?(url_of("http", h, t), h) }.map(&.[0]).sort!
      sql.should eq(mem)
      sql.should eq(["0::0001", "::1", "[0:0:0:0:0:0:0:1]"])
    end
  end
end

describe "Bypass hosts and excludes" do
  it "never bypasses a host an exclude names, even on a list set before that was refused" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.add("exclude", "host", "localhost").should be_true
      scope.add("exclude", "string", "https://pinned.model.test/v1/files").should be_true
      store.set_setting(Gori::Scope::SETTING_BYPASS, %(["localhost:47900", "pinned.model.test", "api.model.test"])).should be_true
      scope.reload
      scope.bypass?("localhost", 47900).should be_false
      scope.bypass?("pinned.model.test", 443).should be_false
      scope.bypass?("api.model.test", 443).should be_true
    end
  end

  it "names the entry and the exclude that cannot stand together" do
    rules = [{"exclude", "host", "localhost"}, {"include", "host", "target.test"}]
    Gori::Scope.bypass_conflict(rules, ["localhost:47900"]).not_nil!.should contain(%("localhost:47900"))
    Gori::Scope.bypass_conflict(rules, ["localhost:47900"]).not_nil!.should contain(%(exclude host "localhost"))
    Gori::Scope.bypass_conflict([{"exclude", "host", "secret.model.test"}], ["*.model.test"]).should_not be_nil
    Gori::Scope.bypass_conflict([{"exclude", "host", "model.test"}], ["api.model.test"]).should_not be_nil # a host rule covers subdomains
    Gori::Scope.bypass_conflict([{"exclude", "regex", "^https://api\\.model\\.test/v1/files"}], ["api.model.test"]).should_not be_nil
    Gori::Scope.bypass_conflict([{"exclude", "string", "/admin"}], ["api.model.test"]).should be_nil # a path exclude names no host
    Gori::Scope.bypass_conflict([{"exclude", "host", "other.test"}], ["*.model.test", "api.x.test"]).should be_nil
  end
end

describe "Scope generation" do
  it "moves on every change to the rules, the lens, the Sandbox or the bypass list, and on nothing else" do
    Gori::Store::SCOPE_GENERATION_SETTINGS.should eq({Gori::Scope::SETTING_ENABLED, Gori::Scope::SETTING_SANDBOX,
                                                      Gori::Scope::SETTING_BYPASS})
    with_store do |store|
      scope = Gori::Scope.load(store)
      g = -> { store.scope_generation }
      start = g.call
      scope.add("include", "host", "a.test").should be_true
      after_add = g.call
      after_add.should be > start
      scope.add("include", "host", "a.test") # a duplicate changes nothing
      g.call.should eq(after_add)
      id = scope.rules.first.id
      scope.update(id, "include", "host", "b.test").should be_true
      g.call.should be > after_add
      before_flags = g.call
      scope.enable_sandbox
      g.call.should be > before_flags
      store.set_setting("unrelated_key", "1")
      moved = g.call
      scope.sync(nil, bypass: ["api.model.test"]).not_nil!
      g.call.should eq(moved + 1)
      scope.sync(nil, bypass: ["api.model.test"]).not_nil!.none?.should be_true # nothing to change: no bump
      g.call.should eq(moved + 1)
      scope.remove(id).should be_true
      g.call.should eq(moved + 2)
      Gori::Scope.load(store).generation.should eq(moved + 2)
    end
  end

  it "leaves the rules alone, a peer's new rule included, when a sync names no rules" do
    with_store do |store|
      mine = Gori::Scope.load(store)
      mine.add("include", "host", "a.test").should be_true
      Gori::Scope.load(store).add("exclude", "host", "peer.a.test").should be_true # after `mine` loaded
      mine.sync(nil, sandbox: true, bypass: ["api.model.test"]).not_nil!
      Gori::Scope.load(store).rules.map(&.pattern).sort!.should eq(["a.test", "peer.a.test"])
      mine.sync([] of {String, String, String}).not_nil!.remove.size.should be > 0 # present and empty clears
      Gori::Scope.load(store).rules.should be_empty
    end
  end
end
