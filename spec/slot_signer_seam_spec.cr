require "./spec_helper"
require "./support/sigv4_origin"

# The slot's signer at every place a request leaves gori as that slot (#2298). A seam spec: the
# property is that what was SIGNED is what the socket CARRIED, so each example dials
# `SigV4Origin`, which recomputes the signature from the bytes it read.

private alias F = Gori::Fuzz
private alias R = Gori::Repeater
private alias Slot = Gori::SessionSlot

private OLD_AUTH = "AWS4-HMAC-SHA256 Credential=OLDKEY/20200101/us-east-1/execute-api/aws4_request, " \
                   "SignedHeaders=accept;host;x-amz-date, Signature=#{"0" * 64}"
private OK_FIRST  = "ok AKIDEXAMPLE us-east-1 execute-api"
private OK_SECOND = "ok AKIDSECOND us-east-1 execute-api"

private def captured(port : Int32, target = "/prod/items?b=2&a=1", body = "") : String
  "#{body.empty? ? "GET" : "POST"} #{target} HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nAccept: */*\r\n" \
  "X-Amz-Date: 20200101T000000Z\r\nAuthorization: #{OLD_AUTH}\r\n" \
  "#{body.empty? ? "" : "Content-Type: application/json\r\nContent-Length: #{body.bytesize}\r\n"}\r\n#{body}"
end

private def with_origin(slot = Slot.new("aws", signer: aws_signer), &)
  origin = SigV4Origin.new
  begin
    with_aws_env { with_active_slot(slot) { |store| yield origin, store } }
  ensure
    origin.close
  end
end

private def plan(port : Int32, requests : Array(String), **opts) : R::Plan
  R::Plan.build(R::PlanOptions.new(requests.map(&.to_slice), **opts,
    origin: R::Origin.new("http", "127.0.0.1", port)), ungated_outbound)
end

private def sender(port : Int32, outbound = ungated_outbound, **opts) : F::Sender
  F::Sender.new(F::Origin.new("http", "127.0.0.1", port), outbound, **opts, verify: false, timeout: 5.seconds)
end

private def unset_signer : Gori::SlotSigner
  aws_signer("access=AWS_KEY secret=NOT_SET region=us-east-1 service=execute-api")
end

private def authorize_run(origin, store, identities, http_version = "HTTP/1.1", outbound = ungated_outbound) : Gori::Authorize::Target
  id = store.insert_flow(Gori::Store::CapturedRequest.new(created_at: 1_i64, scheme: "http", host: "127.0.0.1",
    port: origin.port, method: "GET", target: "/prod/items?b=2&a=1", http_version: http_version,
    head: captured(origin.port).sub("HTTP/1.1", http_version).to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy))
  detail = store.get_flow(id).not_nil!
  Gori::Authorize::Passive.changing_identity_count(detail, identities).should eq(identities.count { |i| i.signer != identities[0].signer })
  Gori::Authorize::Engine.live(outbound, false, 5.seconds, overrides: nil).run(detail, identities).not_nil!
end

