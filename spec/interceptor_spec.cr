require "./spec_helper"

private def req(ic, raw)
  Gori::Interceptor::Decision
  ic.hold_request(raw.to_slice, method: "GET", target: "/", host: "acme.test", port: 80, scheme: "http")
end

describe Gori::Interceptor do
  it "passes through immediately when disabled" do
    with_store do |store|
      ic = Gori::Interceptor.new(Gori::Scope.load(store))
      d = req(ic, "GET / HTTP/1.1\r\n\r\n")
      d.action.should eq(Gori::Interceptor::Action::Forward)
      String.new(d.bytes).should eq("GET / HTTP/1.1\r\n\r\n")
      ic.pending_count.should eq(0)
    end
  end

  it "holds a request until the TUI forwards it (edited bytes flow back)" do
    with_store do |store|
      ic = Gori::Interceptor.new(Gori::Scope.load(store))
      ic.toggle # enable
      result = Channel(Gori::Interceptor::Decision).new
      spawn { result.send(req(ic, "GET / HTTP/1.1\r\nHost: acme.test\r\n\r\n")) }
      Fiber.yield

      ic.pending_count.should eq(1)
      item = ic.pending.first
      item.kind.should eq(Gori::Interceptor::Kind::Request)
      item.host.should eq("acme.test")

      ic.forward(item.id, "GET /edited HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice)
      d = receive_within(result)
      d.action.should eq(Gori::Interceptor::Action::Forward)
      String.new(d.bytes).should contain("/edited")
      ic.pending_count.should eq(0)
    end
  end

  it "bumps revision on enable / async hold / forward (drives the TUI redraw gate)" do
    with_store do |store|
      ic = Gori::Interceptor.new(Gori::Scope.load(store))
      r0 = ic.revision
      ic.toggle                         # enable
      (ic.revision > r0).should be_true # enable bumped

      r1 = ic.revision
      result = Channel(Gori::Interceptor::Decision).new
      spawn { result.send(req(ic, "GET / HTTP/1.1\r\nHost: acme.test\r\n\r\n")) }
      Fiber.yield
      (ic.revision > r1).should be_true # async hold (proxy-fiber path) bumped

      r2 = ic.revision
      ic.forward(ic.pending.first.id)
      receive_within(result)
      (ic.revision > r2).should be_true # forward bumped
    end
  end

  it "drops a held request" do
    with_store do |store|
      ic = Gori::Interceptor.new(Gori::Scope.load(store))
      ic.toggle
      result = Channel(Gori::Interceptor::Decision).new
      spawn { result.send(req(ic, "GET / HTTP/1.1\r\n\r\n")) }
      Fiber.yield
      ic.drop(ic.pending.first.id).should be_true
      receive_within(result).action.should eq(Gori::Interceptor::Action::Drop)
    end
  end

  # The claim `forward` already makes, now made by `drop` too. The involuntary releases run on
  # PROXY fibers (`H2::StreamGate#fail_open` past the buffer ceiling, `#close`, `#abandon_locked`,
  # `WS::MessageGate#fail_open_locked`) concurrently with the surface a human or agent drops
  # from, so "dropped" for a message the gate already put on the wire is the worst version of an
  # ack that does not describe the act: it says gori BLOCKED those bytes.
  it "drop reports whether IT settled the item (false when somebody else got there first)" do
    with_store do |store|
      ic = Gori::Interceptor.new(Gori::Scope.load(store))
      ic.toggle
      result = Channel(Gori::Interceptor::Decision).new
      spawn { result.send(req(ic, "GET / HTTP/1.1\r\n\r\n")) }
      Fiber.yield
      id = ic.pending.first.id

      ic.forward(id).should be_true # a gate fails the hold open first
      ic.drop(id).should be_false   # …so this drop decided nothing
      receive_within(result).action.should eq(Gori::Interceptor::Action::Forward)
      ic.drop(999_i64).should be_false # never-held id, same answer
    end
  end

  it "forward_all returns how many it actually released" do
    with_store do |store|
      ic = Gori::Interceptor.new(Gori::Scope.load(store))
      ic.toggle
      done = Channel(Nil).new
      2.times { spawn { req(ic, "GET / HTTP/1.1\r\n\r\n"); done.send(nil) } }
      Fiber.yield
      ic.pending_count.should eq(2)
      ic.forward_all.should eq(2)
      2.times { receive_within(done) }
      ic.forward_all.should eq(0) # nothing held → nothing claimed
    end
  end

  it "get(id) returns the held item; held_at_ms is a stable wall-clock (#123 snapshot)" do
    with_store do |store|
      ic = Gori::Interceptor.new(Gori::Scope.load(store))
      ic.toggle
      result = Channel(Gori::Interceptor::Decision).new
      spawn { result.send(req(ic, "GET / HTTP/1.1\r\nHost: acme.test\r\n\r\n")) }
      Fiber.yield
      item = ic.pending.first
      ic.get(item.id).not_nil!.host.should eq("acme.test")
      item.held_at_ms.should be > 0                                  # wall-clock captured once at hold
      ic.get(item.id).not_nil!.held_at_ms.should eq(item.held_at_ms) # never re-stamped
      ic.forward(item.id)
      receive_within(result)
      ic.get(item.id).should be_nil # gone after forward
    end
  end

  it "auto-forwards held items when toggled off" do
    with_store do |store|
      ic = Gori::Interceptor.new(Gori::Scope.load(store))
      ic.toggle
      result = Channel(Gori::Interceptor::Decision).new
      spawn { result.send(req(ic, "GET / HTTP/1.1\r\n\r\n")) }
      Fiber.yield
      ic.pending_count.should eq(1)
      ic.toggle # off → release held
      receive_within(result).action.should eq(Gori::Interceptor::Action::Forward)
      ic.pending_count.should eq(0)
    end
  end

  it "release_all unblocks every held fiber" do
    with_store do |store|
      ic = Gori::Interceptor.new(Gori::Scope.load(store))
      ic.toggle
      done = Channel(Nil).new
      2.times { spawn { req(ic, "GET / HTTP/1.1\r\n\r\n"); done.send(nil) } }
      Fiber.yield
      ic.pending_count.should eq(2)
      ic.release_all
      2.times { receive_within(done) }
      ic.pending_count.should eq(0)
    end
  end

  # #492 step 3 split `hold` into `enqueue` + `receive` so the h2 relay can wait on a decision
  # off its pump fiber. `Interceptor` is SHARED with h1, so these pin the h1 side: the hold is
  # still one blocking call, resolving to the exact decision bytes, gated in the same places.
  it "h1 hold_request is unchanged by the enqueue split: one blocking call, byte-exact result" do
    with_store do |store|
      ic = Gori::Interceptor.new(Gori::Scope.load(store))
      ic.toggle
      result = Channel(Gori::Interceptor::Decision).new
      spawn { result.send(req(ic, "GET /a HTTP/1.1\r\nHost: acme.test\r\n\r\n")) }
      Fiber.yield

      # It BLOCKS — nothing has been decided, so nothing has come back.
      select
      when result.receive
        fail "hold_request returned before a decision"
      when timeout(5.milliseconds)
      end
      ic.pending_count.should eq(1)
      item = ic.pending.first
      item.kind.should eq(Gori::Interceptor::Kind::Request)
      item.method.should eq("GET")

      ic.forward(item.id) # no override → the ORIGINAL bytes, byte-exact
      d = receive_within(result)
      d.action.should eq(Gori::Interceptor::Action::Forward)
      String.new(d.bytes).should eq("GET /a HTTP/1.1\r\nHost: acme.test\r\n\r\n")
      ic.pending_count.should eq(0)
    end
  end

  it "h1 hold_* and h2 enqueue_* short-circuit on exactly the same gates" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      ic = Gori::Interceptor.new(scope)

      # Disabled: hold returns Forward(original) synchronously, enqueue returns nil. Same gate.
      req(ic, "GET / HTTP/1.1\r\n\r\n").action.should eq(Gori::Interceptor::Action::Forward)
      ic.enqueue_request("GET / HTTP/1.1\r\n\r\n".to_slice,
        method: "GET", target: "/", host: "acme.test", port: 80, scheme: "http").should be_nil

      # Out of scope: same again, on both.
      ic.toggle
      scope.add("include", "host", "other.test")
      scope.enable
      req(ic, "GET / HTTP/1.1\r\n\r\n").action.should eq(Gori::Interceptor::Action::Forward)
      ic.enqueue_request("GET / HTTP/1.1\r\n\r\n".to_slice,
        method: "GET", target: "/", host: "acme.test", port: 80, scheme: "http").should be_nil
      ic.pending_count.should eq(0)

      # Shutting down: latched, so neither enqueues.
      scope.add("include", "host", "acme.test")
      ic.release_all
      ic.enqueue_request("GET / HTTP/1.1\r\n\r\n".to_slice,
        method: "GET", target: "/", host: "acme.test", port: 80, scheme: "http").should be_nil
    end
  end

  it "hold_response still takes an Int64 flow_id from h1 (the h2 path is what needs nil)" do
    with_store do |store|
      ic = Gori::Interceptor.new(Gori::Scope.load(store))
      ic.toggle
      spawn do
        ic.hold_response("HTTP/1.1 200 OK\r\n\r\n".to_slice, flow_id: 7_i64, method: "GET",
          target: "200 OK", host: "acme.test", port: 80, scheme: "http")
      end
      Fiber.yield
      ic.pending.first.flow_id.should eq(7_i64)

      item = ic.enqueue_response("HTTP/1.1 200 OK\r\n\r\n".to_slice, flow_id: nil, method: "GET",
        target: "200", host: "acme.test", port: 80, scheme: "http")
      item.not_nil!.flow_id.should be_nil
      ic.release_all
    end
  end

  it "gates by the Scope lens (intercepts_host?)" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      ic = Gori::Interceptor.new(scope)
      ic.intercepts_host?("acme.test").should be_false # disabled
      ic.toggle
      ic.intercepts_host?("acme.test").should be_true # enabled, scope inactive → all
      scope.add("include", "host", "acme.test")
      scope.enable
      ic.intercepts_host?("acme.test").should be_true     # in scope
      ic.intercepts_host?("evil.test").should be_false    # out of scope
      ic.intercepts_host?("api.acme.test").should be_true # subdomain
    end
  end
end

describe "Gori::Interceptor.direction_note" do
  # A `status:` term never matches at the request gate, so under the requests-only default the
  # condition holds nothing. Said, never refused: the direction may change next.
  it "notes a response-only field only while catch holds requests only" do
    note = Gori::Interceptor.direction_note("status:>=500", Gori::Interceptor::Direction::RequestOnly, "press c").not_nil!
    note.should contain("`status:` only matches responses")
    note.should end_with("press c")
    Gori::Interceptor.direction_note("host:a.test -status:404", Gori::Interceptor::Direction::RequestOnly, "x").should_not be_nil
    Gori::Interceptor.direction_note("status:>=500", Gori::Interceptor::Direction::Both, "x").should be_nil
    Gori::Interceptor.direction_note("status:>=500", Gori::Interceptor::Direction::ResponseOnly, "x").should be_nil
    Gori::Interceptor.direction_note("host:a.test", Gori::Interceptor::Direction::RequestOnly, "x").should be_nil
    Gori::Interceptor.direction_note("\"status 500\"", Gori::Interceptor::Direction::RequestOnly, "x").should be_nil # free text, not a field
  end
end

describe "Gori::Interceptor direction + condition gates" do
  # Requests only by default: holding both legs made every forwarded request's response wait
  # for a second decision while the client hung.
  it "defaults to RequestOnly and cycle_direction wraps RequestOnly → ResponseOnly → Both" do
    with_store do |store|
      ic = Gori::Interceptor.new(Gori::Scope.load(store))
      ic.direction.should eq(Gori::Interceptor::Direction::RequestOnly)
      ic.cycle_direction.should eq(Gori::Interceptor::Direction::ResponseOnly)
      ic.cycle_direction.should eq(Gori::Interceptor::Direction::Both)
      ic.cycle_direction.should eq(Gori::Interceptor::Direction::RequestOnly)
    end
  end

  # Every reader publishes `to_s.downcase` (`requestonly`), every writer documents `request`;
  # both must read back to the same member, and nothing else may fall back to Both (#1433).
  it "reads a set_direction argument in either spelling, and refuses anything else" do
    Gori::Interceptor::Direction.each do |d|
      Gori::Interceptor::Direction.from_arg?(d.to_s.downcase).should eq(d)
      Gori::Interceptor::Direction.from_arg?(d.arg).should eq(d)
    end
    Gori::Interceptor::Direction.from_arg?(" RequestOnly ").should eq(Gori::Interceptor::Direction::RequestOnly)
    %w[requests out either].each { |s| Gori::Interceptor::Direction.from_arg?(s).should be_nil }
    Gori::Interceptor::Direction.from_arg?("").should be_nil
  end

  it "set_direction sets an explicit value idempotently, bumping revision only on change (#123)" do
    with_store do |store|
      ic = Gori::Interceptor.new(Gori::Scope.load(store))
      ic.direction.should eq(Gori::Interceptor::Direction::RequestOnly)
      r0 = ic.revision
      ic.set_direction(Gori::Interceptor::Direction::ResponseOnly)
      ic.direction.should eq(Gori::Interceptor::Direction::ResponseOnly)
      (ic.revision > r0).should be_true
      r1 = ic.revision
      ic.set_direction(Gori::Interceptor::Direction::ResponseOnly) # unchanged
      ic.revision.should eq(r1)                                    # idempotent: no bump
    end
  end

  it "honours the catch direction at the request/response gates" do
    with_store do |store|
      ic = Gori::Interceptor.new(Gori::Scope.load(store))
      ic.toggle # enable (default RequestOnly)
      req_ok = -> { ic.intercepts_request?(method: "GET", host: "acme.test", target: "/x", scheme: "http", port: 80) }
      res_ok = -> { ic.intercepts_response?(method: "GET", host: "acme.test", target: "/x", scheme: "http", port: 80, status: 200) }

      req_ok.call.should be_true
      res_ok.call.should be_false

      ic.cycle_direction # ResponseOnly
      req_ok.call.should be_false
      res_ok.call.should be_true

      ic.cycle_direction # Both
      req_ok.call.should be_true
      res_ok.call.should be_true
    end
  end

  it "disabled → both gates closed regardless of direction" do
    with_store do |store|
      ic = Gori::Interceptor.new(Gori::Scope.load(store))
      ic.intercepts_request?(method: "GET", host: "acme.test", target: "/x", scheme: "http", port: 80).should be_false
      ic.intercepts_response?(method: "GET", host: "acme.test", target: "/x", scheme: "http", port: 80, status: 200).should be_false
    end
  end

  it "the condition filter narrows holding (matched against in-flight attrs)" do
    with_store do |store|
      ic = Gori::Interceptor.new(Gori::Scope.load(store))
      ic.toggle
      ic.set_filter("method:POST")
      ic.intercepts_request?(method: "POST", host: "acme.test", target: "/x", scheme: "http", port: 80).should be_true
      ic.intercepts_request?(method: "GET", host: "acme.test", target: "/x", scheme: "http", port: 80).should be_false
    end
  end

  it "a status: condition holds only matching responses, never requests" do
    with_store do |store|
      ic = Gori::Interceptor.new(Gori::Scope.load(store))
      ic.toggle
      ic.set_direction(Gori::Interceptor::Direction::Both)
      ic.set_filter("status:>=500")
      ic.intercepts_response?(method: "GET", host: "acme.test", target: "/x", scheme: "http", port: 80, status: 503).should be_true
      ic.intercepts_response?(method: "GET", host: "acme.test", target: "/x", scheme: "http", port: 80, status: 200).should be_false
      ic.intercepts_request?(method: "GET", host: "acme.test", target: "/x", scheme: "http", port: 80).should be_false
    end
  end

  it "bumps revision on cycle_direction / set_filter (drives the TUI redraw)" do
    with_store do |store|
      ic = Gori::Interceptor.new(Gori::Scope.load(store))
      r0 = ic.revision
      ic.cycle_direction
      (ic.revision > r0).should be_true
      r1 = ic.revision
      ic.set_filter("host:acme")
      (ic.revision > r1).should be_true
    end
  end

  it "the condition still respects the Scope lens" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      ic = Gori::Interceptor.new(scope)
      ic.toggle
      scope.add("include", "host", "acme.test")
      scope.enable
      ic.set_filter("method:GET")
      ic.intercepts_request?(method: "GET", host: "acme.test", target: "/x", scheme: "http", port: 80).should be_true
      ic.intercepts_request?(method: "GET", host: "evil.test", target: "/x", scheme: "http", port: 80).should be_false # out of scope
    end
  end
end

describe "Gori::Scope host matching (intercept gate)" do
  it "matches exact host, subdomain, and glob via may_match_host?" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "acme.test")
      scope.add("include", "host", "*.shop.test")
      scope.enable
      scope.may_match_host?("acme.test").should be_true
      scope.may_match_host?("api.acme.test").should be_true # subdomain
      scope.may_match_host?("notacme.test").should be_false
      scope.may_match_host?("a.shop.test").should be_true # glob
      scope.may_match_host?("shop.test").should be_false  # glob needs a label
    end
  end
