require "./spec_helper"

# HTTP/3 is one flag (`http3`) on every tool's `PlanOptions`, and it means the same thing to
# all five builders (#825): the plan reports HTTP/3, HTTP/2 stays off underneath it, and a
# target that cannot have HTTP/3 is refused at build time with the engine's own sentence —
# before a sweep has sent anything. This file asserts that across the tools at once; each
# tool's own behavior over HTTP/3 lives in its engine specs.

private alias R = Gori::Repeater
private alias F = Gori::Fuzz
private alias M = Gori::Miner
private alias Q = Gori::Sequencer
private alias D = Gori::Discover

private REQUEST = "GET /a?q=1 HTTP/1.1\r\nHost: t.test\r\nCookie: sid=abc\r\n\r\n"

private def repeater_options(target : String, http2 : Bool = false, http3 : Bool = true) : R::PlanOptions
  R::PlanOptions.new([REQUEST.to_slice], target: target, http2: http2, http3: http3)
end

private def fuzz_options(target : String, http3 : Bool = true) : F::PlanOptions
  F::PlanOptions.new("GET /a?q=§1§ HTTP/1.1\r\nHost: t.test\r\n\r\n", target: target,
    sources: [F::InlineList.new(["a", "b"]).as(F::PayloadSource)], http3: http3)
end

private def miner_options(target : String, http3 : Bool = true) : M::PlanOptions
  M::PlanOptions.new(REQUEST, target: target, http3: http3)
end

private def sequencer_options(target : String, http3 : Bool = true) : Q::PlanOptions
  config = Q::Config.new(mode: Q::Mode::LiveReplay, token_loc: Q::TokenLoc.cookie("sid"), goal: 5)
  Q::PlanOptions.new(REQUEST.to_slice, target: target, config: config, http3: http3)
end

# A `Store::FlowDetail` the way a proxy capture stores one.
private def flow_detail(head : String, version : String) : Gori::Store::FlowDetail
  row = Gori::Store::FlowRow.new(
    id: 1_i64, created_at: 0_i64, scheme: "https", method: "GET", host: "t.test", port: 443,
    target: "/a", status: 200, size: 0_i64, state: Gori::Store::FlowState::Complete)
  Gori::Store::FlowDetail.new(row, version, head.to_slice, nil, nil, nil)
end

# The `{http2, http3}` pair of the sender an active Probe check of a flow captured as `version`
# is built with. Both Probe loops build it through `Active.sender`; the live one used to pass
# no `http3:` and sent an HTTP/3 capture's field-framed crafts as HTTP/1.1 text.
private def probe_sender_transport(version : String) : {Bool, Bool}
  sender = Gori::Probe::Active.sender(flow_detail("GET /a #{version}\r\nHost: t.test\r\n\r\n", version),
    ungated_outbound, true, 1.second, nil, Gori::Probe::Active::Wire.new)
  {sender.http2?, sender.http3?}
ensure
  sender.try(&.close)
end

private def discover_options(target : String, http3 : Bool = true) : D::PlanOptions
  D::PlanOptions.new(target, http3: http3)
end