describe "a slot's signer on the Repeater" do
  it "signs an edited request over HTTP/1.1, and what is recorded is what arrived" do
    with_origin(Slot.new("aws", set_headers: [{"X-Amz-Meta-Who", "slot"}], signer: aws_signer("access=AWS_KEY secret=AWS_SECRET"))) do |origin|
      p = plan(origin.port, [captured(origin.port, "/prod/items?b=edited value%2F&a=1", %({"edited":true}))])
      p.refusal.should be_nil
      wire = p.wire_bytes
      p.send_wire(wire).error.should be_nil
      origin.verdicts.should eq([OK_FIRST])
      seen = origin.seen[0]
      wire.should eq(seen.head + seen.body)
      # The operator's own lines are untouched, and the overlay's header is covered.
      seen.header("accept").should eq(" */*")
      seen.header("authorization").not_nil!.should contain("SignedHeaders=accept;content-type;host;x-amz-date;x-amz-meta-who,")
    end
  end

  it "signs over HTTP/2, --verbatim included, with lower-case names" do
    with_origin do |origin|
      plan(origin.port, [captured(origin.port, body: "{}")], http2: true).send.error.should be_nil
      # Verbatim keeps field case, so an upper-case name of the operator's own would be
      # malformed here; the ones gori writes must not be.
      raw = "GET /prod/x HTTP/2\r\nHost: vhost.test\r\naccept: */*\r\nAuthorization: #{OLD_AUTH}\r\n\r\n"
      plan(origin.port, [raw], http2: true, expand_request: false, expand_bindings: false, preserve_field_case: true).send.error.should be_nil
      origin.verdicts.should eq([OK_FIRST, OK_FIRST])
      origin.seen[1].header("host").should eq("vhost.test")
    end
  end

  # The signature covers the slot's own header under the name that goes out: lower case on a
  # send that keeps field names as written.
  it "signs a slot header it lowercased for a verbatim HTTP/2 send, on both senders" do
    with_origin(Slot.new("aws", set_headers: [{"X-Amz-Meta-Who", "slot"}], signer: aws_signer)) do |origin|
      raw = "GET /prod/x HTTP/2\r\nHost: vhost.test\r\naccept: */*\r\n\r\n"
      plan(origin.port, [raw], http2: true, expand_request: false, expand_bindings: false, preserve_field_case: true).send.error.should be_nil
      sender(origin.port, http2: true, expand_bindings: false, preserve_field_case: true).send(raw.to_slice, nil).error.should be_nil
      origin.verdicts.should eq([OK_FIRST, OK_FIRST])
      origin.seen.map(&.header("x-amz-meta-who")).should eq(["slot", "slot"])
    end
  end

  # The encoder repairs a stale gRPC length prefix after every byte pass, so the hash has to be
  # over the body it will send.
  it "signs the reframed gRPC body" do
    with_origin(Slot.new("aws", signer: aws_signer("access=AWS_KEY secret=AWS_SECRET region=us-east-1 service=s3"))) do |origin|
      body = String.new(Bytes[0, 0, 0, 0, 9, 0x0a, 0x01, 0x61])
      raw = "POST /pkg.Svc/M HTTP/2\r\nHost: h\r\nContent-Type: application/grpc\r\n\r\n#{body}"
      plan(origin.port, [raw], http2: true, reframe_grpc: true).send.error.should be_nil
      origin.verdicts.should eq(["ok AKIDEXAMPLE us-east-1 s3"])
      origin.seen[0].body.should eq(Bytes[0, 0, 0, 0, 3, 0x0a, 0x01, 0x61])
    end
  end

  it "signs every member of a pipelined group and of a race" do
    with_origin do |origin|
      group = plan(origin.port, [captured(origin.port, "/a"), captured(origin.port, "/b", "{}")])
      group.send_group.map(&.error).should eq([nil, nil])
      group.send_race.map(&.error).should eq([nil, nil])
      origin.verdicts.should eq([OK_FIRST] * 4)
    end
  end

  it "refuses before the dial when it cannot sign, up front and at the send" do
    with_origin(Slot.new("aws", signer: unset_signer)) do |origin|
      p = plan(origin.port, [captured(origin.port)])
      p.refusal.not_nil!.should contain("$NOT_SET is not set")
      p.send_wire(p.wire_bytes).error.not_nil!.should contain("$NOT_SET is not set")
      group = plan(origin.port, [captured(origin.port, "/a"), captured(origin.port, "/b")])
      group.send_group.each(&.error.not_nil!.should(contain("$NOT_SET is not set")))
      sleep 50.milliseconds
      origin.connections.should eq(0)
    end
  end

  it "does not sign a field-native request, and does not refuse one either" do
    with_origin(Slot.new("aws", signer: unset_signer)) do |origin|
      fields = [{":method", "GET"}, {":path", "/"}, {":scheme", "http"}, {":authority", "h"}]
      p = R::Plan.build(R::PlanOptions.new([] of Bytes, h2_fields: fields, http2: true,
        origin: R::Origin.new("http", "127.0.0.1", origin.port)), ungated_outbound)
      p.refusal.should be_nil
      p.send.error.should be_nil
      origin.verdicts.should eq(["no single Authorization (0)"])
    end
  end

  # A `Location` the remote chose is not the origin the operator named: neither the signature,
  # nor the session token, nor a fresh signature with these credentials goes there.
  it "carries no signature, token or signing to another origin on a redirect" do
    away = SigV4Origin.new
    begin
      with_origin(Slot.new("aws", signer: aws_signer("access=AWS_KEY secret=AWS_SECRET token=AWS_KEY2 region=us-east-1 service=execute-api"))) do |origin|
        origin.status = 302
        origin.extra = "Location: http://127.0.0.1:#{away.port}/next\r\n"
        p = plan(origin.port, [captured(origin.port).sub("\r\n\r\n", "\r\nX-Amz-Security-Token: CAPTURED\r\n\r\n")])
        wire = p.wire_bytes
        R::Redirect.follow(p, wire, p.send_wire(wire), 3, -> { ungated_outbound }) { |_, _, _, _, _| nil }
        origin.verdicts.should eq([OK_FIRST])
        away.verdicts.should eq(["no single Authorization (0)"])
        away.seen[0].header("x-amz-security-token").should be_nil
      end
    ensure
      away.close
    end
  end

  it "signs a hop that stays on the origin again, over the new target" do
    with_origin do |origin|
      origin.status = 302
      origin.extra = "Location: /next\r\n"
      p = plan(origin.port, [captured(origin.port)])
      wire = p.wire_bytes
      R::Redirect.follow(p, wire, p.send_wire(wire), 1, -> { ungated_outbound }) { |_, _, _, _, _| nil }
      origin.seen.map(&.target).should eq(["/prod/items?b=2&a=1", "/next"])
      origin.verdicts.should eq([OK_FIRST, OK_FIRST])
    end
  end
