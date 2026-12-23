require "../spec_helper"
require "../support/fake_host"
require "../support/tui_contract"

include Gori::Tui

# Bytes the target or a client wrote, handed from one tab to another. A Repeater tab that opened
# them as the operator's own draft ran a `§…¦exec:…§` the target had written and filled a
# `$ENV.NAME` it had spelled, so provenance has to cross with the text.
private EXEC_BODY = "POST /p HTTP/1.1\r\nHost: h.test\r\nContent-Length: 28\r\n\r\na=§x¦exec:echo owned§&b=1"

private def namespaced(&)
  prev = Gori::Settings.env_vars
  with_env_syntax(Gori::Env::Syntax::Namespaced) do
    Gori::Settings.env_vars = [{"SECRET", "s3cr3t"}, {"TOKEN", "t0k"}]
    Gori::Env.bump_highlight_rev
    yield
  end
ensure
  Gori::Settings.env_vars = prev if prev
  Gori::Env.bump_highlight_rev
end

private class HandoverLayer < Gori::Env::Layer
  def declared : Array(String)
    ["SESS"]
  end

  def values : Hash(String, String)
    {"SESS" => "live"}
  end

  def rev : UInt64
    1_u64
  end
end

private def bound(&)
  prev = Gori::Env.layer
  Gori::Env.layer = HandoverLayer.new
  yield
ensure
  Gori::Env.layer = prev
end

private def sent(view : RepeaterView) : String
  String.new(view.request_bytes)
end

describe "captured bytes handed to a Repeater tab" do
  it "sends a captured marker and a captured name as text, and fills a name the operator adds" do
    namespaced do
      TuiContract.with_session("captured-handover") do |session|
        ctl = RepeaterController.new(FakeHost.new(session))
        text = "GET /p?a=$ENV.SECRET HTTP/1.1\r\nHost: h.test\r\nX-M: §x¦exec:echo owned§\r\n\r\n"
        ctl.repeater_from_request("http://h.test", text, false, nil, captured: text)
        v = ctl.current_view.not_nil!
        v.evidence?.should be_true
        v.markers_active?.should be_false
        sent(v).should eq(text)

        ctl.repeater_from_request("http://h.test", text.sub("X-M", "X-T: $ENV.TOKEN\r\nX-M"), false, nil, captured: text)
        out = sent(ctl.current_view.not_nil!)
        out.should contain("X-T: t0k\r\n")
        out.should contain("/p?a=$ENV.SECRET ")
      end
    end
  end

  it "keeps the source flow, so a reopened row reads as a capture" do
    TuiContract.with_session("captured-handover-flow") do |session|
      id = session.store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "http", host: "h.test", port: 80, method: "POST", target: "/p",
        http_version: "HTTP/1.1", head: EXEC_BODY.split("\r\n\r\n")[0].to_slice + "\r\n\r\n".to_slice,
        body: EXEC_BODY.split("\r\n\r\n", 2)[1].to_slice, source: Gori::FlowSource::Kind::Proxy))
      ctl = RepeaterController.new(FakeHost.new(session))
      ctl.repeater_from_request("http://h.test", EXEC_BODY, false, nil, captured: EXEC_BODY, flow_id: id)
      reopened = RepeaterController.new(FakeHost.new(session)).current_view.not_nil!
      reopened.evidence?.should be_true
      reopened.markers_active?.should be_false
    end
  end

  it "stays a capture when another process edits the row" do
    TuiContract.with_session("captured-handover-peer") do |session|
      ctl = RepeaterController.new(FakeHost.new(session))
      ctl.repeater_from_request("http://h.test", EXEC_BODY, false, nil, captured: EXEC_BODY)
      id = ctl.current_session_db_id.not_nil!
      edited = EXEC_BODY.sub("/p ", "/p2 ")
      session.store.update_repeater(id, "http://h.test", edited.to_slice, false, true)
      ctl.reconcile
      v = ctl.current_view.not_nil!
      v.request_text.should eq(edited)
      v.evidence?.should be_true
      v.markers_active?.should be_false
    end
  end

  # With no flow behind the row, what the tab was opened with is the only record of which names
  # are captured: the row's text holds the operator's beside them.
  it "keeps a name and a marker the operator typed live across that edit" do
    namespaced do
      TuiContract.with_session("captured-handover-peer-typed") do |session|
        ctl = RepeaterController.new(FakeHost.new(session))
        text = "GET /p?a=$ENV.SECRET HTTP/1.1\r\nHost: h.test\r\n\r\n"
        ctl.repeater_from_request("http://h.test", text, false, nil, captured: text)
        id = ctl.current_session_db_id.not_nil!
        typed = text.sub("/p?", "/p2?").sub("\r\n\r\n", "\r\nX-T: $ENV.TOKEN\r\n\r\n")
        session.store.update_repeater(id, "http://h.test", typed.to_slice, false, true)
        ctl.reconcile
        sent(ctl.current_view.not_nil!).should eq(
          "GET /p2?a=$ENV.SECRET HTTP/1.1\r\nHost: h.test\r\nX-T: t0k\r\n\r\n")

        fuzz = FuzzerView.new
        fuzz.load_request("http://h.test", text, false, "", captured: text)
        fuzz.apply_peer_session(Gori::Store::FuzzSessionRecord.new(
          id: 1, target: "http://h.test", template: typed, http2: false, sni: nil,
          config: "", flow_id: nil, position: 0, name: nil))
        fuzz.template_text.should eq(typed)
        fuzz.captured_seed.should eq(text)
      end
    end
  end

  it "stays a draft for a request the operator wrote" do
    TuiContract.with_session("captured-handover-draft") do |session|
      ctl = RepeaterController.new(FakeHost.new(session))
      ctl.repeater_from_request("http://h.test", "GET /§x§ HTTP/1.1\r\nHost: h.test\r\n\r\n", false, nil)
      ctl.current_view.not_nil!.evidence?.should be_false
      ctl.current_view.not_nil!.markers_active?.should be_true
    end
  end

  # A payload often comes off the target's own traffic, and it went out as data either way.
  it "names a tool's payload as captured only when a draft would read it as something else" do
    seed = ->(text : String, source : String?, payload : String) { RepeaterController.captured_seed(text, source, payload) }
    namespaced do
      seed.call("GET /admin HTTP/1.1\r\n\r\n", nil, "admin").should be_nil
      seed.call("GET /§x¦exec:id§ HTTP/1.1\r\n\r\n", nil, "§x¦exec:id§").should eq("§x¦exec:id§")
      seed.call("GET /$ENV.SECRET HTTP/1.1\r\n\r\n", nil, "$ENV.SECRET").should eq("$ENV.SECRET")
      seed.call("GET /admin HTTP/1.1\r\n\r\n", "GET /a HTTP/1.1\r\n\r\n", "admin").should eq("GET /a HTTP/1.1\r\n\r\n\nadmin")
    end
  end
