require "./spec_helper"

# The global rule library is process-wide state (Settings), so every example that writes it
# restores what it found — `Rules.load` merges it into EVERY project's rule list.
#
# And it is a FILE as much as it is memory: every global CRUD re-reads its own section from
# settings.json before it mutates (`Settings.reload_rewriter_from_disk`, so two gori processes
# cannot mint the same rule id), which makes the suite-wide settings.json under $GORI_HOME shared
# state between examples — one example's rules would be read back by the next one's `add`. So the
# config gets its own home per example too. GORI_HOME rather than `path_override`, because the
# examples that need `save` to FAIL do it by pointing one or the other somewhere unwritable, and
# an override here would take precedence over the GORI_HOME half of that.
private def with_globals(&)
  before = Gori::Settings.rewriter_rules
  counter = Gori::Settings.rewriter_next_rule_id
  prev_home = ENV["GORI_HOME"]?
  dir = File.tempname("gori-rules-globals")
  Dir.mkdir_p(dir)
  begin
    ENV["GORI_HOME"] = dir
    Gori::Settings.rewriter_rules = [] of Gori::Settings::RewriterRule
    Gori::Settings.rewriter_next_rule_id = 1_i64
    yield
  ensure
    prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
    Gori::Settings.rewriter_rules = before
    Gori::Settings.rewriter_next_rule_id = counter
    FileUtils.rm_rf(dir)
  end
end

# Install a binding layer for the duration of the block, then put back whatever was there.
# `Env.layer` is a per-project global, so a spec that leaked one would change what every later
# example thinks `$SESSION` means. (File-private, like `bindings_spec`'s own.)
private def with_layer(bindings : Gori::Bindings?, &)
  previous = Gori::Env.layer
  Gori::Env.layer = bindings
  begin
    yield
  ensure
    Gori::Env.layer = previous
  end
end

