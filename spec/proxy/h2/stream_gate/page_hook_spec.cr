require "../../../spec_helper"
require "../../../support/h2_flow_rig"
require "../../../support/dom_reports"

# The DOM hooks over HTTP/2: a real client and origin on either side of `H2::Relay`, both keeping
# flow control honestly.

private alias Peer = H2FlowRig::Peer
private alias Rig = H2FlowRig::Rig

private PAGE = "<!doctype html><html><head><title>t</title></head><body>#{"x" * 40_000}</body></html>"

private def navigate(path : String = "/p") : Array({String, String})
  [{":method", "GET"}, {":scheme", "https"}, {":authority", "127.0.0.1"}, {":path", path},
   {"sec-fetch-dest", "document"}, {"accept-encoding", "gzip"}, {"if-none-match", "\"e\""}]
end

private def html(extra = [] of {String, String}) : Array({String, String})
  [{":status", "200"}, {"content-type", "text/html; charset=utf-8"},
   {"content-security-policy", "script-src 'nonce-a'"}] + extra
end

private def field(fields : Array({String, String}), name : String) : String?
  fields.find { |(n, _)| n == name }.try(&.[1])
end

private def with_hooks(on = true, &)
  with_store do |store|
    scope = Gori::Scope.load(store)
    scope.add("include", "host", "127.0.0.1")
    hooks = Gori::Dom::Hooks.new(scope, store)
    hooks.enable if on
    rules = Gori::Rules.load(store)
    rules.page_hook = hooks
    yield rules, Gori::Interceptor.new(scope), hooks, store
  end
end

private def response(rig : Rig) : Gori::Store::CapturedResponse
  100.times { break unless rig.sink.responses.empty?; sleep 5.milliseconds }
  rig.sink.responses.first
end

private def settled(sender : Peer, receiver : Peer) : Nil
  50.times { break if sender.send_conn == receiver.recv_conn; sleep 10.milliseconds }
  sender.send_conn.should eq(receiver.recv_conn)
end