end

# ABSOLUTE-FORM targets: the wire shape a plain-HTTP forward-proxy request arrives in
# (curl -x http://proxy http://site/path, or any client proxying a non-TLS site) — the
# request-line target IS the full URL, not a bare path. Interceptor#sandbox_blocks?/
# #scope_allows? must recognise that instead of re-prepending scheme://host onto it
# (which doubles into "http://hosthttp://host/path" and breaks an anchored/exact-match
# string or regex scope rule). Regression for the bug fixed alongside this spec.
describe "Interceptor scope gates over an ABSOLUTE-FORM target" do
  it "sandbox_blocks? evaluates an anchored regex include the same for absolute- and origin-form" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      ic = Gori::Interceptor.new(scope)
      scope.add("include", "regex", "^http://acme\\.test/")
      scope.enable
      scope.enable_sandbox

      # origin-form (HTTPS/CONNECT-style target: a bare path)
      ic.sandbox_blocks?("http", "acme.test", "/x", 80).should be_false

      # absolute-form (plain-HTTP forward-proxy target: already the full URL)
      ic.sandbox_blocks?("http", "acme.test", "http://acme.test/x", 80).should be_false
    end
  end

  it "intercepts_request? (scope_allows?) matches an absolute-form target against an anchored include" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      ic = Gori::Interceptor.new(scope)
      ic.toggle
      scope.add("include", "regex", "^http://acme\\.test/")
      scope.enable

      ic.intercepts_request?(method: "GET", host: "acme.test", target: "/x", scheme: "http", port: 80).should be_true
      ic.intercepts_request?(method: "GET", host: "acme.test", target: "http://acme.test/x", scheme: "http", port: 80).should be_true
    end
  end

  it "sandbox_blocks? holds a port-free exclude against an absolute target on a non-default port" do
    # `http://acme.test:8080/admin` is the same request as origin-form `/admin` on :8080, and
    # an exclude written without a port has to stop both.
    with_store do |store|
      scope = Gori::Scope.load(store)
      ic = Gori::Interceptor.new(scope)
      scope.add("include", "host", "acme.test")
      scope.add("exclude", "string", "acme.test/admin")
      scope.enable_sandbox
      ic.sandbox_blocks?("http", "acme.test", "/admin", 8080).should be_true
      ic.sandbox_blocks?("http", "acme.test", "http://acme.test:8080/admin", 8080).should be_true
      ic.sandbox_blocks?("http", "acme.test", "http://acme.test:8080/ok", 8080).should be_false
      ic.sandbox_blocks?("http", "acme.test", "http://acme.test/admin", 80).should be_true
    end
  end

  it "sandbox_blocks? judges a header-shaped line behind a blank line by its own target" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      ic = Gori::Interceptor.new(scope)
      scope.add("include", "host", "acme.test")
      scope.add("exclude", "string", "/admin")
      scope.enable_sandbox
      req = Gori::Proxy::Codec::Http1.parse_request_head(
        "\r\nX:Y /admin HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice)
      target = Gori::Proxy::Codec::Http1.gate_target(req)
      ic.sandbox_blocks?("http", "acme.test", target, 80).should be_true
    end
  end

  # #884 — the P1, and it failed OPEN. `curl -x` a plaintext origin and the request arrives
  # ABSOLUTE-form, so its target carries `127.0.0.1:19316` and an exclude `string ":19316"`
  # matched it (403). `curl -kx` the TLS origin on the SAME port and the request arrives
  # ORIGIN-form ("/x"), the gate built a port-FREE `https://127.0.0.1/x`, the exclude missed,
  # and the traffic the operator had explicitly carved out was FORWARDED. There was no way to
  # express a port carve-out over TLS at all.
  it "sandbox_blocks? honours a port exclude on BOTH transports" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      ic = Gori::Interceptor.new(scope)
      scope.add("include", "host", "127.0.0.1")
      scope.add("exclude", "string", ":19316")
      scope.enable
      scope.enable_sandbox

      # plaintext forward proxy: absolute-form target, the port is on the request line
      ic.sandbox_blocks?("http", "127.0.0.1", "http://127.0.0.1:19316/x", 19316).should be_true
      # CONNECT tunnel: origin-form target, the port comes from the tunnel
      ic.sandbox_blocks?("https", "127.0.0.1", "/x", 19316).should be_true
      # ...and the carve-out is the PORT, not the host: another port on it still passes
      ic.sandbox_blocks?("https", "127.0.0.1", "/x", 19304).should be_false
    end
  end

  # The mirror of the above, and the half that makes the split load-bearing: the port must NOT
  # reach the INCLUDE side. A url-level include has never had a port dimension (Discover strips
  # it, #407; `Outbound.scope_url` strips it), so an operator's `^https://acme\.test/` covers
  # the origin on any port — and under the sandbox, "no longer matches" means BLOCKED.
  it "scope_allows? matches a port-free include on a non-default port, and the exclude still carves it out" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      ic = Gori::Interceptor.new(scope)
      ic.toggle
      scope.add("include", "regex", "^https://acme\\.test/")
      scope.enable

      [443, 8443].each do |port|
        ic.intercepts_request?(method: "GET", host: "acme.test", target: "/x",
          scheme: "https", port: port).should be_true
      end

      scope.add("exclude", "string", ":8443")
      ic.intercepts_request?(method: "GET", host: "acme.test", target: "/x",
        scheme: "https", port: 8443).should be_false
      ic.intercepts_request?(method: "GET", host: "acme.test", target: "/x",
        scheme: "https", port: 443).should be_true
    end
  end

  # A tunnelled client's slash-less target (`GET 0/`) used to be spliced onto the host, so the
  # gate judged `http://127.0.0.10/` for a request bound for 127.0.0.1.
  # An absolute target naming another origin than the one gori dials (a pinned listener, or a
  # request line whose dial followed `Host`) was judged under ITS authority.
  it "judges an absolute target that names another origin under the resolved one" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      ic = Gori::Interceptor.new(scope)
      ic.toggle
      scope.add("include", "host", "127.0.0.1")
      scope.add("exclude", "regex", "^http://127\\.0\\.0\\.1/admin")
      scope.enable
      scope.enable_sandbox
      ic.sandbox_blocks?("http", "127.0.0.1", "/admin", 80).should be_true
      ic.sandbox_blocks?("http", "127.0.0.1", "http://other.test/admin", 80).should be_true
      ic.intercepts_request?(method: "GET", host: "127.0.0.1", target: "http://other.test/admin",
        scheme: "http", port: 80).should be_false
      # Port and scheme are part of the origin: a pinned :8080 or https listener is not :80.
      ic.sandbox_blocks?("http", "127.0.0.1", "http://127.0.0.1/admin", 8080).should be_true
      ic.sandbox_blocks?("https", "127.0.0.1", "http://127.0.0.1:443/admin", 443).should be_false
      ic.sandbox_blocks?("http", "127.0.0.1", "http://other.test/public", 80).should be_false
    end
  end

  it "does not let an include for the named authority admit the resolved host" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      ic = Gori::Interceptor.new(scope)
      scope.add("include", "string", "ok.test")
      scope.enable_sandbox
      # The tolerant gate parse recovers `http://ok.test/x` while the dial follows `Host`.
      ic.sandbox_blocks?("http", "127.0.0.1", "http://ok.test/x", 19316).should be_true
      ic.sandbox_blocks?("http", "ok.test", "http://ok.test/x", 80).should be_false
      ic.sandbox_blocks?("http", "OK.test.", "HTTP://u@ok.test:80/x", 80).should be_false
    end
  end

  # The resolved origin's own absolute target keeps its verbatim spelling for the include side,
  # so an include written with the port (#884) still matches plaintext forward-proxy traffic —
  # and an origin-form request on that port is now judged with its port too, so the same
  # include admits it there and on no other port.
  it "keeps the verbatim spelling when the absolute target names the resolved origin" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      ic = Gori::Interceptor.new(scope)
      scope.add("include", "regex", "^http://acme\\.test:8080/")
      scope.enable_sandbox
      ic.sandbox_blocks?("http", "acme.test", "http://acme.test:8080/x", 8080).should be_false
      ic.sandbox_blocks?("http", "acme.test", "/x", 8080).should be_false
      ic.sandbox_blocks?("http", "acme.test", "/x", 9090).should be_true
      ic.sandbox_blocks?("http", "acme.test", "/x", 80).should be_true
    end
  end

  it "Interceptor.same_origin? compares scheme, folded host and effective port" do
    Gori::Interceptor.same_origin?("http://ACME.test./x", "http", "acme.test", 80).should be_true
    Gori::Interceptor.same_origin?("HTTP://u:p@acme.test:080/x", "http", "acme.test", 80).should be_true
    Gori::Interceptor.same_origin?("https://acme.test/x", "https", "acme.test", 443).should be_true
    Gori::Interceptor.same_origin?("http://[::1]:8080/x", "http", "::1", 8080).should be_true
    Gori::Interceptor.same_origin?("http://acme.test/x", "https", "acme.test", 80).should be_false
    Gori::Interceptor.same_origin?("http://acme.test/x", "http", "acme.test", 8080).should be_false
    Gori::Interceptor.same_origin?("http://acme.test:abc/x", "http", "acme.test", 80).should be_false
    # Digits only, as the forward dial (`URI.parse`) reads a port: no sign, space or `_`.
    Gori::Interceptor.same_origin?("http://acme.test:08080/x", "http", "acme.test", 8080).should be_true
    Gori::Interceptor.same_origin?("http://acme.test:+80/x", "http", "acme.test", 80).should be_false
    Gori::Interceptor.same_origin?("http://acme.test: 80/x", "http", "acme.test", 80).should be_false
    Gori::Interceptor.same_origin?("http://acme.test:8_0/x", "http", "acme.test", 80).should be_false
  end

  # A port spelled with leading zeros, or with a sign the dial would never read, dodged a
  # url-level exclude that origin-form traffic to the same place hit.
  it "holds url-level excludes against a zero-padded or signed port" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      ic = Gori::Interceptor.new(scope)
      scope.add("include", "host", "h.test")
      scope.add("exclude", "string", "h.test:8080/admin")
      scope.add("exclude", "regex", "^http://h\\.test/secret")
      scope.enable
      scope.enable_sandbox
      ic.sandbox_blocks?("http", "h.test", "/admin", 8080).should be_true
      ic.sandbox_blocks?("http", "h.test", "http://h.test:8080/admin", 8080).should be_true
      ic.sandbox_blocks?("http", "h.test", "http://h.test:08080/admin", 8080).should be_true
      ic.sandbox_blocks?("http", "h.test", "http://h.test:0080/secret", 80).should be_true
      ic.sandbox_blocks?("http", "h.test", "http://h.test:+80/secret", 80).should be_true
      ic.sandbox_blocks?("http", "h.test", "http://h.test:08080/public", 8080).should be_false
      ic.toggle
      ic.intercepts_request?(method: "GET", host: "h.test", target: "http://h.test:08080/admin",
        scheme: "http", port: 8080).should be_false
      ic.intercepts_request?(method: "GET", host: "h.test", target: "/admin", scheme: "http", port: 8080)
        .should be_false
    end
    Gori::Interceptor.same_origin?("http://other.test/x", "http", "acme.test", 80).should be_false
  end

  # R3: a forward-proxy re-spelling of the same origin dodged a url-level exclude.
  it "holds a url-level exclude against a re-spelled absolute-form target" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      scope.add("include", "host", "acme.test")
      scope.add("exclude", "regex", "^http://acme\\.test/internal")
      scope.enable
      scope.enable_sandbox
      ic = Gori::Interceptor.new(scope)
      ic.sandbox_blocks?("http", "acme.test", "/internal", 80).should be_true
      {"HTTP://acme.test/internal", "http://acme.test:80/internal", "http://u@acme.test/internal",
       "http://ACME.test/internal"}.each do |t|
        ic.sandbox_blocks?("http", "acme.test", t, 80).should be_true
      end
    end
  end

  it "never lets a slash-less target re-spell the host the sandbox and hold judge" do
    with_store do |store|
      scope = Gori::Scope.load(store)
      ic = Gori::Interceptor.new(scope)
      ic.toggle
      scope.add("include", "regex", "^http://127\\.0\\.0\\.10/")
      scope.enable
      scope.enable_sandbox

      ic.sandbox_blocks?("http", "127.0.0.1", "0/", 80).should be_true
      ic.sandbox_blocks?("http", "127.0.0.1", "0/", 8080).should be_true
      ic.intercepts_request?(method: "GET", host: "127.0.0.1", target: "0/", scheme: "http", port: 80)
        .should be_false
      # The asterisk-form keeps its host too.
      ic.sandbox_blocks?("http", "127.0.0.1", "*", 80).should be_true
      ic.sandbox_blocks?("http", "127.0.0.10", "0/", 80).should be_false
    end
  end

  it "Scope.request_url recognises an absolute-form target regardless of scheme case" do
    # RFC 3986 §3.1: URI schemes are case-insensitive. A case-sensitive check here would
    # double an uppercase-scheme absolute-form target into "http://acmeHTTP://acme/x".
    Gori::Scope.request_url("http", "acme.test", "HTTP://acme.test/x").should eq("HTTP://acme.test/x")
    Gori::Scope.request_url("http", "acme.test", "HTTPS://acme.test/x").should eq("HTTPS://acme.test/x")
  end

  describe "the WebSocket gates (#500 step 2)" do
    it "holds nothing on WS without an explicit proto:ws term, whatever the filter says" do
      with_store do |store|
        ic = Gori::Interceptor.new(Gori::Scope.load(store))
        ic.toggle
        # A blank filter matches every HTTP message and still arms nothing on WebSocket —
        # design D1, and the exact inverse of the HTTP default. An ordinary host condition
        # that WOULD match this socket does not arm it either: a filter typed for HTTP must
        # never freeze every socket on the host.
        {"", "host:acme.test", "-proto:ws", "proto:grpc"}.each do |query|
          ic.set_filter(query)
          ic.arms_ws_hold?("acme.test", to_server: true).should be_false
          ic.intercepts_ws?(to_server: true, method: "GET", host: "acme.test", target: "/ws",
            scheme: "http", port: 80, payload: "anything".to_slice).should be_false
        end
      end
    end

    it "holds on WS once the condition carries proto:ws, and narrows with body:" do
      with_store do |store|
        ic = Gori::Interceptor.new(Gori::Scope.load(store))
        ic.toggle
        ic.set_filter("proto:ws body:subscribe")
        ic.arms_ws_hold?("acme.test", to_server: true).should be_true
        ic.intercepts_ws?(to_server: true, method: "GET", host: "acme.test", target: "/ws",
          scheme: "http", port: 80, payload: %({"op":"subscribe"}).to_slice).should be_true
        ic.intercepts_ws?(to_server: true, method: "GET", host: "acme.test", target: "/ws",
          scheme: "http", port: 80, payload: %({"op":"ping"}).to_slice).should be_false
      end
    end

    it "respects the catch direction on both legs" do
      with_store do |store|
        ic = Gori::Interceptor.new(Gori::Scope.load(store))
        ic.toggle
        ic.set_filter("proto:ws")
        ic.set_direction(Gori::Interceptor::Direction::RequestOnly)
        ic.arms_ws_hold?("acme.test", to_server: true).should be_true
        ic.arms_ws_hold?("acme.test", to_server: false).should be_false
        ic.set_direction(Gori::Interceptor::Direction::ResponseOnly)
        ic.arms_ws_hold?("acme.test", to_server: true).should be_false
        ic.arms_ws_hold?("acme.test", to_server: false).should be_true
      end
    end

    it "arms nothing while catch is OFF, so an unarmed socket pays nothing per message" do
      with_store do |store|
        ic = Gori::Interceptor.new(Gori::Scope.load(store))
        ic.set_filter("proto:ws") # catch never toggled on
        ic.arms_ws_hold?("acme.test", to_server: true).should be_false
      end
    end

    it "queues a WS message under its own Kind, carrying the handshake's identity" do
      with_store do |store|
        ic = Gori::Interceptor.new(Gori::Scope.load(store))
        ic.toggle
        ic.set_filter("proto:ws")
        item = ic.enqueue_ws("hi".to_slice, to_server: true, method: "GET", target: "/ws",
          host: "acme.test", port: 443, scheme: "https", flow_id: 9_i64, binary: false).not_nil!
        item.kind.should eq(Gori::Interceptor::Kind::WsOut)
        item.kind.ws?.should be_true
        item.binary?.should be_false
        # The message has no authority, scheme or path of its own — these are the 101's, and
        # they are what a scope test and the queue row's label read.
        item.host.should eq("acme.test")
        item.target.should eq("/ws")
        item.scheme.should eq("https")
        item.flow_id.should eq(9_i64)

        inbound = ic.enqueue_ws(Bytes[0xFF], to_server: false, method: "GET", target: "/ws",
          host: "acme.test", port: 443, scheme: "https", flow_id: 9_i64, binary: true).not_nil!
        inbound.kind.should eq(Gori::Interceptor::Kind::WsIn)
        inbound.binary?.should be_true
      end
    end
  end
  # R2-F5. The ack for a forward/drop/edit is the agent's and the script's ONLY receipt for an
  # irreversible action on a held message, and one expression composed it for every kind:
  # `"#{method} #{host}#{target}"`. `Item#target` is deliberately overloaded per kind, so a
  # proxied h1 request doubled its authority and a held response welded the host to the status
  # line — `POST 127.0.0.1200 OK`, which reads as HTTP status 1200.
  describe "Item#label" do
    it "does not double the authority of an absolute-form (forward-proxy) request target" do
      with_store do |store|
        ic = Gori::Interceptor.new(Gori::Scope.load(store))
        ic.toggle
        item = ic.enqueue_request("x".to_slice, method: "POST",
          target: "http://127.0.0.1:19201/held", host: "127.0.0.1", port: 19201,
          scheme: "http").not_nil!
        item.label.should eq("POST 127.0.0.1:19201/held")
      end
    end

    it "leaves an origin-form request target alone (the case that always read correctly)" do
      with_store do |store|
        ic = Gori::Interceptor.new(Gori::Scope.load(store))
        ic.toggle
        item = ic.enqueue_request("x".to_slice, method: "POST", target: "/held",
          host: "127.0.0.1", port: 19201, scheme: "http").not_nil!
        item.label.should eq("POST 127.0.0.1:19201/held")
      end
    end

    it "separates a response's status line from the host" do
      with_store do |store|
        ic = Gori::Interceptor.new(Gori::Scope.load(store))
        ic.toggle
        h1 = ic.enqueue_response("x".to_slice, flow_id: 1_i64, method: "POST", target: "200 OK",
          host: "127.0.0.1", port: 19201, scheme: "http").not_nil!
        h1.label.should eq("POST 127.0.0.1:19201 -> 200 OK")
        h1.label.should_not contain("127.0.0.1200")
        # h2 has no reason phrase (RFC 9113 §8.3.2), so its response target is the bare code.
        h2 = ic.enqueue_response("x".to_slice, flow_id: 2_i64, method: "GET", target: "200",
          host: "api.test", port: 443, scheme: "https").not_nil!
        h2.label.should eq("GET api.test -> 200")
      end
    end

    it "names a non-default port and the request path a response answers, so two services on one host differ" do
      with_store do |store|
        ic = Gori::Interceptor.new(Gori::Scope.load(store))
        ic.toggle
        a = ic.enqueue_response("x".to_slice, flow_id: 1_i64, method: "GET", target: "200 OK",
          host: "h.test", port: 8080, scheme: "http", request_target: "http://h.test:8080/a?x=1").not_nil!
        a.label.should eq("GET h.test:8080/a?x=1 -> 200 OK")
        b = ic.enqueue_request("x".to_slice, method: "GET", target: "/a", host: "h.test", port: 9090,
          scheme: "http").not_nil!
        b.label.should eq("GET h.test:9090/a")
      end
    end

    it "identifies WHICH message on a socket, since every row on it shares the handshake" do
      with_store do |store|
        ic = Gori::Interceptor.new(Gori::Scope.load(store))
        ic.toggle
        out = ic.enqueue_ws("hello".to_slice, to_server: true, method: "GET", target: "/ws",
          host: "acme.test", port: 443, scheme: "https", flow_id: 9_i64, binary: false).not_nil!
        out.label.should eq("acme.test/ws client->server 5B")
        back = ic.enqueue_ws(Bytes[0xFF, 0xFE], to_server: false, method: "GET", target: "/ws",
          host: "acme.test", port: 443, scheme: "https", flow_id: 9_i64, binary: true).not_nil!
        back.label.should eq("acme.test/ws server->client 2B")
      end
    end

    # R9/F1-b. `apply_intercept_command`'s "edited" ack used to pass `desc = item.label`
    # (computed BEFORE the edit, off the item's ORIGINAL held bytes) unconditionally — so an
    # edit that legitimately changes a WS message's length acked the WRONG size: the caller's
    # only receipt for an irreversible forward named bytes that never went on the wire. `size:`
    # lets the settle side report what it is ACTUALLY about to forward.
    it "reports the size the caller PASSES, not the held item's original raw size (#123 ack fix)" do
      with_store do |store|
        ic = Gori::Interceptor.new(Gori::Scope.load(store))
        ic.toggle
        out = ic.enqueue_ws("line1\nline2\nline3".to_slice, to_server: true, method: "GET",
          target: "/ws", host: "acme.test", port: 443, scheme: "https", flow_id: 9_i64,
          binary: false).not_nil!
        out.raw.size.should eq(17)
        # An edit that grows the payload (e.g. appends text) must ack the NEW size.
        out.label(size: 19).should eq("acme.test/ws client->server 19B")
        # The default (no size: argument) still reflects the HELD bytes, for a plain
        # forward/drop where nothing was rewritten.
        out.label.should eq("acme.test/ws client->server 17B")
      end
    end

    # `size:` is a no-op for request/response — neither branch of `Item#label`'s case renders a
    # byte count — so passing it from the one shared call site in `apply_intercept_command`
    # cannot regress an HTTP ack (the complement `size:` has to hold).
    it "ignores size: for a request/response label — only the WS branches render a byte count" do
      with_store do |store|
        ic = Gori::Interceptor.new(Gori::Scope.load(store))
        ic.toggle
        req = ic.enqueue_request("x".to_slice, method: "GET", target: "/held",
          host: "127.0.0.1", port: 19201, scheme: "http").not_nil!
        req.label(size: 999).should eq(req.label)
        req.label(size: 999).should eq("GET 127.0.0.1:19201/held")
      end
    end

    # R4. The composition is ONE definition now: `InterceptView#row_label` and
    # `InterceptController#intercept_label` had their own per-kind branches and call this
    # instead, passing the EDITED method/target so a queue row and a forward toast name the
    # message about to be sent rather than the hold-time metadata. Same rule either way —
    # which is the point, since three separate branches is how `POST 127.0.0.1200 OK` shipped.
    it "composes an OVERRIDDEN method/target by exactly the same rule" do
      with_store do |store|
        ic = Gori::Interceptor.new(Gori::Scope.load(store))
        ic.toggle
        req = ic.enqueue_request("x".to_slice, method: "GET", target: "/held",
          host: "127.0.0.1", port: 19201, scheme: "http").not_nil!
        # A GET the operator edited into a PUT against another path, absolute-form and all.
        req.label("PUT", "http://127.0.0.1:19201/edited").should eq("PUT 127.0.0.1:19201/edited")
        # An unedited call is the no-argument one.
        req.label(req.method, req.target).should eq(req.label)

        resp = ic.enqueue_response("x".to_slice, flow_id: 1_i64, method: "POST", target: "200 OK",
          host: "127.0.0.1", port: 19201, scheme: "http").not_nil!
        # A 200→201 status edit, which is what the editor's first line gives back.
        resp.label("POST", "201 CREATED").should eq("POST 127.0.0.1:19201 -> 201 CREATED")
        resp.label("POST", "201 CREATED").should_not contain("127.0.0.1201")
      end
    end
  end

  # The head/body boundary an intercept edit is split on. Shared with `H2::StreamGate`, which
  # encodes the head half, so the surface that acks the edit and the gate that applies it
  # cannot disagree about whether an edit added a body.
  describe ".split_edit" do
    it "takes the EARLIEST blank line in either spelling" do
      head, body = Gori::Interceptor.split_edit("GET / HTTP/2\r\nHost: h\r\n\r\nBODY".to_slice)
      String.new(head).should eq("GET / HTTP/2\r\nHost: h\r\n\r\n")
      body.should be_true
      # LF-joined head (what the intercept editor's TextArea produces) whose BODY carries a
      # CRLFCRLF: preferring the CRLF form took the boundary INSIDE the body.
      head, body = Gori::Interceptor.split_edit("GET / HTTP/2\nHost: h\n\nA\r\n\r\nB".to_slice)
      String.new(head).should eq("GET / HTTP/2\nHost: h\n\n")
      body.should be_true
    end

    # The mixed `\n\r\n` (bare-LF last header, CRLF blank line) is the third spelling the h1
    # edit path splits at (`Env.head_body_separator`); missing it read the body as header lines.
    it "takes the mixed LF-CRLF blank line, as the h1 path does" do
      head, body = Gori::Interceptor.split_edit("POST / HTTP/2\r\nHost: h\r\nx-a: 1\n\r\n{\"a\":1}".to_slice)
      String.new(head).should eq("POST / HTTP/2\r\nHost: h\r\nx-a: 1\n\r\n")
      body.should be_true
    end

    it "reports no body for a head-only edit, in either spelling" do
      Gori::Interceptor.split_edit("GET / HTTP/2\r\nHost: h\r\n\r\n".to_slice)[1].should be_false
      Gori::Interceptor.split_edit("GET / HTTP/2\nHost: h\n\n".to_slice)[1].should be_false
      # No blank line at all: the whole thing is the head.
      Gori::Interceptor.split_edit("GET / HTTP/2".to_slice)[1].should be_false
    end

    # The boundary indexes BYTES. Scanning a String counted CHARACTERS, so one non-ASCII
    # character in the head put the split a byte short of the blank line: the head came back
    # truncated mid-separator and a body-less edit reported a body — which is how `refuse_edit`
    # below came to reject an h2 edit whose only sin was a UTF-8 header value.
    it "counts BYTES, so a non-ASCII header value does not shift the boundary" do
      ["\r\n", "\n"].each do |eol|
        raw = "GET / HTTP/2#{eol}x-test: café#{eol}#{eol}".to_slice
        head, body = Gori::Interceptor.split_edit(raw)
        head.size.should eq(raw.size) # the WHOLE thing is the head
        body.should be_false
      end
      # ...and the same head with a body still splits at the real separator.
      head, body = Gori::Interceptor.split_edit("POST / HTTP/2\r\nx-test: café\r\n\r\nBODY".to_slice)
      String.new(head).should eq("POST / HTTP/2\r\nx-test: café\r\n\r\n")
      body.should be_true
    end

    # Held bytes are wire bytes and need not decode as UTF-8; the split must not care.
    it "splits bytes that are not valid UTF-8 at all" do
      io = IO::Memory.new
      io.write "GET / HTTP/2\r\nx-b: ".to_slice
      io.write Bytes[0xFF, 0xFE]
      io.write "\r\n\r\nB".to_slice
      raw = io.to_slice
      head, body = Gori::Interceptor.split_edit(raw)
      head.size.should eq(raw.size - 1)
      body.should be_true
    end
  end
  # R3-F1/F2, the surface half. `refuse_edit` is what every surface that offers an edit asks
  # BEFORE it decides, because the settle side can only discard — and discarding after an ack
  # is how "edited: GET 127.0.0.1/unf3" came to mean "the original went on the wire".
  describe "Item#refuse_edit" do
    it "refuses every edit to a message gori cannot apply one to, and says why" do
      with_store do |store|
        ic = Gori::Interceptor.new(Gori::Scope.load(store))
        ic.toggle
        item = ic.enqueue_request("GET /unf3 HTTP/2\r\nHost: h\r\n\r\n".to_slice, method: "GET",
          target: "/unf3", host: "h", port: 443, scheme: "https", head_only: true,
          edit_refusal: "the value of \"x-evil\" carries a CR or LF").not_nil!
        item.refuse_edit("GET /OPERATOR-EDIT HTTP/2\r\nHost: h\r\n\r\n".to_slice)
          .not_nil!.should contain("x-evil")
        # ...including one that changes nothing structural: the refusal is about the MESSAGE.
        item.refuse_edit(item.raw).not_nil!.should contain("x-evil")
      end
    end

    it "refuses a body added to a head-only (h2) hold, and allows a head-only edit" do
      with_store do |store|
        ic = Gori::Interceptor.new(Gori::Scope.load(store))
        ic.toggle
        item = ic.enqueue_request("GET /p HTTP/2\r\nHost: h\r\n\r\n".to_slice, method: "GET",
          target: "/p", host: "h", port: 443, scheme: "https", head_only: true).not_nil!
        item.refuse_edit("GET /edited HTTP/2\r\nHost: h\r\n\r\nOPERATORBODY".to_slice)
          .not_nil!.should contain("HEAD only")
        # ...behind the mixed LF-CRLF blank line too, which the split used to miss and ack.
        item.refuse_edit("GET /edited HTTP/2\r\nHost: h\n\r\nOPERATORBODY".to_slice)
          .not_nil!.should contain("HEAD only")
        # Complement: the same edit without a body is applied.
        item.refuse_edit("GET /edited HTTP/2\r\nHost: h\r\n\r\n".to_slice).should be_nil
        # ...and so is one that only declares a content-length. That value is the operator's
        # RFC 9113 §8.1.1 probe, not a body.
        item.refuse_edit("POST /edited HTTP/2\r\nHost: h\r\ncontent-length: 3\r\n\r\n".to_slice)
          .should be_nil
        # ...and so is a head carrying a non-ASCII header value, which the char-vs-byte split
        # used to report as a body the operator could only clear by deleting the character.
        item.refuse_edit("GET /edited HTTP/2\r\nHost: h\r\nx-test: café\r\n\r\n".to_slice).should be_nil
        item.refuse_edit("GET /edited HTTP/2\nHost: h\nx-test: café\n\n".to_slice).should be_nil
      end
    end

    # The settle side reads the edited text back into fields and, when it cannot, forwards the
    # held message instead: the surface has to say so first.
    it "refuses an h2 or h3 edit whose head no longer reads as one, and only there" do
      with_store do |store|
        ic = Gori::Interceptor.new(Gori::Scope.load(store))
        ic.toggle
        ic.set_direction(Gori::Interceptor::Direction::Both)
        req = "GET /p HTTP/2\r\nHost: h\r\n\r\n".to_slice
        bad = "GET /p HTTP/2\r\nHost: h\r\nno colon\r\n\r\nbody".to_slice
        hold = ->(h2 : Bool, h3 : Bool) do
          ic.enqueue_request(req, method: "GET", target: "/p", host: "h", port: 443,
            scheme: "https", http2: h2, http3: h3).not_nil!
        end

        h2 = hold.call(true, false)
        h2.refuse_edit(bad).not_nil!.should contain("over HTTP/2: \"no colon\"")
        h2.refuse_edit("GET /q HTTP/2\r\nHost: h\r\n\r\nbody".to_slice).should be_nil
        hold.call(false, true).refuse_edit(bad).not_nil!.should contain("over HTTP/3")
        # h1 forwards what was typed, malformed line included.
        hold.call(false, false).refuse_edit(bad).should be_nil

        resp = ic.enqueue_response("HTTP/2 200\r\n\r\n".to_slice, flow_id: nil, method: "GET",
          target: "200", host: "h", port: 443, scheme: "https", http2: true).not_nil!
        resp.refuse_edit("HTTP/2 nope\r\n\r\n".to_slice).not_nil!.should contain("numeric code")
        resp.refuse_edit("HTTP/2 404 Not Found\r\n\r\n".to_slice).should be_nil
      end
    end

    it "leaves an h1 hold (head AND body) free to carry a body, as it always has" do
      with_store do |store|
        ic = Gori::Interceptor.new(Gori::Scope.load(store))
        ic.toggle
        item = ic.enqueue_request("POST /p HTTP/1.1\r\nHost: h\r\n\r\nab".to_slice, method: "POST",
          target: "/p", host: "h", port: 80, scheme: "http").not_nil!
        item.head_only?.should be_false
        item.edit_refusal.should be_nil
        item.refuse_edit("POST /p HTTP/1.1\r\nHost: h\r\nContent-Length: 1\r\n\r\nZZZZ".to_slice)
          .should be_nil
      end
    end
  end
end

# The intercept forward is the THIRD send seam (with `Repeater::Sender` and `Fuzz::Sender`), so
# the active session slot's header overlay applies to a held REQUEST going back on the wire —
# `Interceptor#overlay_slot` says so. It applied on `forward`/`forward_all` and NOT on
# `toggle`, so a project browsing as the "admin" slot had the requests released by turning
# catch off reach the origin as a DIFFERENT identity than every other request in the session,
# with nothing saying so.
#
# `release_all` is the ONE release that must NOT overlay, and its spec is below: `Session#close`
# drops the binding layer immediately before calling it, so an overlay there is either a no-op
# or — when the layer has since been rebound by another `Session.open` — this project's held
# requests stamped with ANOTHER project's slot headers.
private def with_slot_layer(store, &)
  slots = Gori::SessionSlots.load(store)
  slots.save([Gori::SessionSlot.new("admin", set_headers: [{"X-Who", "admin"}])])
  bindings = Gori::Bindings.load(store, slots)
  slots.activate("admin")
  previous = Gori::Env.layer
  Gori::Env.layer = bindings
  begin
    yield
  ensure
    Gori::Env.layer = previous
  end
end

private def hold_one(ic) : Channel(Gori::Interceptor::Decision)
  ch = Channel(Gori::Interceptor::Decision).new
  spawn do
    ch.send(ic.hold_request("GET /me HTTP/1.1\r\nHost: h\r\n\r\n".to_slice,
      method: "GET", target: "/me", host: "h", port: 80, scheme: "http"))
  end
  Fiber.yield
  ch
end

describe "Gori::Interceptor — the session-slot overlay on every release" do
  it "applies it on forward, forward_all and toggle-off alike" do
    {
      "forward"     => ->(ic : Gori::Interceptor) { ic.forward(ic.pending.first.id); nil },
      "forward_all" => ->(ic : Gori::Interceptor) { ic.forward_all; nil },
      "toggle-off"  => ->(ic : Gori::Interceptor) { ic.toggle; nil },
    }.each do |name, release|
      with_store do |store|
        with_slot_layer(store) do
          ic = Gori::Interceptor.new(Gori::Scope.load(store))
          ic.toggle
          ch = hold_one(ic)
          release.call(ic)
          sent = String.new(ch.receive.bytes)
          fail "#{name} skipped the session-slot overlay: #{sent.inspect}" unless sent.includes?("X-Who: admin")
        end
      end
    end
  end

  # Shutdown is the exception, and it has to stay one. `Session#close` runs
  # `Env.layer = nil if Env.layer.same?(@bindings)` on the line ABOVE `@interceptor.release_all`
  # — deliberately, so a `$SESSION` cannot resolve against a closed project's table. If the
  # guard does not fire (a second `Session.open`, or MCP's `bind_binding_layer`, rebound the
  # layer first) the layer that survives belongs to a DIFFERENT project, and overlaying with it
  # is the cross-project leak that drop exists to prevent.
  it "leaves release_all byte-exact, even with a slot layer still installed" do
    with_store do |store|
      with_slot_layer(store) do
        ic = Gori::Interceptor.new(Gori::Scope.load(store))
        ic.toggle
        ch = hold_one(ic)
        ic.release_all
        String.new(ch.receive.bytes).should_not contain("X-Who")
      end
    end
  end

  # A held RESPONSE is travelling to the operator's own browser and a WS frame has no header
  # lines — `overlay_slot`'s two other gates. The bulk releases inherit them by construction
  # (one helper), and this pins that they do.
  it "leaves a held response byte-exact on toggle-off" do
    with_store do |store|
      with_slot_layer(store) do
        ic = Gori::Interceptor.new(Gori::Scope.load(store))
        ic.toggle
        ch = Channel(Gori::Interceptor::Decision).new
        spawn do
          ch.send(ic.hold_response("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n".to_slice,
            flow_id: 1_i64, method: "GET", target: "200 OK", host: "h", port: 80, scheme: "http"))
        end
        Fiber.yield
        ic.toggle
        String.new(ch.receive.bytes).should_not contain("X-Who")
      end
    end
  end
end

# Turning catch OFF forwards every held message irreversibly, exactly as `forward_all` does —
# and `forward_all` returns its count because "this toast is the operator's only record of how
# many irreversible decisions just went out". `toggle` returned a bare Bool, so every surface
# said "intercept off" for a flip that had just released four held requests.
describe "Gori::Interceptor::ToggleResult" do
  it "counts what the flip actually released, and reports 0 when turning ON" do
    with_store do |store|
      ic = Gori::Interceptor.new(Gori::Scope.load(store))
      on = ic.toggle
      on.enabled?.should be_true
      on.released.should eq(0)

      2.times { hold_one(ic) }
      ic.pending_count.should eq(2)

      off = ic.toggle
      off.enabled?.should be_false
      off.released.should eq(2)
      ic.pending_count.should eq(0)

      # Nothing held → nothing claimed, the same answer `forward_all` gives.
      ic.toggle.released.should eq(0)
    end
  end
end

# #1430. The edit-and-forward receipt (CLI `intercept edit`, MCP `intercept_forward_edit`, the
# TUI's agent note) named the HELD request — `edited: GET 127.0.0.1/bf2` — while the origin
# received `DELETE /changed?x=1`. `edited_label` reads the method/target off the bytes that
# actually go out, by the same parse the TUI editor's queue row uses.
describe "Gori::Interceptor::Item#edited_label (#1430)" do
  it "names the EDITED method and target of a request, not the held ones" do
    with_store do |store|
      ic = Gori::Interceptor.new(Gori::Scope.load(store))
      ic.toggle
      req = ic.enqueue_request("GET /bf2 HTTP/1.1\r\n\r\n".to_slice, method: "GET", target: "/bf2",
        host: "127.0.0.1", port: 19201, scheme: "http").not_nil!
      edit = "DELETE /changed?x=1 HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".to_slice
      req.edited_label(edit).should eq("DELETE 127.0.0.1:19201/changed?x=1")
      req.edited_method_target(edit).should eq({"DELETE", "/changed?x=1"})
      # LF-joined (the TUI editor's text) and absolute-form (a forward-proxy hold) read alike.
      req.edited_label("PUT http://127.0.0.1:19201/x HTTP/1.1\nHost: h\n\n".to_slice)
        .should eq("PUT 127.0.0.1:19201/x")
    end
  end

  it "names an edited response's status, keeping the request method" do
    with_store do |store|
      ic = Gori::Interceptor.new(Gori::Scope.load(store))
      ic.toggle
      resp = ic.enqueue_response("HTTP/1.1 200 OK\r\n\r\n".to_slice, flow_id: 1_i64, method: "POST",
        target: "200 OK", host: "127.0.0.1", port: 19201, scheme: "http").not_nil!
      resp.edited_label("HTTP/1.1 403 Forbidden\r\nX: y\r\n\r\n".to_slice)
        .should eq("POST 127.0.0.1:19201 -> 403 Forbidden")
      resp.edited_label("HTTP/1.1  404 Not Found\r\n\r\n".to_slice).should eq("POST 127.0.0.1:19201 -> 404 Not Found")
      resp.edited_label("HTTP/1.1\r\n\r\n".to_slice).should eq("POST 127.0.0.1:19201 -> 200 OK")
      # CR-only edits must stop at `\r` so headers and bodies never leak into the label.
      resp.edited_label("HTTP/1.1 403 Forbidden\rSet-Cookie: s=secret\r\rbody".to_slice)
        .should eq("POST 127.0.0.1:19201 -> 403 Forbidden")
      resp.edited_label("HTTP/1.1\rSet-Cookie: s=secret\r\rbody".to_slice)
        .should eq("POST 127.0.0.1:19201 -> 200 OK")
    end
  end

  it "keeps a WebSocket message's handshake label but reports the edited size" do
    with_store do |store|
      ic = Gori::Interceptor.new(Gori::Scope.load(store))
      ic.toggle
      out = ic.enqueue_ws("hello".to_slice, to_server: true, method: "GET", target: "/ws",
        host: "acme.test", port: 443, scheme: "https", flow_id: 9_i64, binary: false).not_nil!
      # A payload whose first "line" looks like a start line must not rename the socket.
      out.edited_label("DELETE /evil HTTP/1.1".to_slice).should eq("acme.test/ws client->server 21B")
    end
  end

  it "keeps the held value for a token the start line does not carry" do
    with_store do |store|
      ic = Gori::Interceptor.new(Gori::Scope.load(store))
      ic.toggle
      req = ic.enqueue_request("x".to_slice, method: "GET", target: "/held",
        host: "127.0.0.1", port: 19201, scheme: "http").not_nil!
      req.edited_label("\r\nHost: h\r\n\r\n".to_slice).should eq("GET 127.0.0.1:19201/held")
      req.edited_label("POST\r\n\r\n".to_slice).should eq("POST 127.0.0.1:19201/held")
      req.edited_label("POST\rAuthorization: Bearer secret\r\rbody".to_slice).should eq("POST 127.0.0.1:19201/held")
      req.edited_label(Bytes.empty).should eq("GET 127.0.0.1:19201/held")
      # A doubled space or a tab between tokens is still a target, not an absent one.
      req.edited_label("DELETE  /changed HTTP/1.1\r\n\r\n".to_slice).should eq("DELETE 127.0.0.1:19201/changed")
      req.edited_label("DELETE\t/changed\tHTTP/1.1\r\n\r\n".to_slice).should eq("DELETE 127.0.0.1:19201/changed")
      # Only the first line is decoded, and a non-UTF-8 octet in it does not raise.
      req.edited_label(Bytes[0x50, 0x55, 0x54, 0x20, 0x2f, 0xff, 0x0a]).should start_with("PUT 127.0.0.1:19201/")
    end
  end
end

# The transport a hold arrived on is provenance the Item carries (Send flow to… → Repeater picks
# the tab's transport from it): the h2 gate says so, and a version token in the bytes does not.
describe "Gori::Interceptor::Item#http2?" do
  it "is false for an h1 hold whatever its request line claims, and true when the gate says h2" do
    with_store do |store|
      ic = Gori::Interceptor.new(Gori::Scope.load(store))
      ic.toggle
      h1 = ic.enqueue_request("GET / HTTP/2\r\n\r\n".to_slice,
        method: "GET", target: "/", host: "acme.test", port: 80, scheme: "http").not_nil!
      h2 = ic.enqueue_request("GET / HTTP/2\r\n\r\n".to_slice,
        method: "GET", target: "/", host: "acme.test", port: 443, scheme: "https", http2: true).not_nil!
      h1.http2?.should be_false
      h2.http2?.should be_true
    end
  end
end

# #825: the QUIC relay's holds say so the same way, and the two flags are one choice — a
# hold is on at most one of them, and a response hold carries it as its request's does.
describe "Gori::Interceptor::Item#http3?" do
  it "is true only for a hold the HTTP/3 relay enqueued, on either side" do
    with_store do |store|
      ic = Gori::Interceptor.new(Gori::Scope.load(store))
      ic.toggle
      h2 = ic.enqueue_request("GET / HTTP/3\r\n\r\n".to_slice,
        method: "GET", target: "/", host: "acme.test", port: 443, scheme: "https", http2: true).not_nil!
      h3 = ic.enqueue_request("GET / HTTP/3\r\n\r\n".to_slice,
        method: "GET", target: "/", host: "acme.test", port: 443, scheme: "https", http3: true).not_nil!
      resp = ic.enqueue_response("HTTP/3 200\r\n\r\n".to_slice, flow_id: 7_i64,
        method: "GET", target: "/", host: "acme.test", port: 443, scheme: "https", http3: true).not_nil!
      h2.http3?.should be_false
      h3.http3?.should be_true
      h3.http2?.should be_false
      resp.http3?.should be_true
    end
  end
end

describe "Gori::Interceptor#client_gone" do
  it "marks the hold once and leaves it in the queue to be decided" do
    with_store do |store|
      ic = Gori::Interceptor.new(Gori::Scope.load(store))
      ic.toggle
      item = ic.enqueue_request("GET / HTTP/1.1\r\n\r\n".to_slice, method: "GET", target: "/",
        host: "acme.test", port: 80, scheme: "http").not_nil!
      item.client_gone?.should be_false
      before = ic.revision

      ic.client_gone(item.id)
      item.client_gone?.should be_true
      ic.revision.should eq(before + 1) # the queue redraws, and the bridge republishes
      ic.client_gone(item.id)
      ic.client_gone(item.id + 1) # not held
      ic.revision.should eq(before + 1)

      ic.pending.should eq([item])
      ic.forward(item.id).should be_true
    end
  end
end