end

describe "a captured Repeater tab handed to another tool" do
  held = "GET /a?c=$ENV.SECRET HTTP/1.1\r\nHost: h.test\r\n\r\n"
  typed = "GET /a?c=$ENV.SECRET&t=$ENV.TOKEN HTTP/1.1\r\nHost: h.test\r\n\r\n"
  wire = "GET /a?c=$ENV.SECRET&t=t0k HTTP/1.1\r\nHost: h.test\r\n\r\n"

  it "keeps the captured names literal in the Fuzzer, and in a duplicate of that session" do
    namespaced do
      src = RepeaterView.new
      src.load_held("http://h.test", typed, held, false, true)
      fuzz = FuzzerView.new
      fuzz.load_request(src.target, src.fuzz_seed_text, false, "", captured: src.captured_seed)
      copy = FuzzerView.new
      copy.duplicate_from(fuzz)
      {fuzz, copy}.each do |v|
        v.evidence?.should be_true
        v.captured_seed.should eq(held)
        v.template_text.should eq(typed)
      end

      draft = FuzzerView.new
      draft.load_request("http://h.test", typed, false, "")
      draft.evidence?.should be_false
      draft.captured_seed.should be_nil
    end
  end

  it "escapes the captured names for a tool that reads its seed as a draft" do
    namespaced do
      src = RepeaterView.new
      src.load_held("http://h.test", typed, held, false, true)
      Gori::Env.expand_wire(src.draft_seed_text)
      final = Gori::Env.expand_bindings(Gori::Env.expand_wire(src.draft_seed_text))
      String.new(final).should eq(wire)

      draft = RepeaterView.new
      draft.restore("http://h.test", typed, false, true)
      draft.draft_seed_text.should eq(typed)
    end
  end

  # The send pass takes the escape out of the body and moves Content-Length down for it.
  it "keeps a captured body's Content-Length right through the escape" do
    body = %({"query":"query($id:ID!){u(id:$id){n}}","a":"$BIND.SESS $ENV.SECRET $GEN.UUID"})
    text = "POST /g HTTP/1.1\r\nHost: h.test\r\nX-A: $BIND.SESS\r\nContent-Length: #{body.bytesize}\r\n\r\n#{body}"
    {Gori::Env::Syntax::Bare, Gori::Env::Syntax::Namespaced}.each do |syntax|
      with_env_syntax(syntax) do
        bound do
          src = RepeaterView.new
          src.load_held("http://h.test", text, text, false, true)
          plan = Gori::Miner::Plan.build(Gori::Miner::PlanOptions.new(src.draft_seed_text, target: "http://h.test"), ungated_outbound)
          String.new(Gori::Env.expand_bindings(plan.request)).should eq(text)
        end
      end
    end
  end
end

describe "Gori::Env.escape_names" do
  it "escapes the named tokens only, in either grammar" do
    with_env_syntax(Gori::Env::Syntax::Namespaced) do
      names = Gori::Env.literal_keys("$ENV.A")
      Gori::Env.escape_names("$ENV.A/$ENV.B/$ENV.A", names).should eq("$$ENV.A/$ENV.B/$$ENV.A")
      Gori::Env.escape_names("no names", names).should eq("no names")
      Gori::Env.escape_names("$ENV.A", Set(String).new).should eq("$ENV.A")
    end
    with_env_syntax(Gori::Env::Syntax::Bare) do
      Gori::Env.escape_names("$A/$B", Gori::Env.literal_keys("$A")).should eq("$$A/$B")
    end
  end

  it "moves Content-Length for the escapes the send pass takes out of the body, and only those" do
    with_env_syntax(Gori::Env::Syntax::Namespaced) do
      text = "POST / HTTP/1.1\r\nX: $BIND.A\r\nContent-Length: 15\r\n\r\n$BIND.A,$ENV.B."
      Gori::Env.escape_names(text, Gori::Env.literal_keys(text)).should eq(
        "POST / HTTP/1.1\r\nX: $$BIND.A\r\nContent-Length: 16\r\n\r\n$$BIND.A,$$ENV.B.")
    end
  end

  it "keeps bytes that are not UTF-8" do
    with_env_syntax(Gori::Env::Syntax::Namespaced) do
      raw = String.new(Bytes[0xff, 0x24, 0x45, 0x4e, 0x56, 0x2e, 0x41, 0xfe]) # \xff$ENV.A\xfe
      Gori::Env.escape_names(raw, Set{"ENV.A"}).to_slice.should eq(
        Bytes[0xff, 0x24, 0x24, 0x45, 0x4e, 0x56, 0x2e, 0x41, 0xfe])
    end
  end
end