describe "H2::StreamGate DOM hooks" do
  it "serves the page with the script and records the origin's own" do
    with_hooks do |rules, ic, hooks|
      rig = Rig.new(rules, ic) { |_, _| {html([{"content-length", PAGE.size.to_s}]), PAGE.to_slice, nil} }
      begin
        rig.client.send(1_u32, navigate, Bytes.empty)
        rig.client.wait_done(1_u32).should be_true
        asked = rig.wait_origin.heads[1_u32]
        field(asked, "accept-encoding").should eq("identity")
        field(asked, "if-none-match").should be_nil

        head = rig.client.heads[1_u32]
        body = rig.client.body_of(1_u32)
        body.should contain(hooks.script.tag)
        field(head, "content-length").should eq(body.bytesize.to_s)
        field(head, "content-security-policy").not_nil!.should contain(hooks.script.csp_hash)
        field(head, "cache-control").should eq("no-store")

        kept = response(rig)
        String.new(kept.body.not_nil!).should eq(PAGE)
        String.new(kept.head).should_not contain(hooks.script.csp_hash)
        String.new(kept.head).should contain("content-length: #{PAGE.size}")
        kept.state.complete?.should be_true
        kept.advisory.not_nil!.should contain("DOM hooks were on")

        (rig.client.errors + rig.origin.errors).should be_empty
        settled(rig.origin, rig.client)
      ensure
        rig.close
      end
    end
  end

  it "hooks a page that declares no length and ends with trailers, in small windows" do
    with_hooks do |rules, ic, hooks|
      rig = Rig.new(rules, ic, client_window: 9_000_i64) { |_, _| {html, PAGE.to_slice, [{"x-sum", "1"}]} }
      begin
        rig.client.send(1_u32, navigate, Bytes.empty)
        rig.client.wait_done(1_u32).should be_true
        rig.client.body_of(1_u32).should contain(hooks.script.tag)
        field(rig.client.trailers[1_u32], "x-sum").should eq("1")
        String.new(response(rig).body.not_nil!).should eq(PAGE)
        rig.client.errors.should be_empty
        settled(rig.wait_origin, rig.client)
      ensure
        rig.close
      end
    end
  end

  it "leaves a response that is not a page alone" do
    with_hooks do |rules, ic, _|
      json = [{":status", "200"}, {"content-type", "application/json"}]
      rig = Rig.new(rules, ic) { |_, _| {json, "{}".to_slice, nil} }
      begin
        rig.client.send(1_u32, navigate, Bytes.empty)
        rig.client.wait_done(1_u32).should be_true
        rig.client.body_of(1_u32).should eq("{}")
        response(rig).advisory.should be_nil
      ensure
        rig.close
      end
    end
  end

  it "answers a report itself and keeps it from the origin and the record" do
    with_hooks do |rules, ic, hooks, store|
      rig = Rig.new(rules, ic) { |_, _| {[{":status", "200"}], "ok".to_slice, nil} }
      begin
        report = %({"e":[{"k":"innerHTML","f":"hash","v":"<b>","z":3,"s":"","u":"https://127.0.0.1/p#<b>","n":1}],"l":[]})
        post = [{":method", "POST"}, {":scheme", "https"}, {":authority", "127.0.0.1"}, {":path", hooks.script.path}]
        rig.client.send(1_u32, post, report.to_slice)
        rig.client.wait_done(1_u32).should be_true
        field(rig.client.heads[1_u32], ":status").should eq("204")
        rig.client.send(3_u32, navigate, Bytes.empty)
        rig.client.wait_done(3_u32).should be_true

        rig.wait_origin.heads.keys.should eq([3_u32])
        rig.sink.requests.map(&.target).should eq(["/p"])
        await_reports(hooks, 1)
        store.dom_event_count(Gori::Dom::Kind::Sink).should eq(1)
        rig.client.errors.should be_empty
        settled(rig.client, rig.origin)
      ensure
        rig.close
      end
    end
  end

  it "takes a report larger than the stream window on a connection with no body path" do
    with_hooks(on: false) do |rules, ic, hooks|
      rig = Rig.new(rules, ic) { |_, _| {[{":status", "200"}], "ok".to_slice, nil} }
      begin
        post = [{":method", "POST"}, {":scheme", "https"}, {":authority", "127.0.0.1"}, {":path", hooks.script.path}]
        rig.client.send(1_u32, post, ("x" * 100_000).to_slice)
        rig.client.wait_done(1_u32, 3.seconds).should be_true
        field(rig.client.heads[1_u32], ":status").should eq("204")
        settled(rig.client, rig.wait_origin)
      ensure
        rig.close
      end
    end
  end

  it "shows an extract rule the origin's page and not gori's script" do
    with_hooks do |rules, ic, hooks, store|
      bindings = Gori::Bindings.load(store)
      bindings.add("TOKEN", "", Gori::ExtractKind::Regex, "__gori_dom/([0-9a-f]+)").should be_nil
      bindings.add("TITLE", "", Gori::ExtractKind::Regex, "<title>(.)").should be_nil
      rig = Rig.new(rules, ic, extractor: bindings) { |_, _| {html, PAGE.to_slice, nil} }
      begin
        rig.client.send(1_u32, navigate, Bytes.empty)
        rig.client.wait_done(1_u32).should be_true
        rig.client.body_of(1_u32).should contain(hooks.script.tag)
        response(rig)
        bindings.values["TITLE"]?.should eq("t")
        bindings.values["TOKEN"]?.should be_nil
      ensure
        rig.close
      end
    end
  end

  it "retires a connection opened before the hooks were on, without forwarding the page" do
    with_hooks(on: false) do |rules, ic, hooks|
      rig = Rig.new(rules, ic) { |_, _| {html, PAGE.to_slice, nil} }
      begin
        rig.client.send(1_u32, navigate, Bytes.empty)
        rig.client.wait_done(1_u32).should be_true
        rig.client.body_of(1_u32).should eq(PAGE)
        hooks.enable
        rig.client.send(3_u32, navigate("/again"), Bytes.empty)
        200.times { break if rig.client.goaways > 0; sleep 5.milliseconds }
        rig.client.goaways.should eq(1)
        rig.wait_origin.heads.keys.should eq([1_u32])
        rig.sink.requests.map(&.target).should eq(["/p"])
      ensure
        rig.close
      end
    end
  end
end