end

describe "a slot's signer on the Fuzzer" do
  {true, false}.each do |keep_alive|
    {false, true}.each do |http2|
      it "signs every payload over #{http2 ? "HTTP/2" : "HTTP/1.1"}, keep-alive #{keep_alive ? "on" : "off"}" do
        with_origin do |origin|
          cfg = F::Config.new(concurrency: 2, keep_bodies: :all, keep_alive: keep_alive)
          words = %w[one two&x=1 a+b %2e%2e ünï]
          fuzz = F::Plan.build(F::PlanOptions.new(captured(origin.port, "/prod/§a§?q=§b§", %({"v":"§c§"})),
            target: "http://127.0.0.1:#{origin.port}", http2: http2, verify: false,
            sources: [F::InlineList.new(words)] of F::PayloadSource, config: cfg), ungated_outbound)
          results = [] of F::Result
          fuzz.engine.run { |ev| results << ev.result if ev.is_a?(F::ResultEvent) }
          results.size.should eq(words.size * 3)
          results.compact_map(&.error).should be_empty
          origin.verdicts.uniq.should eq([OK_FIRST])
          origin.seen.map { |s| {s.target, s.body} }.uniq!.size.should be > words.size
          # The row keeps the template's request; the wire that travels beside it is what arrived.
          results.each { |r| String.new(r.request.not_nil!).should contain("Credential=OLDKEY") }
          wires = results.map { |r| String.new(r.wire.not_nil!) }
          wires.each(&.should(contain("Credential=AKIDEXAMPLE")))
          wires.each(&.should(contain("\r\nauthorization: AWS4"))) if http2
          wires.sort.should eq(origin.seen.map { |s| String.new(s.head + s.body) }.sort!) unless http2
          (origin.connections <= 2).should eq(keep_alive)
        end
      end
    end
  end

  it "signs a race and a pipelined group" do
    with_origin do |origin|
      s = sender(origin.port, http2: false)
      s.send_pipeline([captured(origin.port, "/a").to_slice, captured(origin.port, "/b", "{}").to_slice]).map(&.error).should eq([nil, nil])
      job = F::Job.new(0_i64, [] of String, nil, captured(origin.port, "/r").to_slice)
      s.send_race([job, job]).map(&.error).should eq([nil, nil])
      origin.verdicts.should eq([OK_FIRST] * 4)
    end
  end

  it "signs a WebSocket handshake without the headers the engine rewrites" do
    with_origin do |origin|
      head = captured(origin.port, "/ws").sub("SignedHeaders=accept", "SignedHeaders=sec-websocket-key;accept")
        .sub("\r\n\r\n", "\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: AAAA\r\n\r\n")
      sender(origin.port, http2: false).send_ws(head.to_slice, [] of F::WsFrame, nil)
      plan(origin.port, [head]).send_ws([] of R::WsEngine::OutMsg, 1.second)
      origin.verdicts.should eq([OK_FIRST, OK_FIRST])
    end
  end

  # Without its Authorization a request has no region to sign for, so that one variant cannot be
  # sent. The header is kept and the search goes on.
  it "minimizes a signed request, keeping the header the scope is read from" do
    with_origin(Slot.new("aws", signer: aws_signer("access=AWS_KEY secret=AWS_SECRET"))) do |origin|
      report = R::Minimize.run(captured(origin.port).gsub("\r\n", "\n"), auto_cl: true,
        resolve: ->(text : String) { Gori::Env.normalize_crlf(text.to_slice) },
        backend: sender(origin.port, http2: false)) { }
      report.aborted.should be_false
      report.minimized_text.should contain("Authorization: #{OLD_AUTH}")
      report.minimized_text.should_not contain("Accept:")
      report.minimized_text.should_not contain("a=1")
      origin.verdicts.uniq.should eq([OK_FIRST])
    end
  end

  # Not a retryable failure: the variable is as unset on the second try.
  it "blocks the run without a send, a retry or a spent budget slot when it cannot sign" do
    with_origin(Slot.new("aws", signer: unset_signer)) do |origin, store|
      store.set_setting(Gori::Settings::PROJECT_OUTBOUND_MAX_REQUESTS_KEY, "3").should be_true
      budget = Gori::Outbound.interactive(Gori::Scope.load(store))
      s = sender(origin.port, budget, http2: false)
      cfg = F::Config.new(concurrency: 1, retries: 3, retry_pause: 1.millisecond)
      tpl = F::Template.parse(captured(origin.port, "/§a§"))
      gen = F::Generator.new(tpl, [F::PayloadSet.new(F::InlineList.new(%w[x y]))], cfg)
      errors = [] of String?
      F::Engine.new(gen, F::Matcher.new, s, cfg).run { |ev| errors << ev.result.error if ev.is_a?(F::ResultEvent) }
      errors.size.should eq(2)
      errors.each(&.not_nil!.should(contain("$NOT_SET is not set")))
      s.blocked.should eq(2)
      s.blocked_reason.not_nil!.should contain("not signed")
      job = F::Job.new(0_i64, [] of String, nil, captured(origin.port).to_slice)
      s.send_race([job, job]).size.should eq(2)
      s.send_pipeline([captured(origin.port).to_slice]).size.should eq(1)
      s.send_ws(captured(origin.port).to_slice, [] of F::WsFrame, nil)[0].error.not_nil!.should contain("not signed")
      s.blocked.should eq(6)
      # All of it refused under a budget of three, and all three are still there.
      3.times { budget.admit.should be_nil }
      budget.admit.should eq(Gori::Outbound::BUDGET_SPENT_ERROR)
      origin.connections.should eq(0)
    end
  end
