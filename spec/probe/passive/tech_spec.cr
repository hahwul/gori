require "../../spec_helper"
require "../../support/probe_harness"

# --- file-local harness (mirrors spec/probe_spec.cr's private with_store/capture_flow) ---

private def capture_flow(store, *, status = 200, content_type : String? = "text/html",
                         resp_headers = "", body : String = "OK",
                         version : String = "HTTP/1.1") : Gori::Store::FlowDetail
  head = "GET / #{version}\r\nHost: acme.test\r\n\r\n"
  req = Gori::Store::CapturedRequest.new(
    created_at: 1_000_i64, scheme: "https", host: "acme.test", port: 443,
    method: "GET", target: "/", http_version: version, head: head.to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy)
  id = store.insert_flow(req)
  rhead = String.build do |io|
    io << "HTTP/1.1 " << status << " OK\r\n"
    io << "Content-Type: " << content_type << "\r\n" if content_type
    io << resp_headers
    io << "\r\n"
  end
  store.update_response(Gori::Store::CapturedResponse.new(
    flow_id: id, status: status, head: rhead.to_slice,
    body: body.to_slice, reason: "OK", content_type: content_type, duration_us: 1_i64))
  store.get_flow(id).not_nil!
end

describe Gori::Probe::Passive::Tech do
  describe "Alt-Svc h3 evidence (Gori::AltSvc.h3_evidence)" do
    it "extracts evidence for standard h3" do
      ev = Gori::AltSvc.h3_evidence(%(h3=":443"; ma=2592000))
      ev.should eq(%(h3=":443"; ma=2592000))
    end

    it "extracts evidence for draft version h3-29" do
      ev = Gori::AltSvc.h3_evidence(%(h3-29=":443"; ma=3600, h3-27=":443"))
      ev.should eq(%(h3-29=":443"; ma=3600))
    end

    it "extracts evidence for draft version h3-Q050" do
      ev = Gori::AltSvc.h3_evidence(%(h3-Q050=":443"))
      ev.should eq(%(h3-Q050=":443"))
    end

    it "finds h3 when preceded by other protocols" do
      ev = Gori::AltSvc.h3_evidence(%(h2=":443"; ma=86400, h3=":443"; ma=86400))
      ev.should eq(%(h3=":443"; ma=86400))
    end

    it "returns nil for clear directive" do
      Gori::AltSvc.h3_evidence("clear").should be_nil
    end

    it "returns nil for h2 only" do
      Gori::AltSvc.h3_evidence(%(h2=":443"; ma=86400)).should be_nil
    end

    it "returns nil for unrelated tokens" do
      Gori::AltSvc.h3_evidence(%(fooh3=":443")).should be_nil
      Gori::AltSvc.h3_evidence(%(h32=":443")).should be_nil
    end
  end

  describe "passive analysis for Alt-Svc HTTP/3" do
    it "flags Alt-Svc advertising h3" do
      with_store do |store|
        flow = capture_flow(store, resp_headers: %(Alt-Svc: h3=":443"; ma=2592000\r\n))
        dets = Gori::Probe::Passive.analyze(flow)
        h3 = dets.find { |d| d.code == "tech_http3" }
        h3.should_not be_nil
        det = h3.not_nil!
        det.category.should eq(Gori::Probe::Category::TECH)
        det.severity.should eq(Gori::Store::Severity::Info)
        det.title.should eq("HTTP/3 advertised via Alt-Svc")
        det.evidence.should eq(%(h3=":443"; ma=2592000))
      end
    end

    it "flags Alt-Svc advertising h3-29" do
      with_store do |store|
        flow = capture_flow(store, resp_headers: %(alt-svc: h3-29=":443"; ma=3600\r\n))
        dets = Gori::Probe::Passive.analyze(flow)
        h3 = dets.find { |d| d.code == "tech_http3" }
        h3.should_not be_nil
        h3.not_nil!.evidence.should eq(%(h3-29=":443"; ma=3600))
      end
    end

    it "does not flag Alt-Svc with only h2 or clear" do
      with_store do |store|
        flow1 = capture_flow(store, resp_headers: %(Alt-Svc: h2=":443"\r\n))
        Gori::Probe::Passive.analyze(flow1).map(&.code).should_not contain("tech_http3")

        flow2 = capture_flow(store, resp_headers: %(Alt-Svc: clear\r\n))
        Gori::Probe::Passive.analyze(flow2).map(&.code).should_not contain("tech_http3")
      end
    end

    # #825: a flow gori itself carried over HTTP/3 is the same technology and a different
    # fact. Its client did not leave the proxy, so nothing about it says "may bypass".
    it "says HTTP/3, not an advertisement, for a flow that was HTTP/3 through gori" do
      with_store do |store|
        flow = capture_flow(store, version: "HTTP/3", resp_headers: %(alt-svc: h3=":443"; ma=86400\r\n))
        dets = Gori::Probe::Passive.analyze(flow).select { |d| d.code == "tech_http3" }
        dets.size.should eq(1)
        dets.first.title.should eq("HTTP/3")
        dets.first.evidence.should be_nil
        Gori::Probe::Passive.analyze(flow).map(&.code).should_not contain("tech_http2")
      end
    end

    it "does not announce a bypass for a host whose HTTP/3 gori carried" do
      with_store do |store|
        flow = capture_flow(store, version: "HTTP/3", resp_headers: %(alt-svc: h3=":443"\r\n))
        scope = Gori::Scope.load(store)
        feed = Channel(Gori::Store::FlowEvent).new(8)
        analyzer = Gori::Probe::Analyzer.new(store, scope, feed, Gori::Probe::Mode::Passive, true)
        analyzer.start
        feed.send(Gori::Store::FlowEvent.new(flow.row.id, :updated))
        sleep 150.milliseconds
        store.events_after(0_i64, 50).map(&.kind).should_not contain("alt_svc_h3")
        analyzer.stop
      end
    end

    it "maps tech_http3 to HTTP/3 in tech_summary" do
      summary = Gori::Probe.tech_summary([{"tech_http3", %(h3=":443")}])
      summary.should contain("HTTP/3")
    end

    it "logs an event in the events feed on Alt-Svc h3 discovery" do
      with_store do |store|
        flow = capture_flow(store, resp_headers: %(Alt-Svc: h3=":443"; ma=2592000\r\n))
        scope = Gori::Scope.load(store)
        feed = Channel(Gori::Store::FlowEvent).new(8)
        analyzer = Gori::Probe::Analyzer.new(store, scope, feed, Gori::Probe::Mode::Passive, true)
        analyzer.start
        feed.send(Gori::Store::FlowEvent.new(flow.row.id, :updated))
        sleep 150.milliseconds
        events = store.events_after(0_i64, 50)
        h3_event = events.find { |e| e.kind == "alt_svc_h3" }
        h3_event.should_not be_nil
        ev = h3_event.not_nil!
        ev.source.should eq("probe")
        ev.level.should eq("info")
        ev.message.should contain("acme.test advertised HTTP/3")
        analyzer.stop
      end
    end
  end

  it "names every X-Powered-By" do
    with_store do |store|
      flow = capture_flow(store, resp_headers: "X-Powered-By: Express\r\nX-Powered-By: \r\nX-Powered-By: ASP.NET\r\n")
      Gori::Probe::Passive.analyze(flow).select(&.code.==("tech_powered_by")).map(&.evidence).should eq(["Express", "ASP.NET"])
    end
  end

  it "reads jQuery's version off the path a CDN and WordPress give it" do
    with_store do |store|
      {"https://cdnjs.cloudflare.com/ajax/libs/jquery/3.6.0/jquery.min.js" => "3.6.0",
       "https://code.jquery.com/jquery-3.7.1.slim.min.js"                  => "3.7.1",
       "https://cdn.jsdelivr.net/npm/jquery@3.7.1/dist/jquery.min.js"      => "3.7.1",
       "/wp-includes/js/jquery/jquery.min.js?ver=3.7.1"                    => "3.7.1",
       "https://ajax.googleapis.com/ajax/libs/jquery/3.5.1/jquery.min.js"  => "3.5.1",
       "https://cdn.jsdelivr.net/npm/jquery@3.6.4"                         => "3.6.4",
       "/webjars/jquery/3.6.0/dist/jquery.slim.js"                         => "3.6.0",
       # A theme's copy says WordPress's version, or its own.
       "/wp-content/themes/acme/js/jquery.min.js?ver=6.4.2" => nil,
       "/npm/inputmask-jquery@5.0.8/dist/inputmask.js"      => false,
       "/npm/@types/jquery@3.5.16/index.js"                 => false,
       "/npm/tablesorter.jquery@2.31.3/dist/x.js"           => false,
       "/vendor/jquery/1.2.0/jquery.scrollTo.min.js"        => false,
       "/js/jquery.min.js"                                  => nil,
       "/js/jquery-ui-1.13.2.min.js"                        => false}.each do |src, version|
        found = Gori::Probe::Passive.analyze(capture_flow(store, body: %(<script src="#{src}"></script>))).select(&.code.==("tech_jquery"))
        found.map(&.title).should eq(version == false ? [] of String : [version ? "jQuery #{version}" : "jQuery"]), src
      end
    end
  end

  it "does not name GraphQL by a path that has nothing there" do
    with_store do |store|
      named = ->(status : Int32, type : String, body : String) do
        probe_analyze(store, resp_head: "HTTP/1.1 #{status} X\r\nContent-Type: #{type}\r\n\r\n", content_type: type,
          target: "/graphql", status: status, body: body).any?(&.code.==("tech_graphql"))
      end
      named.call(404, "text/html", "<h1>404 Not Found</h1>").should be_false
      named.call(200, "text/html", %(<div id="root"></div>)).should be_false
      named.call(200, "text/html", "<title>GraphiQL</title>").should be_true
      named.call(404, "application/json", %({"errors":[{"message":"x"}]})).should be_true
      named.call(400, "text/html", "GET query missing").should be_true
    end
  end

  it "does not name WordPress by a picture from another host" do
    with_store do |store|
      named = ->(body : String) { probe_analyze_html(store, body).any?(&.code.==("tech_wordpress")) }
      named.call(%(<img src="https://cms.other.test/wp-content/uploads/a.jpg">)).should be_false
      named.call(%(<img src="https://cms.other.test/wp-includes/images/smilies/icon_smile.gif">)).should be_false
      [%(<link href="/wp-content/themes/x/a.css">), %(<img src="https://i0.wp.com/acme.test/wp-content/uploads/a.jpg">),
       %(<link rel="https://api.w.org/" href="https://live.test/wp-json/"><img src="https://live.test/wp-content/a.jpg">),
       %({"src":"https:\\/\\/www.acme.test\\/wp-content/uploads"}), %(<img src="https://o.test/wp-content/a.jpg"><script src=/wp-includes/js/a.js>)]
        .each { |body| named.call(body).should be_true, body }
    end
  end

  it "names GraphQL by its endpoint and its documents, not by a page about it" do
    with_store do |store|
      named = ->(target : String, body : String?) do
        flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n", content_type: "application/json",
          target: target, method: body ? "POST" : "GET", req_headers: "Content-Type: application/json\r\n", req_body: body, body: "{}")
        Gori::Probe::Passive.analyze(flow).any?(&.code.==("tech_graphql"))
      end
      ["/blog/graphql-vs-rest", "/assets/graphql-DkP3a9.js", "/docs/graphql/intro.html"].each { |t| named.call(t, nil).should be_false, t }
      ["/graphql", "/api/graphql/", "/graphql/batch", "/admin/api/2024-01/graphql.json"].each { |t| named.call(t, nil).should be_true, t }
      named.call("/api/search", %({"query":"query planner tuning"})).should be_false
      named.call("/api/search", %({"query":"fragment shader"})).should be_false
      named.call("/api", %({"query":"# me\\nquery Me($id: ID!) { user(id: $id) { id } }"})).should be_true
      named.call("/api", %({"query":"{ me { id } }"})).should be_true
    end
  end
end