describe Gori::Rules do
  # This gate backs EVERY rule op — body, ws, short_circuit, head, header — and the extract
  # rules that mint session bindings, so an over-match is how a `SetHeader $SESSION` rule
  # sends the operator's credential to a host they never scoped, or a `short_circuit` rule
  # answers for one. It had no spec at all, which is how a raw `includes?` survived here.
  describe ".host_matches?" do
    it "matches the host itself and any subdomain of it" do
      Gori::Rules.host_matches?("example.com", "example.com").should be_true
      Gori::Rules.host_matches?("example.com", "api.example.com").should be_true
      Gori::Rules.host_matches?("example.com", "a.b.example.com").should be_true
      Gori::Rules.host_matches?("EXAMPLE.com", "API.Example.COM").should be_true # case-insensitive
    end

    it "does not match a host that merely CONTAINS the glob" do
      # `"xalpha.test".includes?("alpha.test")` is true — an attacker can register the
      # look-alike and collect whatever the rule injects.
      Gori::Rules.host_matches?("alpha.test", "xalpha.test").should be_false
      Gori::Rules.host_matches?("alpha.test", "alpha.testing.com").should be_false
      Gori::Rules.host_matches?("example.com", "notexample.com").should be_false
    end

    it "does not match a host that merely has the glob as a PREFIX label" do
      Gori::Rules.host_matches?("alpha.test", "alpha.test.evil.com").should be_false
      Gori::Rules.host_matches?("example.com", "example.com.attacker.net").should be_false
    end

    it "keeps an empty glob meaning all hosts, and * as the explicit wildcard" do
      Gori::Rules.host_matches?("", "anything.test").should be_true
      Gori::Rules.host_matches?("*.example.com", "api.example.com").should be_true
      Gori::Rules.host_matches?("*.example.com", "example.com").should be_false # anchored, as before
      Gori::Rules.host_matches?("*example.com", "notexample.com").should be_true
    end

    it "anchors the wildcard at the ABSOLUTE end, so a trailing newline is not a match" do
      # `$` in PCRE2 also matches just before a final newline, and a host is not always a
      # parsed name: an h2 `:authority` is peer-controlled HPACK bytes. `\z` is what makes
      # this test mean "the whole host", the way the DNS-label branch already does.
      Gori::Rules.host_matches?("*.example.com", "api.example.com\n").should be_false
      Gori::Rules.host_matches?("*.example.com", "api.example.com").should be_true
    end

    it "handles a leading-dot glob and a bracketed IPv6 literal (the store's host spelling)" do
      Gori::Rules.host_matches?(".example.com", "api.example.com").should be_true
      Gori::Rules.host_matches?(".example.com", "example.com").should be_false
      Gori::Rules.host_matches?("[::1]", "[::1]").should be_true
      Gori::Rules.host_matches?("[::1]", "[::12]").should be_false
    end

    it "folds the trailing root dot and IPv6 brackets like HostPattern.bare" do
      # `acme.test.` is `acme.test` to every resolver; a block rule must not fail open on it.
      Gori::Rules.host_matches?("acme.test", "acme.test.").should be_true
      Gori::Rules.host_matches?("acme.test.", "api.acme.test").should be_true
      Gori::Rules.host_matches?("*.acme.test", "api.acme.test.").should be_true
      Gori::Rules.host_matches?("::1", "[::1]").should be_true
      Gori::Rules.host_matches?("acme.test", "xacme.test.").should be_false
    end
  end

  # #1676: the proxy strips the port before `host_matches?`, so a glob copied with its port,
  # scheme or path never matched — and a short_circuit block scoped by it failed open.
  describe ".host_error" do
    it "refuses a port, a scheme or a path, and keeps every glob that can match" do
      ["127.0.0.1:8080", "*.acme.test:443", "[::1]:8080", "http://acme.test", "acme.test/api"].each do |bad|
        Gori::Rules.host_error(bad).should_not be_nil
      end
      ["", "*", "acme.test", "*.acme.test", ".acme.test", "127.0.0.1", "::1", "[::1]", "2001:db8::*"].each do |ok|
        Gori::Rules.host_error(ok).should be_nil
      end
    end

    it "is enforced by create and update, the one write path" do
      with_store do |store|
        rules = Gori::Rules.load(store)
        req, head = Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head
        rules.create(req, head, "GET", "x", host: "127.0.0.1:8080").should eq(0)
        rules.rules.should be_empty
        id = rules.create(req, head, "GET", "x", host: "127.0.0.1")
        id.should_not eq(0)
        rules.update(id, req, head, "GET", "x", host: "http://127.0.0.1").should be_false
        rules.rules.first.host.should eq("127.0.0.1")
      end
    end
  end

  it "is inactive (and byte-identical) until an enabled rule exists" do
    with_store do |store|
      rules = Gori::Rules.load(store)
      rules.active?.should be_false
      head = "GET / HTTP/1.1\r\nHost: a\r\n\r\n".to_slice
      rules.rewrite_request(head, "").should eq(head)
    end
  end

  it "rewrites only the targeted side, and only enabled rules" do
    with_store do |store|
      rules = Gori::Rules.load(store)
      rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head, "Host: acme.test", "Host: evil.test")
      rules.add(Gori::Store::RuleTarget::Response, Gori::Store::RulePart::Head, "Server: nginx", "Server: gori")
      rules.active?.should be_true
      rules.enabled_count.should eq(2)

      req = "GET / HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice
      String.new(rules.rewrite_request(req, "acme.test")).should contain("Host: evil.test")

      # the request rule must not touch the response head
      resp = "HTTP/1.1 200 OK\r\nServer: nginx\r\nX-Echo: acme.test\r\n\r\n".to_slice
      out = String.new(rules.rewrite_response(resp, "acme.test"))
      out.should contain("Server: gori")
      out.should contain("X-Echo: acme.test")
    end
  end

  it "keeps head and body rules on separate seams" do
    with_store do |store|
      rules = Gori::Rules.load(store)
      rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Body, "password", "hunter2")
      rules.add(Gori::Store::RuleTarget::Response, Gori::Store::RulePart::Body, "SECRET", "REDACT")

      rules.rewrites_request_body?.should be_true
      rules.rewrites_response_body?.should be_true

      # a body rule never touches the head seam...
      head = "POST / HTTP/1.1\r\nX-Note: password\r\n\r\n".to_slice
      rules.rewrite_request(head, "").should eq(head)
      # ...and rewrites the entity body
      String.new(rules.rewrite_request_body("user=admin&password=x".to_slice, "")).should eq("user=admin&hunter2=x")
      String.new(rules.rewrite_response_body("the SECRET value".to_slice, "")).should eq("the REDACT value")

      # each side's body rule stays on its own side
      rules.rewrite_response_body("password".to_slice, "").should eq("password".to_slice)
    end
  end

  it "leaves invalid UTF-8 elsewhere in the body untouched by a 1-byte literal pattern" do
    # `String#gsub(String, String)` delegates to the `Char` overload for a 1-byte needle,
    # which (for a multi-byte replacement) rewrites the WHOLE string with `each_char` —
    # turning every invalid UTF-8 byte into U+FFFD, matched or not. A captured body is
    # exactly the case: raw fixture, searched byte-wise, matching what a round-8 fixer
    # measured for the sibling defect in `escape_backrefs`.
    with_store do |store|
      rules = Gori::Rules.load(store)
      rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Body, "X", "YY")
      body_bytes = Bytes[0x41_u8, 0xff_u8, 0x58_u8, 0x42_u8] # A <invalid> X B
      got = rules.rewrite_request_body(String.new(body_bytes).to_slice, "")
      got.should eq(Bytes[0x41_u8, 0xff_u8, 0x59_u8, 0x59_u8, 0x42_u8]) # A <invalid, untouched> Y Y B
    end
  end

  it "replaces every occurrence of a literal, wherever it sits and whatever is around it" do
    with_store do |store|
      rules = Gori::Rules.load(store)
      rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Body, "abab", "<$1\\1>")
      pad = "\xff-" * 40 # past one scan block, and not UTF-8
      {"abab" => "<$1\\1>", "ababab" => "<$1\\1>ab", "#{pad}abab" => "#{pad}<$1\\1>",
       "abab#{pad}abababab" => "<$1\\1>#{pad}<$1\\1><$1\\1>", "aba" => "aba"}.each do |body, want|
        rules.rewrite_request_body(body.to_slice, "").should eq(want.to_slice)
      end
    end
  end

  it "reports no body rewrite when only head rules exist" do
    with_store do |store|
      rules = Gori::Rules.load(store)
      rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head, "A", "B")
      rules.rewrites_request_body?.should be_false
      rules.rewrites_response_body?.should be_false
      body = "A body with A".to_slice
      rules.rewrite_request_body(body, "").should eq(body) # inert fast path
    end
  end

  it "returns the same bytes when nothing matches (P7)" do
    with_store do |store|
      rules = Gori::Rules.load(store)
      rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head, "absent", "x")
      head = "GET / HTTP/1.1\r\nHost: a\r\n\r\n".to_slice
      rules.rewrite_request(head, "").should eq(head)
    end
  end

  it "persists, toggles, and removes rules across reload" do
    with_store do |store|
      r1 = Gori::Rules.load(store)
      r1.add(Gori::Store::RuleTarget::Response, Gori::Store::RulePart::Body, "A", "B")
      id = r1.rules.first.id

      r2 = Gori::Rules.load(store)
      r2.rules.size.should eq(1)
      r2.rules.first.enabled?.should be_true
      r2.rules.first.target.should eq(Gori::Store::RuleTarget::Response)
      r2.rules.first.part.should eq(Gori::Store::RulePart::Body)
      r2.rewrites_response_body?.should be_true

      r2.toggle(id)
      r2.active?.should be_false # disabled → lens inert
      r2.rewrites_response_body?.should be_false
      body = "A".to_slice
      r2.rewrite_response_body(body, "").should eq(body)
      Gori::Rules.load(store).rules.first.enabled?.should be_false

      r2.remove(id)
      r2.rules.should be_empty
      Gori::Rules.load(store).rules.should be_empty
    end
  end

  it "replaces with a regex and $1 capture-group interpolation" do
    with_store do |store|
      rules = Gori::Rules.load(store)
      rules.add(Gori::Store::RuleTarget::Response, Gori::Store::RulePart::Head,
        "Server: (\\S+)", "Server: gori-$1", match_kind: Gori::Store::MatchKind::Regex)
      resp = "HTTP/1.1 200 OK\r\nServer: nginx\r\n\r\n".to_slice
      String.new(rules.rewrite_response(resp, "")).should contain("Server: gori-nginx")
    end
  end

  it "adds, sets, and removes headers by name" do
    with_store do |store|
      rules = Gori::Rules.load(store)
      rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head,
        "X-Trace", "on", op: Gori::Store::RuleOp::AddHeader)
      rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head,
        "user-agent", "gori", op: Gori::Store::RuleOp::SetHeader)
      rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head,
        "Cookie", "", op: Gori::Store::RuleOp::RemoveHeader)

      req = "GET / HTTP/1.1\r\nHost: a\r\nUser-Agent: curl/8\r\nCookie: sid=1\r\n\r\n".to_slice
      out = String.new(rules.rewrite_request(req, ""))
      out.should contain("X-Trace: on")      # added before the blank line
      out.should contain("User-Agent: gori") # value replaced, original name casing kept
      out.should_not contain("Cookie:")      # removed
      out.should contain("Host: a")          # untouched
    end
  end

  # A head is SUPPOSED to be CRLF the whole way down, but a bare-LF header line is exactly the
  # shape a smuggling probe puts on the wire — and gori is the tool an operator points at one.
  # The three header ops used to split the head on ONE spelling (`eol_of`, answered for the
  # whole head), so a single bare-LF break made them read two headers as one line.
  it "treats a bare-LF header line as its own line, in every header op" do
    with_store do |store|
      rules = Gori::Rules.load(store)
      rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head,
        "Host", "", op: Gori::Store::RuleOp::RemoveHeader)
      mixed = "GET / HTTP/1.1\r\nHost: a\nX-Keep: 1\r\n\r\n".to_slice
      # `X-Keep` used to go with it: the two were one "line" after a CRLF split.
      String.new(rules.rewrite_request(mixed, "")).should eq("GET / HTTP/1.1\r\nX-Keep: 1\r\n\r\n")
    end

    with_store do |store|
      rules = Gori::Rules.load(store)
      rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head,
        "Host", "z", op: Gori::Store::RuleOp::SetHeader)
      mixed = "GET / HTTP/1.1\r\nHost: a\nX-Keep: 1\r\n\r\n".to_slice
      # …and `set_header` overwrote it out of existence, which is worse: nothing says it went.
      # Each line keeps the terminator it arrived with (P7).
      String.new(rules.rewrite_request(mixed, "")).should eq("GET / HTTP/1.1\r\nHost: z\nX-Keep: 1\r\n\r\n")
    end
  end
  # An obs-fold continuation (RFC 9112 §5.2: a header line starting with SP/HTAB is part of the
  # PREVIOUS field's value, never a header of its own) is the OTHER line view one message can
  # carry, and the three header ops used to read it as an independent header line. The failures
  # are silent and they land on the RESPONSE leg, which is where they are reachable: the request
  # leg is guarded (`Codec::Body.request_framing` raises on `Http1.obfuscated_header?`, and
  # `restore_framing_headers` re-pins CL/TE afterwards), the response leg has no counterpart, and
  # `Http1.framing_ambiguous?` only ever looks at the FRAMING headers — so a folded
  # Content-Security-Policy / Set-Cookie / X-Frame-Options rides straight through it.
  # `Env.fold_or_blank?` writes the same rule down one file over, and for the same reason.
  it "reads an obs-fold continuation as part of the field above it, in every header op" do
    # (a) remove: the continuation goes with the field it continued. Left behind it becomes the
    # FIRST header line of a head gori itself manufactured as malformed.
    with_store do |store|
      rules = Gori::Rules.load(store)
      rules.add(Gori::Store::RuleTarget::Response, Gori::Store::RulePart::Head,
        "Content-Security-Policy", "", op: Gori::Store::RuleOp::RemoveHeader)
      folded = ("HTTP/1.1 200 OK\r\nContent-Security-Policy: default-src 'self';\r\n" \
                " script-src 'none'\r\nX-Other: 1\r\n\r\n").to_slice
      String.new(rules.rewrite_response(folded, ""))
        .should eq("HTTP/1.1 200 OK\r\nX-Other: 1\r\n\r\n")
    end

    # (b) set: the continuation is part of the value being replaced, so it goes with it. Kept,
    # `Content-Length: 3` above a `\r\n 5\r\n` unfolds to `3 5` in a lenient recipient — gori
    # manufacturing exactly the framing disagreement it exists to find.
    with_store do |store|
      rules = Gori::Rules.load(store)
      rules.add(Gori::Store::RuleTarget::Response, Gori::Store::RulePart::Head,
        "Content-Length", "3", op: Gori::Store::RuleOp::SetHeader)
      folded = "HTTP/1.1 200 OK\r\nContent-Length: 12\r\n 5\r\nX-Other: 1\r\n\r\n".to_slice
      String.new(rules.rewrite_response(folded, ""))
        .should eq("HTTP/1.1 200 OK\r\nContent-Length: 3\r\nX-Other: 1\r\n\r\n")
    end

    # (c) the NAME test: `ln[0, ci].strip` matched a continuation that happens to carry a colon,
    # so `found` went true on a line that is not a header — the operator's `X-Inner` control was
    # never added to the wire at all, and `X-Note`'s value was silently rewritten in its place.
    with_store do |store|
      rules = Gori::Rules.load(store)
      rules.add(Gori::Store::RuleTarget::Response, Gori::Store::RulePart::Head,
        "X-Inner", "pwn", op: Gori::Store::RuleOp::SetHeader)
      folded = "HTTP/1.1 200 OK\r\nX-Note: hello\r\n X-Inner: folded\r\n\r\n".to_slice
      String.new(rules.rewrite_response(folded, ""))
        .should eq("HTTP/1.1 200 OK\r\nX-Note: hello\r\n X-Inner: folded\r\nX-Inner: pwn\r\n\r\n")
    end

    # A HTAB-led continuation is the same field-value continuation as an SP-led one, and a
    # continuation directly under the START line belongs to no field at all — neither may be
    # read as a header name.
    with_store do |store|
      rules = Gori::Rules.load(store)
      rules.add(Gori::Store::RuleTarget::Response, Gori::Store::RulePart::Head,
        "X-Fold", "", op: Gori::Store::RuleOp::RemoveHeader)
      folded = "HTTP/1.1 200 OK\r\n\tX-Fold: orphan\r\nX-Fold: real\r\n\tmore\r\nX-Other: 1\r\n\r\n".to_slice
      String.new(rules.rewrite_response(folded, ""))
        .should eq("HTTP/1.1 200 OK\r\n\tX-Fold: orphan\r\nX-Other: 1\r\n\r\n")
    end
  end

  # `add_header` located the blank line with `rindex(eol + eol)`, one spelling for the whole
  # head, so a head terminated `\n\n` with a CRLF anywhere above it had the new header appended
  # AFTER the terminator — into the BODY, where an origin never reads it as a header at all.
  it "puts an added header before the blank line whichever way the terminator is spelled" do
    with_store do |store|
      rules = Gori::Rules.load(store)
      rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head,
        "X-Trace", "on", op: Gori::Store::RuleOp::AddHeader)
      String.new(rules.rewrite_request("GET / HTTP/1.1\r\nHost: a\n\n".to_slice, ""))
        .should eq("GET / HTTP/1.1\r\nHost: a\nX-Trace: on\r\n\n")
      String.new(rules.rewrite_request("GET / HTTP/1.1\r\nHost: a\r\n\r\n".to_slice, ""))
        .should eq("GET / HTTP/1.1\r\nHost: a\r\nX-Trace: on\r\n\r\n")
      String.new(rules.rewrite_request("GET / HTTP/1.1\nHost: a\n\n".to_slice, ""))
        .should eq("GET / HTTP/1.1\nHost: a\nX-Trace: on\n\n")
      # A head with no terminator at all — what the preview seam hands `apply` after
      # `split_message` has taken the blank line off. Trailing bare LF, CRLF above it.
      rules.transform_message("GET / HTTP/1.1\r\nHost: a\n", Gori::Store::RuleTarget::Request, "")
        .should eq("GET / HTTP/1.1\r\nHost: a\nX-Trace: on\r\n")
    end
  end

  # `transform_message` has two callers and they are not the same kind of act: the Rewriter's
  # OUTPUT pane redraws a sample (`run_hooks: false`), and MCP `send_request{apply_rules:true}`
  # puts bytes on a socket. A rule blocked on an unbound `$NAME` is SKIPPED on both — but the
  # event that says so was suppressed for both, so the one that was a real send injected
  # nothing and reported nothing, while the identical rule on the proxy path writes a row.
  describe "a rule refused at a real send through transform_message" do
    it "writes the refusal event a redraw suppresses" do
      with_store do |store|
        b = Gori::Bindings.load(store)
        b.add("SESSION", "", Gori::ExtractKind::Cookie, "sid").should be_nil
        with_layer(b) do
          rules = Gori::Rules.new(store, store.match_rules)
          rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head, "X-Auth",
            "$SESSION", Gori::Store::RuleOp::SetHeader, Gori::Store::MatchKind::Literal,
            "inject", "", "")
          sample = "GET /a HTTP/1.1\r\nHost: acme.test\r\n\r\n"

          # The redraw stays silent — it runs once per frame.
          rules.transform_message(sample, Gori::Store::RuleTarget::Request, "acme.test",
            run_hooks: false)
          store.events_after(0, 50).any? { |e| e.kind == "unbound" }.should be_false

          # The send does not: the header never went out and nothing else would say so.
          out = rules.transform_message(sample, Gori::Store::RuleTarget::Request, "acme.test")
          out.should_not contain("X-Auth")
          ev = store.events_after(0, 50).find { |e| e.kind == "unbound" }.not_nil!
          ev.message.should eq(%(rewrite rule "inject" not applied: $SESSION is not bound yet))
        end
      end
    end

    # Disabling the writer un-declares the name; the rule used to apply and put the literal
    # `$SESSION` in the header, where an unbound name skips it.
    # The disabled name is skipped ONLY as an unbound binding: an env var of the same name is the
    # operator's bytes and still goes in verbatim, with no boundary refusal (P7).
    it "still injects an env var that shares a disabled binding's name, verbatim" do
      with_store do |store|
        b = Gori::Bindings.load(store)
        b.add("SESSION", "", Gori::ExtractKind::Cookie, "sid").should be_nil
        b.toggle(b.rules.first.id)
        Gori::Settings.env_vars = [{"SESSION", "a\r\nX-Admin: 1"}]
        begin
          with_layer(b) do
            rules = Gori::Rules.new(store, store.match_rules)
            rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head, "X-Auth",
              "$SESSION", Gori::Store::RuleOp::SetHeader, Gori::Store::MatchKind::Literal,
              "inject", "", "")
            out = rules.transform_message("GET /a HTTP/1.1\r\nHost: acme.test\r\n\r\n",
              Gori::Store::RuleTarget::Request, "acme.test")
            out.should contain("X-Admin: 1")
            store.events_after(0, 50).any? { |e| e.kind == "boundary_refused" || e.kind == "unbound" }.should be_false
          end
        ensure
          Gori::Settings.env_vars = [] of {String, String}
        end
      end
    end

    it "skips a rule whose binding's extract rule is disabled" do
      with_store do |store|
        b = Gori::Bindings.load(store)
        b.add("SESSION", "", Gori::ExtractKind::Cookie, "sid").should be_nil
        b.toggle(b.rules.first.id)
        with_layer(b) do
          rules = Gori::Rules.new(store, store.match_rules)
          rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head, "X-Auth",
            "$SESSION", Gori::Store::RuleOp::SetHeader, Gori::Store::MatchKind::Literal,
            "inject", "", "")
          out = rules.transform_message("GET /a HTTP/1.1\r\nHost: acme.test\r\n\r\n",
            Gori::Store::RuleTarget::Request, "acme.test")
          out.should_not contain("X-Auth")
          ev = store.events_after(0, 50).find { |e| e.kind == "unbound" }.not_nil!
          ev.message.should eq(%(rewrite rule "inject" not applied: the extract rule declaring $SESSION is disabled))
        end
      end
    end
  end

  it "reorders rules in apply order" do
    with_store do |store|
      rules = Gori::Rules.load(store)
      rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head, "A", "1")
      rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head, "B", "2")
      rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head, "C", "3")
      rules.rules.map(&.pattern).should eq(%w[A B C])

      last = rules.rules.last.id
      rules.move(last, -1) # C moves up one
      rules.rules.map(&.pattern).should eq(%w[A C B])
      # order survives a reload
      Gori::Rules.load(store).rules.map(&.pattern).should eq(%w[A C B])
    end
  end

  it "scopes a rule to a matching host glob" do
    with_store do |store|
      rules = Gori::Rules.load(store)
      rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head,
        "X-Env", "prod", op: Gori::Store::RuleOp::AddHeader, host: "*.example.com")
      req = "GET / HTTP/1.1\r\nHost: a\r\n\r\n".to_slice
      String.new(rules.rewrite_request(req, "api.example.com")).should contain("X-Env: prod")
      # a non-matching host is byte-identical (same slice returned)
      rules.rewrite_request(req, "other.test").should eq(req)
    end
  end

  it "reload picks up an external edit on the SAME live instance (TUI 'r' key / headless capture's periodic reload)" do
    with_store do |store|
      # `live` stands in for the Rules object a Session hands to the proxy pipeline —
      # held for a while, never re-`load`ed. `editor` stands in for a separate `gori run
      # rewriter add` process (or the TUI's own editor) writing to the SAME store.
      live = Gori::Rules.load(store)
      live.active?.should be_false

      editor = Gori::Rules.load(store)
      editor.add(Gori::Store::RuleTarget::Response, Gori::Store::RulePart::Head, "Server: nginx", "Server: gori")

      resp = "HTTP/1.1 200 OK\r\nServer: nginx\r\n\r\n".to_slice
      # the external add is invisible to `live` until it reloads
      live.active?.should be_false
      live.rewrite_response(resp, "").should eq(resp)

      live.reload
      live.active?.should be_true
      String.new(live.rewrite_response(resp, "")).should contain("Server: gori")

      # disabling externally is picked up the same way
      id = live.rules.first.id
      editor.toggle(id)
      live.active?.should be_true # still stale
      live.reload
      live.active?.should be_false
      live.rewrite_response(resp, "").should eq(resp)
    end
  end

  # The preview splits where the proxy does (`Env.head_body_separator`): behind a mixed
  # `\n\r\n` the body is the body, so a head rule leaves it alone and the separator survives.
  it "splits a preview sample at a mixed LF-CRLF blank line" do
    with_store do |store|
      rules = Gori::Rules.load(store)
      rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head, "q", "Q")
      rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Body, "b", "B")
      rules.transform_message("GET / HTTP/1.1\r\nHost: q\n\r\nq b", Gori::Store::RuleTarget::Request, "")
        .should eq("GET / HTTP/1.1\r\nHost: Q\n\r\nq B")
    end
  end

  it "transforms a full HTTP message for the live preview (head + body seams)" do
    with_store do |store|
      rules = Gori::Rules.load(store)
      rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head,
        "Host: example.com", "Host: evil.test")
      rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Body,
        "hello", "hola")
      sample = "GET / HTTP/1.1\r\nHost: example.com\r\n\r\nhello world"
      out = rules.transform_message(sample, Gori::Store::RuleTarget::Request, "example.com")
      out.should contain("Host: evil.test")
      out.should contain("hola world")
      out.should_not contain("hello world")
      # disabled rules are skipped
      id = rules.rules.find(&.part.body?).not_nil!.id
      rules.toggle(id)
      out2 = rules.transform_message(sample, Gori::Store::RuleTarget::Request, "example.com")
      out2.should contain("hello world")
      # response rules do not touch a request preview
      rules.add(Gori::Store::RuleTarget::Response, Gori::Store::RulePart::Body, "hello", "nope")
      out3 = rules.transform_message(sample, Gori::Store::RuleTarget::Request, "example.com")
      out3.should contain("hello world")
      out3.should_not contain("nope")
    end
  end

  # --- part: ws (#500 step 1) ----------------------------------------------

  describe "the ws part" do
    # THE regression this member exists to prevent. Folding a WS message into RulePart::Body
    # would have made every `reqbody:` rule an operator already has start rewriting frames.
    it "leaves a WebSocket message alone for a BODY rule, and a body alone for a WS rule" do
      with_store do |store|
        rules = Gori::Rules.load(store)
        rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Body, "secret", "REDACTED")
        rules.add(Gori::Store::RuleTarget::Response, Gori::Store::RulePart::Body, "secret", "REDACTED")

        # the body rules are live...
        rules.rewrites_request_body?.should be_true
        String.new(rules.rewrite_request_body("a secret value".to_slice, "acme.test"))
          .should eq("a REDACTED value")
        # ...and reach no WS message, on either direction or any host
        rules.rewrites_ws_out_for_host?("acme.test").should be_false
        rules.rewrites_ws_in_for_host?("acme.test").should be_false
        msg = "a secret value".to_slice
        rules.rewrite_ws_out(msg, "acme.test").should eq(msg)
        rules.rewrite_ws_in(msg, "acme.test").should eq(msg)

        # and the converse: a ws rule never reaches the entity body or the heads
        rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Ws, "ping", "pong")
        body = "ping me".to_slice
        String.new(rules.rewrite_request_body(body, "acme.test")).should eq("ping me")
        head = "POST / HTTP/1.1\r\nX-Note: ping\r\n\r\n".to_slice
        rules.rewrite_request(head, "acme.test").should eq(head)
      end
    end

    it "maps target onto direction: request = out (client→server), response = in" do
      with_store do |store|
        rules = Gori::Rules.load(store)
        rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Ws, "up", "UP")
        rules.add(Gori::Store::RuleTarget::Response, Gori::Store::RulePart::Ws, "down", "DOWN")

        rules.rewrites_ws_out_for_host?("acme.test").should be_true
        rules.rewrites_ws_in_for_host?("acme.test").should be_true
        String.new(rules.rewrite_ws_out("up down".to_slice, "acme.test")).should eq("UP down")
        String.new(rules.rewrite_ws_in("up down".to_slice, "acme.test")).should eq("up DOWN")
      end
    end

    it "scopes the per-socket gate to the host glob, so an unrelated socket keeps streaming" do
      with_store do |store|
        rules = Gori::Rules.load(store)
        rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Ws, "a", "b",
          host: "*.acme.test")
        rules.rewrites_ws_out_for_host?("ws.acme.test").should be_true
        rules.rewrites_ws_out_for_host?("other.test").should be_false
        # and the rewrite itself agrees with the gate
        rules.rewrite_ws_out("a".to_slice, "other.test").should eq("a".to_slice)
      end
    end

    # `rules.cr`'s filter used to read `!(part.body? && r.op.header?)`. For a part that is
    # neither head nor body that predicate is FALSE, so a header op would have passed the
    # filter and spliced `Name: value` into the payload.
    it "never lets a header op reach a WS payload" do
      with_store do |store|
        rules = Gori::Rules.load(store)
        # persisted directly: `add` normalizes a header op to head, so this is the shape a
        # hand-edited row (or a future surface that forgets the guard) could still produce.
        store.insert_rule(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Ws,
          "X-Trace", "on", Gori::Store::RuleOp::AddHeader)
        rules.reload
        payload = %({"cmd":"subscribe"}).to_slice
        rules.rewrite_ws_out(payload, "acme.test").should eq(payload)
      end
    end

    it "passes a non-UTF-8 payload through untouched instead of scrubbing it to U+FFFD" do
      with_store do |store|
        rules = Gori::Rules.load(store)
        rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Ws, "zzz", "yyy")
        payload = Bytes[0x7b, 0xff, 0xfe, 0x7d] # `{`, two invalid bytes, `}`
        rules.rewrite_ws_out(payload, "acme.test").should eq(payload)
      end
    end

    it "gives a ws rule its own badge instead of rendering it as a head rule" do
      Gori::Store::RulePart::Head.badge.should eq('H')
      Gori::Store::RulePart::Body.badge.should eq('B')
      Gori::Store::RulePart::Ws.badge.should eq('W')
      Gori::Store::RulePart.from_label("ws").should eq(Gori::Store::RulePart::Ws)
      Gori::Store::RulePart::Ws.label.should eq("ws")
    end

    it "counts WS messages, not flow bodies, in the rule preview" do
      with_store do |store|
        flow = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_000_i64, scheme: "http", host: "acme.test", port: 80,
          method: "GET", target: "/ws", http_version: "HTTP/1.1",
          head: "GET /ws HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: flow, status: 101,
          head: "HTTP/1.1 101 Switching Protocols\r\n\r\n".to_slice, body: nil))
        store.insert_ws_message(flow, "out", 1, %({"cmd":"ping"}).to_slice)
        store.insert_ws_message(flow, "in", 1, %({"ack":true}).to_slice)
        store.flush

        rules = Gori::Rules.load(store)
        hit = Gori::Store::MatchRule.new(0_i64, true, Gori::Store::RuleTarget::Request,
          Gori::Store::RulePart::Ws, "ping", "pong")
        rules.preview(hit).matched.should eq(1)
        # the same pattern on the OTHER direction matches nothing — direction is the target
        miss = Gori::Store::MatchRule.new(0_i64, true, Gori::Store::RuleTarget::Response,
          Gori::Store::RulePart::Ws, "ping", "pong")
        rules.preview(miss).matched.should eq(0)
      end
    end

    # An injected frame (#1630) bypasses Match & Replace, so a preview counting it promises a
    # rewrite the proxy never made.
    it "does not count a frame gori injected in the rule preview" do
      with_store do |store|
        flow = store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_000_i64, scheme: "http", host: "acme.test", port: 80,
          method: "GET", target: "/ws", http_version: "HTTP/1.1",
          head: "GET /ws HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
        store.update_response(Gori::Store::CapturedResponse.new(
          flow_id: flow, status: 101,
          head: "HTTP/1.1 101 Switching Protocols\r\n\r\n".to_slice, body: nil))
        store.insert_ws_message(flow, "out", 1, %({"cmd":"ping"}).to_slice, origin: Gori::Store::WsMessage::ORIGIN_GORI)
        store.flush

        rule = Gori::Store::MatchRule.new(0_i64, true, Gori::Store::RuleTarget::Request,
          Gori::Store::RulePart::Ws, "ping", "pong")
        Gori::Rules.load(store).preview(rule).matched.should eq(0)
      end
    end

    # A plain-HTTP forward-proxy flow is recorded absolute-form, while the proxy matches every
    # rule on the origin-form head it forwards: a mock drafted from that very flow claimed it
    # live and previewed 0.
    it "previews a request-head rule against the origin-form head the proxy matches" do
      with_store do |store|
        store.insert_flow(Gori::Store::CapturedRequest.new(
          created_at: 1_000_i64, scheme: "http", host: "plain.test", port: 80,
          method: "GET", target: "http://plain.test/api/me?x=1", http_version: "HTTP/1.1",
          head: "GET http://plain.test/api/me?x=1 HTTP/1.1\r\nHost: plain.test\r\n\r\n".to_slice,
          source: Gori::FlowSource::Kind::Proxy))
        store.flush

        rules = Gori::Rules.load(store)
        stub = Gori::Store::MatchRule.new(0_i64, true, Gori::Store::RuleTarget::Request,
          Gori::Store::RulePart::Head, Gori::MockFromFlow.request_pattern("GET", "http://plain.test/api/me?x=1"),
          "200 OK\n\nhi", Gori::Store::RuleOp::ShortCircuit, Gori::Store::MatchKind::Regex)
        rules.preview(stub).matched.should eq(1)
        replace = Gori::Store::MatchRule.new(0_i64, true, Gori::Store::RuleTarget::Request,
          Gori::Store::RulePart::Head, "GET /api/", "GET /v2/")
        rules.preview(replace).matched.should eq(1)
      end
    end

    # The proxy de-chunks before a body rule and refuses a compressed body; the preview read
    # the stored wire form, so a json op never matched a chunked body the proxy did edit.
    it "previews a body rule against the entity the proxy rewrites" do
      with_store do |store|
        add = ->(head : String, body : String) do
          id = store.insert_flow(Gori::Store::CapturedRequest.new(
            created_at: 1_000_i64, scheme: "http", host: "acme.test", port: 80,
            method: "GET", target: "/x", http_version: "HTTP/1.1",
            head: "GET /x HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice, source: Gori::FlowSource::Kind::Proxy))
          store.update_response(Gori::Store::CapturedResponse.new(flow_id: id, status: 200,
            head: "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n#{head}\r\n".to_slice, body: body.to_slice))
        end
        add.call("Transfer-Encoding: chunked\r\n", "E\r\n{\"role\":\"usr\"}\r\n0\r\n\r\n")
        add.call("Content-Encoding: gzip\r\n", %({"role":"usr"}))
        add.call("", %({"role":"usr","pad":"#{"x" * Gori::Rules::RULE_PREVIEW_BODY_MAX}"}))
        store.flush

        rules = Gori::Rules.load(store)
        json = Gori::Store::MatchRule.new(0_i64, true, Gori::Store::RuleTarget::Response,
          Gori::Store::RulePart::Body, "role", %("admin"), Gori::Store::RuleOp::JsonSet)
        pv = rules.preview(json)
        {pv.scanned, pv.matched}.should eq({2, 1}) # the cut body is left out, not a miss
        # #1699: a skip is not the 500-row cap — every stored flow was read.
        {pv.skipped, pv.capped}.should eq({1, false})
        literal = Gori::Store::MatchRule.new(0_i64, true, Gori::Store::RuleTarget::Response,
          Gori::Store::RulePart::Body, "usr", "admin")
        pv = rules.preview(literal)
        {pv.scanned, pv.matched}.should eq({3, 2}) # not the gzip one
        {pv.skipped, pv.capped}.should eq({0, false})
        rules.preview(literal, 2).capped.should be_true # older flows exist it never read
        rules.preview(literal, 3).capped.should be_false

        # Judged off the row, so a flow the rule is not scoped to is a miss, never a cut body.
        elsewhere = Gori::Store::MatchRule.new(0_i64, true, Gori::Store::RuleTarget::Response,
          Gori::Store::RulePart::Body, "role", %("admin"), Gori::Store::RuleOp::JsonSet, host: "other.test")
        pv = rules.preview(elsewhere)
        {pv.scanned, pv.matched, pv.skipped}.should eq({3, 0, 0})
        # A replacement equal to what it matched changes nothing, however often it matches.
        [{"usr", "usr", 0}, {"u.r", "usr", 0}, {"[a-z]+", "usr", 2}, {"(u)sr", "\\1sr", 0}, {"(u)sr", "\\1", 2}].each do |pattern, repl, want|
          rule = Gori::Store::MatchRule.new(0_i64, true, Gori::Store::RuleTarget::Response,
            Gori::Store::RulePart::Body, pattern, repl, Gori::Store::RuleOp::Replace,
            pattern == "usr" ? Gori::Store::MatchKind::Literal : Gori::Store::MatchKind::Regex)
          rules.preview(rule).matched.should eq(want), pattern
        end
      end
    end
  end

  # --- scope: the global library + this project's overrides ------------------------------
  # A global rule lives in settings.json and applies in EVERY project; a project rule is a
  # `match_rules` row. `Rules.merged` is what folds them into the one list the proxy reads.
  describe "rule scope" do
    it "applies global rules before project rules, and rewrites with both" do
      with_globals do
        with_store do |store|
          rules = Gori::Rules.load(store)
          rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head,
            "X-One: a", "X-One: b", scope: Gori::Store::RuleScope::Global)
          rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head,
            "X-One: b", "X-One: c")

          rules.rules.map(&.scope).should eq([Gori::Store::RuleScope::Global,
                                              Gori::Store::RuleScope::Project])
          # b→c only fires because a→b ran first: the order is the whole claim.
          head = "GET / HTTP/1.1\r\nHost: acme.test\r\nX-One: a\r\n\r\n".to_slice
          String.new(rules.rewrite_request(head, "acme.test")).should contain("X-One: c")
        end
      end
    end

    it "toggles a global rule per project without touching its default" do
      with_globals do
        with_store do |store|
          rules = Gori::Rules.load(store)
          rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head,
            "A", "B", scope: Gori::Store::RuleScope::Global)
          id = rules.rules.first.id

          rules.toggle(id, Gori::Store::RuleScope::Global).should be_true
          rules.rules.first.enabled?.should be_false
          rules.rules.first.overridden?.should be_true
          # the LIBRARY still says on — only this project disagrees
          Gori::Settings.rewriter_rules.first.enabled.should be_true
          store.rewriter_overrides[id].should be_false

          # Toggling back AGREES with the default, so the override is dropped rather than
          # pinned — this project follows a later change to the default again.
          rules.toggle(id, Gori::Store::RuleScope::Global).should be_true
          rules.rules.first.enabled?.should be_true
          rules.rules.first.overridden?.should be_false
          store.rewriter_overrides.should be_empty
        end
      end
    end

    it "flips the global default for projects that have not overridden it" do
      with_globals do
        with_store do |store|
          rules = Gori::Rules.load(store)
          rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head,
            "A", "B", scope: Gori::Store::RuleScope::Global)
          id = rules.rules.first.id
          rules.toggle_default(id).should be_true
          rules.rules.first.enabled?.should be_false
          rules.rules.first.overridden?.should be_false
          rules.active?.should be_false
        end
      end
    end

    it "moves a rule between scopes, keeping its fields and its state here" do
      with_globals do
        with_store do |store|
          rules = Gori::Rules.load(store)
          rules.add(Gori::Store::RuleTarget::Response, Gori::Store::RulePart::Head,
            "Server: nginx", "Server: gori", name: "mask")
          rule = rules.rules.first
          rules.set_scope(rule, Gori::Store::RuleScope::Global).should be_true

          rules.rules.size.should eq(1)
          moved = rules.rules.first
          moved.global?.should be_true
          moved.name.should eq("mask")
          moved.replacement.should eq("Server: gori")
          store.match_rules.should be_empty # gone from the project table, not copied

          # …and back, which also takes it out of every other project
          rules.set_scope(moved, Gori::Store::RuleScope::Project).should be_true
          rules.rules.first.scope.project?.should be_true
          Gori::Settings.rewriter_rules.should be_empty
        end
      end
    end

    # A re-home is two writes in two different stores, and the ordering only covers the FIRST
    # one failing. When the copy commits and the source then refuses the delete, the rule is in
    # BOTH scopes — `merged` lists it twice and the proxy applies it twice — while both callers
    # (`rewriter_scope_toggle`, `apply_rewriter_rule`) read the false and say "the rule is
    # unchanged" / "it is still global". A rewrite running twice is the kind of thing that
    # shows up much later as a doubled header, so the copy is undone before returning.
    #
    # Driven through a stale global id, which is the real way this happens: another surface
    # (MCP, a second gori) deleted the rule after this list was built. `delete_rewriter_rule`
    # answers false without touching anything, exactly as a refused write does.
    it "undoes the copy when the source refuses the delete, rather than leaving the rule in both scopes" do
      with_globals do
        with_store do |store|
          rules = Gori::Rules.load(store)
          rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head,
            "A", "B", name: "twin", scope: Gori::Store::RuleScope::Global)
          rule = rules.rules.first

          # …and it is gone from the library before the move lands. From the FILE as well as
          # from memory: `delete_rewriter_rule` re-reads its section before it touches anything
          # (so two processes cannot collide on a rule id), so a memory-only clear is no longer
          # the peer delete this is simulating — the re-read would just put the rule back. The
          # counter stays where the add left it, exactly as a real delete leaves it.
          Gori::Settings.rewriter_rules = [] of Gori::Settings::RewriterRule
          File.write(Gori::Settings.path, %({"rewriter":{"next_rule_id":2,"rules":[]}}))

          rules.set_scope(rule, Gori::Store::RuleScope::Project).should be_false
          store.match_rules.should be_empty # the copy was rolled back, not left behind
          rules.rules.should be_empty
        end
      end
    end

    # `remove` on a global rule sweeps this project's override with it. That sweep is right for
    # one of the two ways the delete answers false (no such rule) and wrong for the other
    # (settings.json not writable): there the rule is still in the library, and dropping the
    # override puts this project back on the library's default — a rule the operator switched
    # OFF here turns back ON and resumes rewriting live traffic.
    it "keeps this project's override when a global delete does not commit" do
      with_globals do
        with_store do |store|
          rules = Gori::Rules.load(store)
          rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head,
            "A", "B", scope: Gori::Store::RuleScope::Global)
          id = rules.rules.first.id
          rules.toggle(id, Gori::Store::RuleScope::Global).should be_true
          store.rewriter_overrides[id]?.should be_false # off HERE, on everywhere else

          # Point settings at a path whose parent is a plain file, so `save` fails and
          # `delete_rewriter_rule` answers false for the OTHER reason.
          blocker = File.tempname("gori-settings-blocked", "")
          File.write(blocker, "")
          before = Gori::Settings.path_override
          begin
            Gori::Settings.path_override = File.join(blocker, "settings.json")
            rules.remove(id, Gori::Store::RuleScope::Global).should be_false
          ensure
            Gori::Settings.path_override = before
            File.delete?(blocker)
          end

          store.rewriter_overrides[id]?.should be_false # still off here
        end
      end
    end

    it "reorders within a scope only" do
      with_globals do
        with_store do |store|
          rules = Gori::Rules.load(store)
          rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head,
            "A", "1", scope: Gori::Store::RuleScope::Global)
          rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head,
            "B", "2", scope: Gori::Store::RuleScope::Global)
          rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head, "C", "3")

          last_global = rules.rules[1]
          # down from the last global rule would cross into the project block — refused, and
          # the caller is told so rather than the cursor walking across a swap that never was
          rules.move(last_global.id, 1, Gori::Store::RuleScope::Global).should be_false
          rules.move(last_global.id, -1, Gori::Store::RuleScope::Global).should be_true
          rules.rules.map(&.pattern).should eq(["B", "A", "C"])
        end
      end
    end

    # The other way `move` can fail to move anything: the position guard is happy, the swap is
    # attempted, and `Settings.move_rewriter_rule` refuses it because settings.json will not
    # take the write. Precedence decides which of two rules touching the same header wins, so
    # answering true here leaves the operator believing an order that reverts at next start —
    # and walks the cursor across a swap that never happened.
    it "answers false when the global reorder does not reach disk" do
      with_globals do
        with_store do |store|
          rules = Gori::Rules.load(store)
          rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head,
            "A", "1", scope: Gori::Store::RuleScope::Global)
          rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head,
            "B", "2", scope: Gori::Store::RuleScope::Global)
          rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head,
            "C", "3", scope: Gori::Store::RuleScope::Global)

          # Three globals, and the MIDDLE one: neither edge of its own block, so the position
          # guard above cannot answer for it and the refusal has to come from the store.
          middle = rules.rules[1]

          # Same blocker as the refused-delete example: a settings path whose parent is a
          # plain file, so `save` fails.
          blocker = File.tempname("gori-settings-blocked", "")
          File.write(blocker, "")
          before = Gori::Settings.path_override
          begin
            Gori::Settings.path_override = File.join(blocker, "settings.json")
            rules.move(middle.id, -1, Gori::Store::RuleScope::Global).should be_false
          ensure
            Gori::Settings.path_override = before
            File.delete?(blocker)
          end

          # settings.json still holds the old precedence, so the live list must too.
          rules.rules.map(&.pattern).should eq(["A", "B", "C"])
        end
      end
    end

    it "drops this project's override when the global rule is deleted" do
      with_globals do
        with_store do |store|
          rules = Gori::Rules.load(store)
          rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head,
            "A", "B", scope: Gori::Store::RuleScope::Global)
          id = rules.rules.first.id
          rules.toggle(id, Gori::Store::RuleScope::Global)
          store.rewriter_overrides.should_not be_empty

          rules.remove(id, Gori::Store::RuleScope::Global).should be_true
          rules.rules.should be_empty
          store.rewriter_overrides.should be_empty
        end
      end
    end
  end

  # The one place a rule's {target, part} pair is settled, and every surface that creates or
  # previews a rule calls it — the TUI's Rewriter form, `gori run rewriter add|preview`, and
  # the MCP `create_rule`/`preview_rule` tools. If a surface skipped it, a header op stored
  # with `part: body` would be persisted as a body rule and cost every matching message a
  # buffer-and-reframe on the proxy hot path, to do a header edit that reads the head.
  describe "which rules changed the bytes (#1589)" do
    it "collects each rule whose output differed, keeping scope apart from id" do
      with_globals do
        with_store do |store|
          rules = Gori::Rules.load(store)
          rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head,
            "X-One: a", "X-One: b", scope: Gori::Store::RuleScope::Global)
          rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head, "X-Two: a", "X-Two: b")
          # Matches, and writes back the same bytes: not a change, so not recorded.
          rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head, "Host", "Host")
          global, project, same = rules.rules
          global.id.should eq(project.id) # two different rules, one number

          hits = [] of Gori::Store::RuleRef
          head = "GET / HTTP/1.1\r\nHost: acme.test\r\nX-One: a\r\nX-Two: a\r\n\r\n".to_slice
          rules.rewrite_request(head, "acme.test", hits)
          hits.should eq([Gori::Store::RuleRef.new(Gori::Store::RuleScope::Global, global.id),
                          Gori::Store::RuleRef.new(Gori::Store::RuleScope::Project, project.id)])
          hits.map(&.to_s).should eq(["global/#{global.id}", "project/#{project.id}"])
          hits.should_not contain(Gori::Store::RuleRef.new(same.scope, same.id))
        end
      end
    end

    it "collects nothing when no rule changes the bytes" do
      with_store do |store|
        rules = Gori::Rules.new(store, store.match_rules)
        rules.add(Gori::Store::RuleTarget::Response, Gori::Store::RulePart::Body, "absent", "x")
        hits = [] of Gori::Store::RuleRef
        body = "hello".to_slice
        rules.rewrite_response_body(body, "acme.test", hits).should eq(body)
        rules.rewrite_request(body, "acme.test", hits) # no request rule: the lock-free fast path
        hits.should be_empty
      end
    end

    it "settles the hits on the rules whose change survives into what was sent" do
      with_store do |store|
        rules = Gori::Rules.new(store, store.match_rules)
        rules.add(Gori::Store::RuleTarget::Response, Gori::Store::RulePart::Body, "a", "b")
        rules.add(Gori::Store::RuleTarget::Response, Gori::Store::RulePart::Body, "b", "a") # undoes the first
        rules.add(Gori::Store::RuleTarget::Response, Gori::Store::RulePart::Body, "x", "y")
        _, _, kept = rules.rules
        hits = [] of Gori::Store::RuleRef
        body = "a x".to_slice
        sent = rules.rewrite_response_body(body, "acme.test", hits)
        String.new(sent).should eq("a y")
        hits.size.should eq(3)
        rules.settle_hits(hits, 0, body, sent) { |b| b }
        hits.should eq([Gori::Store::RuleRef.new(kept.scope, kept.id)])

        # Every change cancelled out: nothing is left to name.
        cancelled = [] of Gori::Store::RuleRef
        rules.rewrite_response_body("a".to_slice, "acme.test", cancelled).should eq("a".to_slice)
        rules.settle_hits(cancelled, 0, "a".to_slice, "a".to_slice) { |b| b }
        cancelled.should be_empty

        # Past the bound the leave-one-out (k² applications on the proxy fiber) is skipped.
        rules.add(Gori::Store::RuleTarget::Response, Gori::Store::RulePart::Body, "z", "w")
        long = [] of Gori::Store::RuleRef
        sent = rules.rewrite_response_body("a x z".to_slice, "acme.test", long)
        rules.settle_hits(long, 0, "a x z".to_slice, sent) { |b| b }
        long.size.should eq(4)
      end
    end

    it "parses the `scope/id` spelling and refuses anything else" do
      Gori::Store::RuleRef.parse?("project/4").should eq(Gori::Store::RuleRef.new(Gori::Store::RuleScope::Project, 4_i64))
      Gori::Store::RuleRef.parse?("Global/3").should eq(Gori::Store::RuleRef.new(Gori::Store::RuleScope::Global, 3_i64))
      %w[true project project/ project/0 project/x other/4 4].each do |v|
        Gori::Store::RuleRef.parse?(v).should be_nil
      end
    end
  end

  describe ".normalize_shape" do
    it "forces a header op onto the head, whatever part was asked for" do
      [Gori::Store::RuleOp::AddHeader, Gori::Store::RuleOp::SetHeader,
       Gori::Store::RuleOp::RemoveHeader].each do |op|
        Gori::Rules.normalize_shape(op, Gori::Store::RuleTarget::Response,
          Gori::Store::RulePart::Body)
          .should eq({Gori::Store::RuleTarget::Response, Gori::Store::RulePart::Head})
      end
    end

    # A header op keeps its SIDE — "strip Content-Security-Policy" is a response rule and
    # "add X-Trace" a request one. Only the part is decided here.
    it "leaves a header op's target alone" do
      Gori::Rules.normalize_shape(Gori::Store::RuleOp::AddHeader,
        Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Ws)
        .should eq({Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head})
    end

    # A stub ANSWERS a request, so both halves are fixed: a response-side or body-part stub
    # names a message that, by the time the rule fires, does not exist.
    it "pins a short-circuit rule to the request head on both axes" do
      Gori::Rules.normalize_shape(Gori::Store::RuleOp::ShortCircuit,
        Gori::Store::RuleTarget::Response, Gori::Store::RulePart::Body)
        .should eq({Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head})
    end

    it "passes a replace rule through untouched on every part, including ws" do
      [Gori::Store::RulePart::Head, Gori::Store::RulePart::Body, Gori::Store::RulePart::Ws].each do |part|
        [Gori::Store::RuleTarget::Request, Gori::Store::RuleTarget::Response].each do |target|
          Gori::Rules.normalize_shape(Gori::Store::RuleOp::Replace, target, part)
            .should eq({target, part})
        end
      end
    end
  end
  # `normalize_shape` above is what every CRUD surface applies BEFORE a rule is written. A
  # hand-edited settings.json goes around all of them — it is a supported way to write a global
  # rule, which is why the enum fields read as the labels `gori run rewriter` prints — and
  # `parse_rewriter_rules` used to clamp the four of them INDEPENDENTLY. So `{op: "set_header",
  # part: "ws"}`, a pair the CLI and the MCP tools both refuse outright, parsed.
  #
  # It is not merely inert once parsed. `part` is what the FAST-PATH counts key on, and those
  # counts are not "which rules apply" — they are "which of gori's byte-fidelity shortcuts this
  # connection loses": `part: ws` takes `WS::Relay` off its byte-exact pump (frame boundaries,
  # mask keys, fragmentation), `part: body` buffers every body AND costs the host HTTP/2. A rule
  # that can never fire was paying all of that.
  describe "a rule whose op and part disagree" do
    it "does not take a WebSocket direction off the byte-exact pump" do
      with_globals do
        Gori::Settings.rewriter_rules = [
          Gori::Settings::RewriterRule.new(1_i64, true, "hand-edited", "request", "ws",
            "X-Bad", "v", "set_header", "literal", "", ""),
        ]
        with_store do |store|
          rules = Gori::Rules.load(store)
          rules.rewrites_ws_out_for_host?("a.test").should be_false
          # …and it never could have fired: `apply` filtered it out all along.
          payload = "hello".to_slice
          rules.rewrite_ws_out(payload, "a.test").should eq(payload)
        end
      end
    end

    it "does not buy a body buffer (or cost the host HTTP/2) for a head-only op" do
      with_globals do
        Gori::Settings.rewriter_rules = [
          Gori::Settings::RewriterRule.new(1_i64, true, "hand-edited", "request", "body",
            "X-Bad", "v", "add_header", "literal", "", ""),
        ]
        with_store do |store|
          rules = Gori::Rules.load(store)
          rules.rewrites_request_body?.should be_false
          rules.rewrites_body_for_host?("a.test").should be_false
        end
      end
    end
  end

  describe "host and direction scoped body rewrite gates" do
    it "only selects body rules for the current host and direction" do
      with_store do |store|
        store.insert_rule(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Body,
          "upload-secret", "masked", host: "upload.test")
        store.insert_rule(Gori::Store::RuleTarget::Response, Gori::Store::RulePart::Body,
          "download-secret", "masked", host: "download.test")
        rules = Gori::Rules.load(store)

        rules.rewrites_request_body_for_host?("upload.test").should be_true
        rules.rewrites_request_body_for_host?("download.test").should be_false
        rules.rewrites_response_body_for_host?("download.test").should be_true
        rules.rewrites_response_body_for_host?("upload.test").should be_false
        # The h2 downgrade question remains intentionally combined across both directions.
        rules.rewrites_body_for_host?("upload.test").should be_true
        rules.rewrites_body_for_host?("download.test").should be_true
      end
    end
  end

  # `match_rules` carries no CHECK constraint on its enum fields, so a hand-edited DB or a
  # project file written by a newer build can hold labels this binary does not know. Keep the
  # safe fallback projections for callers, but also retain the labels and make the rule inert.
  describe "a stored rule whose enum labels have drifted" do
    it "keeps the raw labels beside fallback projections rather than raising" do
      with_store do |store|
        store.insert_rule(Gori::Store::RuleTarget::Response, Gori::Store::RulePart::Body,
          "foo", "bar", name: "t")
        store.@db.exec("UPDATE match_rules SET target = 'bogus', part = 'bogus'")
        rules = store.match_rules
        rules.size.should eq(1)
        rules.first.target.should eq(Gori::Store::RuleTarget::Request)
        rules.first.part.should eq(Gori::Store::RulePart::Head)
        rules.first.target_label.should eq("bogus")
        rules.first.part_label.should eq("bogus")
        rules.first.inert?.should be_true
      end
    end

    it "still reads every label it does know" do
      Gori::Store::RuleTarget.from_label("request").should eq(Gori::Store::RuleTarget::Request)
      Gori::Store::RuleTarget.from_label("response").should eq(Gori::Store::RuleTarget::Response)
      Gori::Store::RulePart.from_label("head").should eq(Gori::Store::RulePart::Head)
      Gori::Store::RulePart.from_label("body").should eq(Gori::Store::RulePart::Body)
      Gori::Store::RulePart.from_label("ws").should eq(Gori::Store::RulePart::Ws)
    end

    it "preserves future op and shape labels and skips each inert row on live traffic" do
      with_store do |store|
        unknown_op = store.insert_rule(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head,
          "POST /pay", "HTTP/1.1 200 OK\r\n\r\nlocal stub", name: "future stub")
        unknown_target = store.insert_rule(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head,
          "POST /pay", "changed", name: "future side")
        unknown_part = store.insert_rule(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head,
          "POST /pay", "changed", name: "future part")
        unknown_match = store.insert_rule(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head,
          "POST /pay", "changed", name: "future match")
        store.@db.exec("UPDATE match_rules SET op = 'future_short_circuit' WHERE id = ?", unknown_op)
        store.@db.exec("UPDATE match_rules SET target = 'future_side' WHERE id = ?", unknown_target)
        store.@db.exec("UPDATE match_rules SET part = 'future_part' WHERE id = ?", unknown_part)
        store.@db.exec("UPDATE match_rules SET match_kind = 'future_match' WHERE id = ?", unknown_match)

        rows = store.match_rules
        rows.find! { |r| r.id == unknown_op }.op_label.should eq("future_short_circuit")
        rows.find! { |r| r.id == unknown_target }.target_label.should eq("future_side")
        rows.find! { |r| r.id == unknown_part }.part_label.should eq("future_part")
        rows.find! { |r| r.id == unknown_match }.match_kind_label.should eq("future_match")
        rows.all?(&.inert?).should be_true

        engine = Gori::Rules.load(store)
        engine.active?.should be_false
        engine.enabled_count.should eq(0)
        head = "POST /pay HTTP/1.1\r\nHost: api.example.com\r\n\r\n".to_slice
        engine.rewrite_request(head, "api.example.com").should eq(head)
        engine.short_circuits_for_host?("api.example.com").should be_false
        engine.@short_circuit_count.get.should eq(0) # the lock-free fast path is down too
        engine.short_circuit(head, "api.example.com").should be_nil

        engine.set_enabled(unknown_op, true).should be_false
        engine.move(unknown_op, 1).should be_false
        engine.set_scope(rows.find! { |r| r.id == unknown_op }, Gori::Store::RuleScope::Global).should be_false
        engine.update(unknown_op, Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head,
          "POST /pay", "changed").should be_false
        engine.remove(unknown_op).should be_true
        store.match_rules.any? { |r| r.id == unknown_op }.should be_false
      end
    end

    # `rules` is a snapshot: the inert check `Rules#update` / `#set_default` / `#set_scope` make
    # against it cannot see a key a newer gori wrote to settings.json afterwards.
    it "refuses to edit, enable or re-home a global rule that turned inert on disk" do
      with_globals do
        with_store do |store|
          rules = Gori::Rules.load(store)
          rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head,
            "A", "B", name: "plain", scope: Gori::Store::RuleScope::Global, enabled: false)
          rule = rules.rules.first
          doc = JSON.parse(File.read(Gori::Settings.path)).as_h
          row = doc["rewriter"]["rules"][0].as_h
          row["throttle"] = JSON::Any.new(5_i64)
          File.write(Gori::Settings.path, doc.to_json)

          rules.update(rule.id, Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head,
            "A", "edited", scope: Gori::Store::RuleScope::Global).should be_false
          rules.set_default(rule.id, true).should be_false
          rules.set_scope(rule, Gori::Store::RuleScope::Project).should be_false
          store.match_rules.should be_empty

          saved = JSON.parse(File.read(Gori::Settings.path))["rewriter"]["rules"].as_a
          saved.size.should eq(1)
          saved[0]["throttle"].as_i.should eq(5)
          saved[0]["replacement"].as_s.should eq("B")
          rules.rules.first.inert?.should be_true # the refusal refreshed the view
        end
      end
    end

    it "refuses to reorder when the swap target is inert (project and global)" do
      with_globals do
        Gori::Settings.rewriter_rules = [
          Gori::Settings::RewriterRule.new(1_i64, false, "inert global", "request", "head", "x", "y", "future_op", "literal", "", ""),
          Gori::Settings::RewriterRule.new(2_i64, false, "known global", "request", "head", "x", "z", "replace", "literal", "", ""),
        ]
        with_store do |store|
          p_inert = store.insert_rule(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head, "x", "y", name: "inert proj")
          p_known = store.insert_rule(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head, "x", "z", name: "known proj")
          store.@db.exec("UPDATE match_rules SET op = 'future_op' WHERE id = ?", p_inert)

          engine = Gori::Rules.load(store)

          # Moving the inert rule itself is refused
          engine.move(p_inert, 1, Gori::Store::RuleScope::Project).should be_false
          # Moving the known neighbour past the inert rule must also be refused
          engine.move(p_known, -1, Gori::Store::RuleScope::Project).should be_false
          # The store refuses both on its own, for a caller holding a stale snapshot
          store.move_rule(p_inert, 1).should be_false
          store.move_rule(p_known, -1).should be_false
          store.match_rules.map(&.name).should eq(["inert proj", "known proj"])

          # Same for global scope
          engine.move(1_i64, 1, Gori::Store::RuleScope::Global).should be_false
          engine.move(2_i64, -1, Gori::Store::RuleScope::Global).should be_false
          Gori::Settings.rewriter_rules.map(&.name).should eq(["inert global", "known global"])
        end
      end
    end

    it "does not select a short-circuit rule with an unknown target or part" do
      with_store do |store|
        target_id = store.insert_rule(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head,
          "/pay", "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n", op: Gori::Store::RuleOp::ShortCircuit)
        part_id = store.insert_rule(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head,
          "/admin", "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n", op: Gori::Store::RuleOp::ShortCircuit)
        store.@db.exec("UPDATE match_rules SET target = 'future_side' WHERE id = ?", target_id)
        store.@db.exec("UPDATE match_rules SET part = 'future_part' WHERE id = ?", part_id)

        engine = Gori::Rules.load(store)
        engine.short_circuits_for_host?("api.example.com").should be_false
        engine.@short_circuit_count.get.should eq(0) # the lock-free fast path is down too
        head = "GET /pay HTTP/1.1\r\nHost: api.example.com\r\n\r\n".to_slice
        engine.short_circuit(head, "api.example.com").should be_nil
      end
    end
  end

  describe "json_set / json_remove (#1599)" do
    body = Gori::Store::RulePart::Body
    req = Gori::Store::RuleTarget::Request
    resp = Gori::Store::RuleTarget::Response
    set = Gori::Store::RuleOp::JsonSet
    remove = Gori::Store::RuleOp::JsonRemove

    it "sets and removes a body value by path, copying every other byte" do
      with_store do |store|
        rules = Gori::Rules.load(store)
        rules.add(resp, body, "$.user.role", %("admin"), set)
        rules.add(resp, body, "$.features[1]", "", remove)
        src = %({"user":{"role":"user","id":1.0e2}, "features":[{"a":1}, {"b":2}],"dup":1,"dup":2})
        String.new(rules.rewrite_response_body(src.to_slice, "acme.test"))
          .should eq(%({"user":{"role":"admin","id":1.0e2}, "features":[{"a":1}],"dup":1,"dup":2}))
      end
    end

    it "passes a body that is not JSON, or lacks the path, through unchanged and unreported" do
      with_store do |store|
        rules = Gori::Rules.load(store)
        rules.add(req, body, "$.a.b", "1", set)
        ["a=1&b=2", "\x1f\x8b\b", %({"a":1}), %({"c":{}})].each do |src|
          String.new(rules.rewrite_request_body(src.to_slice, "")).should eq(src)
        end
        store.events_after(0, 50).select(&.level.==("warn")).should be_empty
      end
    end

    it "edits a WebSocket text message, and never a head" do
      with_store do |store|
        rules = Gori::Rules.load(store)
        rules.add(req, Gori::Store::RulePart::Ws, "$.op", %("pong"), set)
        String.new(rules.rewrite_ws_out(%({"op":"ping"}).to_slice, "")).should eq(%({"op":"pong"}))

        # a head json rule (a hand-edited settings.json) is never counted or applied
        rules.add(req, Gori::Store::RulePart::Head, "$.a", "1", set)
        rules.rewrite_request(%(GET / HTTP/1.1\r\n\r\n{"a":0}).to_slice, "").should eq(%(GET / HTTP/1.1\r\n\r\n{"a":0}).to_slice)
      end
    end

    it "resolves references in the value, and refuses one that stops being JSON" do
      prev = Gori::Settings.project_env_vars
      begin
        with_store do |store|
          ref = Gori::Env.spell("ROLE", Gori::Env::Namespace::Env)
          rules = Gori::Rules.load(store)
          rules.add(req, body, "$.role", ref, set, name: "pin")
          Gori::Settings.project_env_vars = [{"ROLE", %("admin")}]
          Gori::Env.bump_highlight_rev
          String.new(rules.rewrite_request_body(%({"role":"user"}).to_slice, "")).should eq(%({"role":"admin"}))

          Gori::Settings.project_env_vars = [{"ROLE", "admin"}] # bare text: not one JSON value
          Gori::Env.bump_highlight_rev
          String.new(rules.rewrite_request_body(%({"role":"user"}).to_slice, "")).should eq(%({"role":"user"}))
          ev = store.events_after(0, 50).find { |e| e.kind == "json_value_refused" }.not_nil!
          ev.message.should start_with(%(rewrite rule "pin" not applied))
        end
      ensure
        Gori::Settings.project_env_vars = prev
        Gori::Env.bump_highlight_rev
      end
    end

    it "validates a rule's shape once, for every surface" do
      err = ->(op : Gori::Store::RuleOp, part : Gori::Store::RulePart, path : String, value : String) do
        Gori::Rules.json_rule_error(op, part, path, value)
      end
      err.call(set, body, "$.a", %("x")).should be_nil
      err.call(remove, Gori::Store::RulePart::Ws, "$.a[-1]", "ignored").should be_nil
      err.call(set, Gori::Store::RulePart::Head, "$.a", "1").not_nil!.should contain("not a head")
      err.call(set, body, "$..a", "1").not_nil!.should contain("recursive descent")
      err.call(remove, body, "$", "").not_nil!.should contain("whole document")
      err.call(set, body, "$.a", "admin").not_nil!.should contain("one JSON value")
      err.call(set, body, "$.a", %("a" "b")).not_nil!.should contain("one JSON value")
      err.call(set, body, "$.a", Gori::Env.spell("ROLE", Gori::Env::Namespace::Env)).should be_nil # judged once resolved
      err.call(Gori::Store::RuleOp::Replace, Gori::Store::RulePart::Head, "$..a", "x").should be_nil
    end
  end
end