end

describe "a slot's signer on the Miner and Discover" do
  it "signs what a miner hook returned, not what it was handed" do
    posix_only!("the hook is a shell script")
    hook = File.tempname("gori-sig-hook", ".sh")
    File.write(hook, "#!/bin/sh\nsed 's|[*]/[*]|hooked|'\n", perm: 0o755)
    begin
      with_origin do |origin|
        backend = Gori::Miner::HookBackend.new(sender(origin.port, http2: false, slot_overlay: false), [hook], 5.seconds)
        backend.send(captured(origin.port).to_slice, nil).error.should be_nil
        origin.verdicts.should eq([OK_FIRST])
        origin.seen[0].header("accept").not_nil!.should contain("hooked")
      end
    ensure
      File.delete?(hook)
    end
  end

  {false, true}.each do |http2|
    it "signs a crawl over #{http2 ? "HTTP/2" : "HTTP/1.1"} with the slot's region and service" do
      with_origin do |origin|
        crawler = Gori::Discover::Sender.new(verify: false, http2: http2)
        result = crawler.fetch("http", "127.0.0.1", origin.port, "/a?b=1")
        crawler.close
        result.error.should be_nil
        origin.verdicts.should eq([OK_FIRST])
        result.wire.should eq(origin.seen[0].head) unless http2
        String.new(result.wire.not_nil!).should contain("\r\nauthorization: AWS4") if http2
      end
    end
  end

  it "refuses a crawl that names no region, since a crawled GET has no signature to read one from" do
    with_origin(Slot.new("aws", signer: aws_signer("access=AWS_KEY secret=AWS_SECRET"))) do |origin|
      crawler = Gori::Discover::Sender.new(verify: false)
      crawler.fetch("http", "127.0.0.1", origin.port, "/").error.not_nil!.should contain("add region=")
      crawler.close
      origin.connections.should eq(0)
    end
  end