{% if flag?(:without_http3) %}
  # A binary without QUIC keeps the flag on every surface and answers it with the reason.
  describe "HTTP/3 across the Plan.build seam, in a build without it" do
    it "refuses every plan that asks for HTTP/3, naming the build flag" do
      why = Gori::Proxy::Quic.unavailable_reason.not_nil!
      why.should contain("-Dwithout_http3")
      expect_raises(R::PlanError, why) { R::Plan.build(repeater_options("https://t.test"), ungated_outbound) }
      expect_raises(F::PlanError, why) { F::Plan.build(fuzz_options("https://t.test"), ungated_outbound) }
      expect_raises(M::PlanError, why) { M::Plan.build(miner_options("https://t.test"), ungated_outbound) }
      expect_raises(Q::PlanError, why) { Q::Plan.build(sequencer_options("https://t.test"), ungated_outbound) }
      expect_raises(D::PlanError, why) { D::Plan.build(discover_options("https://t.test/"), ungated_outbound) }
    end

    it "builds the same plans without the flag" do
      R::Plan.build(repeater_options("https://t.test", http3: false), ungated_outbound).http3?.should be_false
      F::Plan.build(fuzz_options("https://t.test", http3: false), ungated_outbound).http3?.should be_false
    end

    it "sends an automated replay of an HTTP/3 capture over HTTP/2" do
      R::H3Engine.replay_transport("HTTP/3", "https", "t.test", 443).should eq({true, false})
    end

    it "builds an active check's sender for an HTTP/3 capture on HTTP/2" do
      probe_sender_transport("HTTP/3").should eq({true, false})
    end
  end
{% else %}
  describe "HTTP/3 across the Plan.build seam" do
    describe "an https target" do
      it "builds a Repeater plan that reports HTTP/3 and is field-framed" do
        plan = R::Plan.build(repeater_options("https://t.test"), ungated_outbound)
        plan.http3?.should be_true
        plan.field_framed?.should be_true
        plan.http_version.should eq("HTTP/3")
        plan.sender.http3?.should be_true
        plan.sender.http2?.should be_false
      end

      it "lets http3 win when both flags are set, on every tool" do
        plan = R::Plan.build(repeater_options("https://t.test", http2: true), ungated_outbound)
        plan.http_version.should eq("HTTP/3")
        plan.sender.http2?.should be_false

        fuzz = F::Plan.build(F::PlanOptions.new("GET /§1§ HTTP/1.1\r\nHost: t.test\r\n\r\n",
          target: "https://t.test", sources: [F::InlineList.new(["a"]).as(F::PayloadSource)],
          http2: true, http3: true), ungated_outbound)
        fuzz.http3?.should be_true
        fuzz.engine.@backend.http3?.should be_true
        fuzz.engine.@backend.http2?.should be_false
      end

      it "builds Fuzzer, Miner, Sequencer and Discover plans on HTTP/3" do
        F::Plan.build(fuzz_options("https://t.test"), ungated_outbound).http3?.should be_true
        M::Plan.build(miner_options("https://t.test"), ungated_outbound).http3?.should be_true
        Q::Plan.build(sequencer_options("https://t.test"), ungated_outbound).http3?.should be_true
        D::Plan.build(discover_options("https://t.test/"), ungated_outbound).seed.should eq("https://t.test/")
      end

      it "reports plain HTTP/2 and HTTP/1.1 plans as before" do
        h2 = R::Plan.build(repeater_options("https://t.test", http2: true, http3: false), ungated_outbound)
        h2.http3?.should be_false
        h2.field_framed?.should be_true
        h2.http_version.should eq("HTTP/2")
        h1 = R::Plan.build(repeater_options("https://t.test", http3: false), ungated_outbound)
        h1.field_framed?.should be_false
        h1.http_version.should be_nil
      end
    end

    # QUIC's handshake is TLS 1.3, so there is no cleartext HTTP/3 to fall back to.
    describe "an http:// target" do
      it "is refused by every builder with the engine's sentence" do
        why = R::H3Engine.scheme_refusal("http").not_nil!
        why.should contain("HTTP/3 needs https")

        ex = expect_raises(R::PlanError) { R::Plan.build(repeater_options("http://t.test"), ungated_outbound) }
        ex.reason.should eq(R::PlanError::Reason::UnsupportedScheme)
        ex.message.should eq(why)
        ex.http3_refusal.should eq(why)

        fuzz = expect_raises(F::PlanError) { F::Plan.build(fuzz_options("http://t.test"), ungated_outbound) }
        fuzz.reason.should eq(F::PlanError::Reason::BadTarget)
        fuzz.http3_refusal.should eq(why)

        miner = expect_raises(M::PlanError) { M::Plan.build(miner_options("http://t.test"), ungated_outbound) }
        miner.reason.should eq(M::PlanError::Reason::BadTarget)
        miner.http3_refusal.should eq(why)

        sequencer = expect_raises(Q::PlanError) { Q::Plan.build(sequencer_options("http://t.test"), ungated_outbound) }
        sequencer.reason.should eq(Q::PlanError::Reason::BadTarget)
        sequencer.http3_refusal.should eq(why)

        discover = expect_raises(D::PlanError) { D::Plan.build(discover_options("http://t.test/"), ungated_outbound) }
        discover.reason.should eq(D::PlanError::Reason::BadTarget)
        discover.http3_refusal.should eq(why)
      end

      it "is still a valid target for the same plans without HTTP/3" do
        R::Plan.build(repeater_options("http://t.test", http3: false), ungated_outbound).scheme.should eq("http")
        F::Plan.build(fuzz_options("http://t.test", http3: false), ungated_outbound).http3?.should be_false
        D::Plan.build(discover_options("http://t.test/", http3: false), ungated_outbound).seed.should eq("http://t.test/")
      end
    end

    # A refusal for any other cause keeps the wording its surface gives that cause.
    it "does not read an ordinary plan error as an HTTP/3 refusal" do
      ex = expect_raises(R::PlanError) do
        R::Plan.build(repeater_options("ftp://t.test", http3: false), ungated_outbound)
      end
      ex.reason.should eq(R::PlanError::Reason::UnsupportedScheme)
      ex.http3_refusal.should be_nil

      bad = expect_raises(D::PlanError) { D::Plan.build(discover_options("http://", http3: false), ungated_outbound) }
      bad.http3_refusal.should be_nil
    end

    describe "an automated replay of a captured flow" do
      it "keeps an HTTP/3 capture on HTTP/3 when the origin is reached directly" do
        R::H3Engine.replay_transport("HTTP/3", "https", "t.test", 443).should eq({false, true})
      end

      it "keeps HTTP/2 and HTTP/1.1 captures where they were" do
        R::H3Engine.replay_transport("HTTP/2", "https", "t.test", 443).should eq({true, false})
        R::H3Engine.replay_transport("HTTP/1.1", "https", "t.test", 443).should eq({false, false})
      end

      it "builds an active check's sender on that transport" do
        probe_sender_transport("HTTP/3").should eq({false, true})
        probe_sender_transport("HTTP/2").should eq({true, false})
        probe_sender_transport("HTTP/1.1").should eq({false, false})
      end

      # QUIC cannot ride a CONNECT or SOCKS5 proxy. An Authorize run or an active check that
      # replays an HTTP/3 capture through one goes out as HTTP/2 rather than not at all.
      it "falls back to HTTP/2 when the host is routed through an upstream proxy" do
        before = Gori::Settings.upstream_proxy
        Gori::Settings.upstream_proxy = "http://127.0.0.1:9"
        begin
          R::H3Engine.replay_transport("HTTP/3", "https", "t.test", 443).should eq({true, false})
        ensure
          Gori::Settings.upstream_proxy = before
        end
      end
    end

    describe "seeding from a captured flow" do
      it "starts a session from an HTTP/3 flow on HTTP/3, and from an HTTP/2 flow on HTTP/2" do
        h3 = R::FlowRequest.build(flow_detail("GET /a HTTP/3\r\nHost: t.test\r\naccept: */*\r\n\r\n", "HTTP/3"))
        h3.http3.should be_true
        h3.http2.should be_false
        h2 = R::FlowRequest.build(flow_detail("GET /a HTTP/2\r\nHost: t.test\r\n\r\n", "HTTP/2"))
        h2.http3.should be_false
        h2.http2.should be_true
      end

      it "rewrites the request line's version token for the transport a tab moves to" do
        line = "GET /a HTTP/1.1"
        R::FlowRequest.retarget_version_line(line, false, true).should eq("GET /a HTTP/3")
        R::FlowRequest.retarget_version_line("GET /a HTTP/3", true, false).should eq("GET /a HTTP/2")
        R::FlowRequest.retarget_version_line("GET /a HTTP/3", false, false).should eq("GET /a HTTP/1.1")
      end
    end
  end
{% end %}