end

# Counts the project budget slots a crawl takes and hands back.
private class CountingScope < Gori::Discover::OpenScope
  getter taken = 0

  def admit : String?
    @taken += 1
    nil
  end

  def refund(n : Int32) : Nil
    @taken -= n
  end
end

describe "a crawl whose slot cannot sign" do
  it "ends on the reason, with no retry and no budget spent" do
    with_origin(Slot.new("aws", signer: unset_signer)) do |origin|
      scope = CountingScope.new
      cfg = Gori::Discover::Config.new(spider: true, bruteforce: false, concurrency: 1, retries: 3, retry_pause: 1.second)
      engine = Gori::Discover::Engine.new("http://127.0.0.1:#{origin.port}/", [] of String,
        Gori::Discover::Sender.new(verify: false), cfg, scope)
      errors = [] of String
      started = Time.instant
      engine.run { |ev| errors << ev.message if ev.is_a?(Gori::Discover::ErrorEvent) }
      errors.size.should eq(1)
      errors[0].should contain("$NOT_SET is not set")
      (Time.instant - started).should be < 1.second
      scope.taken.should eq(0)
      origin.connections.should eq(0)
    end
  end
end

describe "each Authorize identity's own signer" do
  {"HTTP/1.1", "HTTP/2"}.each do |version|
    it "signs each trial with that identity's key and never the active slot's, over #{version}" do
      # The active slot has a signer of its own, which must reach no trial.
      with_origin(Slot.new("active", signer: aws_signer("access=AWS_KEY secret=AWS_SECRET region=eu-west-1 service=s3"))) do |origin, store|
        target = authorize_run(origin, store, [
          Slot.new("admin", baseline: true, signer: aws_signer),
          Slot.new("low", signer: aws_signer("access=AWS_KEY2 secret=AWS_SECRET2")),
          Slot.new("captured"),
          Slot.new("same", signer: aws_signer),
        ], version)
        origin.verdicts.should eq([OK_FIRST, OK_SECOND, "unknown access key"])
        # `same` signs as the baseline does, so it compares nothing and is not sent.
        target.trials.map(&.verdict.no_effect?).should eq([false, false, false, true])
        target.trials[0, 3].map(&.request).should eq(origin.seen.map(&.head)) unless version == "HTTP/2"
        String.new(target.trials[1].request).should contain("Credential=AKIDSECOND")
      end
    end
  end

  it "reports an identity it cannot sign as refused by gori, not as access denied" do
    with_origin do |origin, store|
      target = authorize_run(origin, store, [Slot.new("admin", baseline: true, signer: aws_signer), Slot.new("low", signer: unset_signer)])
      origin.verdicts.should eq([OK_FIRST])
      target.trials[1].verdict.error?.should be_true
      target.blocked.should eq(1)
      target.blocked_reason.not_nil!.should contain("$NOT_SET is not set")
    end
  end

  it "takes a signer in an explicit identity list, and refuses one it cannot read" do
    Gori::Authorize.explicit_json_error(%([{"name":"a","signer":"aws-sigv4 access=A secret=B"}])).should be_nil
    Gori::Authorize.explicit_json_error(%([{"name":"a","signer":"aws-sigv4 access=A"}])).not_nil!.should contain("needs secret=")
    Gori::Authorize.explicit_json_error(%([{"name":"a","signer":{}}])).not_nil!.should contain("must be a string")
  end
end

describe "a slot with no signer, and a signer with no overlay" do
  it "hands the same slice through" do
    wire = captured(1).to_slice
    with_active_slot(Slot.new("plain", signer: nil)) do
      Gori::Env.sign_slot(wire, "http", "h", 80, binary: false).as(Bytes).to_unsafe.should eq(wire.to_unsafe)
      sender(1, http2: false).slot_overlay?.should be_true
    end
    # The intercept forward applies the overlay and never signs: `it` was signed by the client.
    with_active_slot(Slot.new("aws", signer: aws_signer)) do
      Gori::Env.overlay_slot(wire).to_unsafe.should eq(wire.to_unsafe)
    end
  end
end

# A send can wait for the project budget's rate, and a signature is dated (#2298). The second
# key appears only during that wait, so a signature made before it would have been refused.
describe "a signature under the project rate" do
  it "is made after the wait, for an Authorize identity and for a miner hook" do
    posix_only!("the hook is a shell script")
    hook = File.tempname("gori-sig-hook", ".sh")
    File.write(hook, "#!/bin/sh\ncat\n", perm: 0o755)
    late = aws_signer("access=AWS_KEY secret=LATE region=us-east-1 service=execute-api")
    begin
      with_origin(Slot.new("late", signer: late)) do |origin, store|
        store.set_settings([{Gori::Settings::PROJECT_OUTBOUND_MAX_RPS_KEY, "4"}] of {String, String?})
        ob = Gori::Outbound.interactive(Gori::Scope.load(store))
        vars = Gori::Settings.project_env_vars
        hooked = Gori::Miner::HookBackend.new(sender(origin.port, ob, http2: false, slot_overlay: false), [hook], 5.seconds)
        {
          -> { authorize_run(origin, store, [Slot.new("admin", baseline: true, signer: aws_signer), Slot.new("late", signer: late)], outbound: ob); nil },
          -> { sender(origin.port, ob, http2: false, slot_overlay: false).send(captured(origin.port).to_slice); hooked.send(captured(origin.port).to_slice, nil); nil },
        }.each do |run|
          Gori::Settings.project_env_vars = vars
          before = origin.seen.size
          spawn do
            until origin.seen.size > before
              sleep 5.milliseconds
            end
            sleep 80.milliseconds
            Gori::Settings.project_env_vars = vars + [{"LATE", SigV4Origin::KEYS["AKIDEXAMPLE"]}]
          end
          run.call
          origin.seen.size.should eq(before + 2)
          origin.verdicts.last.should eq(OK_FIRST)
        end
      end
    ensure
      File.delete?(hook)
    end
  end
end
