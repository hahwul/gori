require "../spec_helper"
require "../support/probe_harness"
require "../../src/gori/probe/active/insertion_points"
require "../../src/gori/probe/active/reflected_param"
require "../../src/gori/probe/active/ssti"
require "../../src/gori/probe/active/error_based_sqli"
require "../../src/gori/probe/active/backslash_powered"
require "../../src/gori/probe/active/lfi_param_traversal"

private alias IP = Gori::Probe::Active::InsertionPoints
private alias Loc = Gori::Miner::Location

# ── flow helpers (probe_capture_flow comes from spec/support/probe_harness.cr) ──

private def resp(body : String, status : Int32 = 200) : Gori::Repeater::Result
  head = "HTTP/1.1 #{status} X\r\nContent-Type: text/html\r\n\r\n"
  Gori::Repeater::Result.new(head.to_slice, body.empty? ? Bytes.empty : body.to_slice, nil, 1_i64)
end

private def unsafe
  Gori::Probe::Active::Options.new(allow_unsafe: true)
end

private def aggressive
  Gori::Probe::Active::Options.new(allow_unsafe: true, aggressive: true)
end

private def json_flow(store, body : String) : Gori::Store::FlowDetail
  probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/api", method: "POST",
    req_headers: "Content-Type: application/json\r\n", req_body: body)
end

private def json_body(request : Bytes) : String
  String.new(request).partition("\r\n\r\n")[2]
end

describe "Gori::Probe::Active::InsertionPoints" do
  describe ".enumerate" do
    it "enumerates query params in order" do
      with_store do |store|
        d = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?a=1&flag&b=2")
        s = IP.enumerate(d, Gori::Probe::Active::Options::DEFAULT, [Loc::Query]).not_nil!
        s.method.should eq("GET")
        s.path.should eq("/s")
        s.slots.map(&.name).should eq(["a", "b"]) # bare flag skipped
        s.slots.map(&.loc.label).uniq.should eq(["query"])
      end
    end

    it "enumerates nothing for an unsafe method until it is allowed" do
      with_store do |store|
        form = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/p?a=1", method: "POST",
          req_headers: "Content-Type: application/x-www-form-urlencoded\r\n", req_body: "u=bob")
        IP.enumerate(form, Gori::Probe::Active::Options::DEFAULT, [Loc::Query, Loc::Form]).should be_nil
        # The one-entry memo is keyed on the opt-in, so the answer above is not served here.
        IP.enumerate(form, unsafe, [Loc::Query, Loc::Form]).not_nil!.slots.map(&.name).should eq(["a", "u"])
        IP.enumerate(form, Gori::Probe::Active::Options::DEFAULT, [Loc::Query, Loc::Form]).should be_nil
      end
    end

    it "enumerates form + JSON body params on a body-bearing request" do
      with_store do |store|
        form = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/p", method: "POST",
          req_headers: "Content-Type: application/x-www-form-urlencoded\r\n", req_body: "u=bob&pw=x")
        IP.enumerate(form, unsafe, [Loc::Query, Loc::Form, Loc::Json])
          .not_nil!.slots.map { |s| {s.loc.label, s.name} }.should eq([{"form", "u"}, {"form", "pw"}])

        js = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/p", method: "POST",
          req_headers: "Content-Type: application/json\r\n", req_body: %({"id":"42","n":7}))
        IP.enumerate(js, unsafe, [Loc::Query, Loc::Form, Loc::Json])
          .not_nil!.slots.map { |s| {s.loc.label, s.name} }.should eq([{"json", "id"}]) # numbers stand apart
      end
    end

    it "reaches nested and numeric JSON values, the root's own first, one element per array" do
      with_store do |store|
        flow = json_flow(store, %({"f":{"q":"x","n":-1.5},"id":7,"on":true,"z":null,"s":"y","l":[{"k":"1"},{"k":"2"}],"a/b":{"c~d":"v"}}))
        s = IP.enumerate(flow, unsafe, [Loc::Json]).not_nil!
        s.slots.map { |x| {x.name, x.raw_name, x.key, x.nested} }.should eq([
          {"s", "/s", "s", false}, {"f.q", "/f/q", "q", true},
          {"a/b.c~d", "/a~1b/c~0d", "c~d", true}, {"l[0].k", "/l/0/k", "k", true},
        ])
        s.numbers.map { |x| {x.name, x.value} }.should eq([{"id", "7"}, {"f.n", "-1.5"}])
        # Past the cap only the root's own values are read.
        big = json_flow(store, %({"pad":"#{"x" * IP::NESTED_JSON_CAP}","f":{"q":"x"},"id":7}))
        s = IP.enumerate(big, unsafe, [Loc::Json]).not_nil!
        (s.slots + s.numbers).map(&.name).should eq(["pad", "id"])
      end
    end

    it "gives JSON slots to every JSON media type, a large body and a doubled Content-Type" do
      with_store do |store|
        all = [Loc::Query, Loc::Form, Loc::Json]
        ["text/json", "application/x-json", "application/vnd.api+json; charset=utf-8"].each do |type|
          flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/p", method: "POST",
            req_headers: "Content-Type: #{type}\r\n", req_body: %({"q":"x"}))
          IP.enumerate(flow, unsafe, all).not_nil!.slots.map(&.name).should eq(["q"])
        end
        big = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/p", method: "POST",
          req_headers: "Content-Type: application/json\r\n",
          req_body: %({"q":"#{"x" * (Gori::Probe::Active::BODY_CAP + 1)}"}))
        IP.enumerate(big, unsafe, all).not_nil!.slots.map(&.name).should eq(["q"])
        doubled = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/p", method: "POST",
          req_headers: "Content-Type: text/plain\r\nContent-Type: application/json\r\n", req_body: %({"q":"x"}))
        IP.enumerate(doubled, unsafe, all).not_nil!.slots.map(&.name).should eq(["q"])
      end
    end

    it "gives no body slots to a chunked, encoded or truncated body" do
      with_store do |store|
        all = [Loc::Query, Loc::Form, Loc::Json]
        json = "Content-Type: application/json\r\n"
        ["Transfer-Encoding: chunked\r\n", "Content-Encoding: gzip\r\n"].each do |extra|
          flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/p?a=1", method: "POST",
            req_headers: json + extra, req_body: %({"q":"x"}))
          IP.enumerate(flow, unsafe, all).not_nil!.slots.map(&.name).should eq(["a"])
        end
        d = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/p?a=1", method: "POST",
          req_headers: json, req_body: %({"q":"x"}))
        cut = Gori::Store::FlowDetail.new(d.row, d.http_version, d.request_head, d.request_body,
          d.response_head, d.response_body, request_body_truncated: true)
        IP.enumerate(cut, unsafe, all).not_nil!.slots.map(&.name).should eq(["a"])
      end
    end

    it "enumerates headers + cookies only under aggressive, skipping forbidden + request-critical" do
      with_store do |store|
        d = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/", method: "POST",
          req_headers: "User-Agent: curl\r\nAuthorization: Bearer t\r\n" \
                       "Content-Type: application/json\r\nCookie: sid=abc; theme=dark\r\n",
          req_body: %({"x":"y"}))
        locs = [Loc::Query, Loc::Headers, Loc::Cookies]
        IP.enumerate(d, unsafe, locs).not_nil!.slots.should be_empty
        got = IP.enumerate(d, aggressive, locs).not_nil!.slots.map { |s| {s.loc.label, s.name} }
        got.should contain({"headers", "User-Agent"})
        got.should contain({"cookies", "sid"})
        got.should contain({"cookies", "theme"})
        names = got.map { |(_, n)| n.downcase }
        names.should_not contain("host")          # forbidden/framing header excluded
        names.should_not contain("authorization") # request-critical: mutating it breaks the request
        names.should_not contain("content-type")  # request-critical: changes body interpretation
      end
    end

    it "returns nil only for a malformed request line" do
      with_store do |store|
        # A HEAD/no-param flow is NOT nil here (the method gate + cap live in the rule); enumerate
        # nils only on a malformed start line, which capture_flow can't produce, so assert the
        # non-nil, empty-slot shape instead.
        d = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s")
        IP.enumerate(d, Gori::Probe::Active::Options::DEFAULT, [Loc::Query]).not_nil!.slots.should be_empty
      end
    end

    it "answers each flow, location set and aggressiveness on its own, asked in turn" do
      with_store do |store|
        default = Gori::Probe::Active::Options::DEFAULT
        a = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?aa=1", req_headers: "X-One: 1\r\n")
        b = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?bb=1", req_headers: "X-Two: 1\r\n")
        a.request_head.size.should eq(b.request_head.size) # same shape, different bytes
        names = ->(d : Gori::Store::FlowDetail, o : Gori::Probe::Active::Options, l : Array(Loc)) do
          IP.enumerate(d, o, l).not_nil!.slots.map(&.name)
        end
        2.times do
          names.call(a, default, [Loc::Query]).should eq(["aa"])
          names.call(b, default, [Loc::Query]).should eq(["bb"])
          names.call(b, default, [Loc::Query, Loc::Headers]).should eq(["bb"])
          names.call(b, aggressive, [Loc::Query, Loc::Headers]).should eq(["bb", "X-Two"])
          names.call(b, aggressive, [Loc::Query]).should eq(["bb"])
          names.call(a, aggressive, [Loc::Query, Loc::Headers]).should eq(["aa", "X-One"])
        end
      end
    end
  end

  describe ".build" do
    it "REPLACE URL-encodes a query value; empty changes reproduce the request line" do
      with_store do |store|
        d = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?a=1&b=2")
        s = IP.enumerate(d, Gori::Probe::Active::Options::DEFAULT, [Loc::Query]).not_nil!
        base = String.new(IP.build(d, [] of {IP::Slot, IP::Change}))
        base.should contain("/s?a=1&b=2 ")
        req = String.new(IP.build(d, [{s.slots[0], IP::Change.new(replace: "x y")}]))
        req.should contain("/s?a=x%20y&b=2 ") # space_to_plus:false, other param verbatim
      end
    end

    it "RAW suffix is not re-encoded (single-encoded payload survives)" do
      with_store do |store|
        d = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?id=42")
        s = IP.enumerate(d, Gori::Probe::Active::Options::DEFAULT, [Loc::Query]).not_nil!
        String.new(IP.build(d, [{s.slots[0], IP::Change.new(suffix: "%27%22")}]))
          .should contain("id=42%27%22 ")
      end
    end

    it "REPLACE rewrites a header by name (a non-UTF-8 header before it can't desync it)" do
      with_store do |store|
        # A binary/non-UTF-8 header sits BEFORE the injectable one. Name-addressing means build
        # finds User-Agent by matching, not by a positional index the byte-safe walk skipped.
        head = "GET / HTTP/1.1\r\nHost: acme.test\r\nX-Bin: \xff\xfe\r\nUser-Agent: curl\r\n\r\n"
        req = Gori::Store::CapturedRequest.new(created_at: 1_i64, scheme: "https", host: "acme.test",
          port: 443, method: "GET", target: "/", http_version: "HTTP/1.1",
          head: head.to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy)
        id = store.insert_flow(req)
        store.update_response(Gori::Store::CapturedResponse.new(flow_id: id, status: 200,
          head: "HTTP/1.1 200 OK\r\n\r\n".to_slice, body: nil, reason: "OK",
          content_type: "text/html", duration_us: 1_i64))
        d = store.get_flow(id).not_nil!
        s = IP.enumerate(d, aggressive, [Loc::Headers]).not_nil!
        ua = s.slots.find { |x| x.name == "User-Agent" }.not_nil!
        out = String.new(IP.build(d, [{ua, IP::Change.new(replace: "CANARY")}]))
        out.should contain("User-Agent: CANARY\r\n") # the right header was rewritten
      end
    end

    it "rewrites cookie crumbs by name, preserving the `; ` separator" do
      with_store do |store|
        d = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/",
          req_headers: "Cookie: sid=abc; theme=dark\r\n")
        s = IP.enumerate(d, aggressive, [Loc::Cookies]).not_nil!
        theme = s.slots.find { |x| x.name == "theme" }.not_nil!
        String.new(IP.build(d, [{theme, IP::Change.new(replace: "C")}]))
          .should contain("Cookie: sid=abc; theme=C\r\n")
      end
    end

    it "REPLACE re-serializes a JSON string field and resyncs an existing Content-Length" do
      with_store do |store|
        d = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/p", method: "POST",
          req_headers: "Content-Type: application/json\r\nContent-Length: 17\r\n",
          req_body: %({"id":"42","n":7}))
        s = IP.enumerate(d, unsafe, [Loc::Json]).not_nil!
        req = String.new(IP.build(d, [{s.slots[0], IP::Change.new(replace: "CANARY")}]))
        req.should contain(%("id":"CANARY"))
        req.should contain(%("n":7))                 # untouched field carried through
        req.should contain("Content-Length: 21\r\n") # 17 → 21, resynced to the new body
      end
    end

    # #1183's shape at the probe seam: `JSON.parse` + `to_json` folded the duplicate, re-spelled
    # the number and the escape, and a number past Int64 hid every JSON slot outright.
    it "splices JSON changes into the captured body, duplicates and spellings intact (#1183)" do
      with_store do |store|
        body = %({"id":"4\\u0032", "id":"x","n":1.0e2,"big":18446744073709551615})
        d = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/p", method: "POST",
          req_headers: "Content-Type: application/json\r\n", req_body: body)
        s = IP.enumerate(d, unsafe, [Loc::Json]).not_nil!
        s.slots.map { |x| {x.name, x.value} }.should eq([{"id", "x"}]) # last occurrence, as before
        rep = String.new(IP.build(d, [{s.slots[0], IP::Change.new(replace: "C")}]))
        rep.should end_with(%({"id":"C", "id":"C","n":1.0e2,"big":18446744073709551615}))
        raw = String.new(IP.build(d, [{s.slots[0], IP::Change.new(suffix: "%27%22")}]))
        raw.should end_with(%({"id":"4\\u0032'\\"", "id":"x'\\"","n":1.0e2,"big":18446744073709551615}))
        String.new(IP.build(d, IP::NO_CHANGES)).should end_with(body)
      end
    end

    it "splices nested and numeric values where they stand, every other byte kept" do
      with_store do |store|
        body = %({ "f" : {"q":"x", "n":1.0e2}, "id":7 ,"l":[3,4]})
        d = json_flow(store, body)
        s = IP.enumerate(d, unsafe, [Loc::Json]).not_nil!
        q = s.slots[0]
        id, n, l = s.numbers
        build = ->(changes : Array({IP::Slot, IP::Change})) { String.new(IP.build(d, changes)).partition("\r\n\r\n")[2] }
        build.call([{q, IP::Change.new(replace: "C")}, {id, IP::Change.new(suffix: "%27")}, {l, IP::Change.new(wrap: {"[", "]"})}])
          .should eq(%({ "f" : {"q":"C", "n":1.0e2}, "id":"7'" ,"l":[[3],4]}))
        build.call([{n, IP::Change.new(prefix: "%5C")}]).should eq(%({ "f" : {"q":"x", "n":"\\\\1.0e2"}, "id":7 ,"l":[3,4]}))
        build.call([{id, IP::Change.new(prefix: "")}]).should eq(body) # nothing added, still a number
      end
    end
  end

  describe "multipart bodies" do
    form = "--B1\r\nContent-Disposition: form-data; name=\"title\"\r\n\r\nHi\r\n" \
           "--B1\r\nContent-Disposition: form-data; name=\"pic\"; filename=\"a.png\"\r\nContent-Type: image/png\r\n\r\n\xFF\xD8name=\"x\"\r\n" \
           "--B1\r\ncontent-disposition: form-data; name=\"id\"\r\n\r\n\r\n--B1--\r\n"
    flow = ->(store : Gori::Store, body : String) do
      probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/up", method: "POST",
        req_headers: "Content-Type: multipart/form-data; boundary=B1\r\n", req_body: body)
    end

    it "gives a slot to each field, never to a file, and splices a value in place" do
      with_store do |store|
        d = flow.call(store, form)
        s = IP.enumerate(d, unsafe, IP::DEFAULT_LOCATIONS).not_nil!
        s.slots.map { |x| {x.loc.label, x.name, x.value, x.index} }.should eq([{"multipart", "title", "Hi", 0}, {"multipart", "id", "", 2}])
        json_body(IP.build(d, [{s.slots[0], IP::Change.new(suffix: "%27%22")}, {s.slots[1], IP::Change.new(replace: "a b")}]))
          .should eq(form.sub("Hi", "Hi'\"").sub("name=\"id\"\r\n\r\n", "name=\"id\"\r\n\r\na b"))
        json_body(IP.build(d, IP::NO_CHANGES)).should eq(form)
      end
    end

    it "reads nothing past a part it cannot frame" do
      with_store do |store|
        IP.enumerate(flow.call(store, form.gsub("\r\n", "\n")), unsafe, IP::DEFAULT_LOCATIONS).not_nil!.slots.should be_empty
        IP.enumerate(flow.call(store, form.rchop("--B1--\r\n")), unsafe, IP::DEFAULT_LOCATIONS).not_nil!.slots.map(&.name).should eq(["title"])
      end
    end

    it "sends an operator under the field's own name" do
      with_store do |store|
        d = flow.call(store, form)
        plan = Gori::Probe::Active::NosqlOperatorInjection.new.plan(d, unsafe).not_nil!
        plan.followups.map { |r| json_body(r) }.find!(&.includes?("[$ne]")).should eq(form.sub("name=\"title\"", "name=\"title[$ne]\""))
      end
    end
  end

  describe ".application_slots" do
    it "leaves out what a GraphQL or JSON-RPC envelope is read by" do
      with_store do |store|
        [{ %({"operationName":"U","query":"# c\\nquery U($id: ID!) { u(id: $id) { id } }","variables":{"id":"3"},"extensions":{"p":{"h":"x"}}}), ["variables.id"] },
         { %([{"query":"{ me { id } }","variables":{"a":"1"}}]), ["[0].variables.a"] },
         { %({"jsonrpc":"2.0","method":"user.get","params":{"name":"bob"},"id":1}), ["params.name"] },
         { %({"query":"red shoes","method":"fast","id":1}), ["query", "method", "id"] },
        ].each do |body, names|
          s = IP.enumerate(json_flow(store, body), unsafe, [Loc::Json]).not_nil!
          IP.application_slots(s.slots + s.numbers).map(&.name).should eq(names)
        end
      end
    end
  end
end

# ── widened-coverage integration: the differential rules now reach form / JSON body params ──

describe "insertion-point coverage (body params)" do
  it "error-based SQLi fires on a JSON body param (under allow_unsafe)" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/api", method: "POST",
        req_headers: "Content-Type: application/json\r\n", req_body: %({"id":"42"}))
      rule = Gori::Probe::Active::ErrorBasedSqli.new
      plan = rule.plan(detail, unsafe).not_nil!
      plan.params.map { |p| {p.location, p.name} }.should eq([{"json", "id"}])
      String.new(plan.followups[0]).should contain(%("id":"42'\\"")) # value + '"  (JSON-escaped)
      dets = rule.detections_all(plan,
        [%({"ok":true}), "You have an error in your SQL syntax; check the manual"].map { |body| resp(body) } * 2, detail)
      dets.size.should eq(1)
      dets.first.code.should eq("sqli_error_based")
      dets.first.severity.should eq(Gori::Store::Severity::High)
    end
  end

  it "error-based SQLi fires on a form body param (under allow_unsafe)" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/login", method: "POST",
        req_headers: "Content-Type: application/x-www-form-urlencoded\r\n", req_body: "user=bob")
      rule = Gori::Probe::Active::ErrorBasedSqli.new
      plan = rule.plan(detail, unsafe).not_nil!
      plan.params.map { |p| {p.location, p.name} }.should eq([{"form", "user"}])
      String.new(plan.followups[0]).should contain("user=bob%27%22")
      dets = rule.detections_all(plan,
        ["ok", "Unclosed quotation mark after the character string"].map { |body| resp(body) } * 2, detail)
      dets.size.should eq(1)
    end
  end

  it "SSTI reaches a JSON body param (under allow_unsafe)" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/render", method: "POST",
        req_headers: "Content-Type: application/json\r\n", req_body: %({"tpl":"hi"}))
      rule = Gori::Probe::Active::Ssti.new
      plan = rule.plan(detail, unsafe).not_nil!
      plan.params.map { |p| {p.location, p.name} }.should eq([{"json", "tpl"}])
      c = plan.params.first.canary
      # The closing canary, read off the wire: it is not the opening one.
      e = String.new(plan.request)[/gq[0-9a-f]{8}(?="\})/]
      dets = rule.detections_all(plan, [resp("x#{c}49#{e}y"), resp("x#{c}56#{e}y")], detail)
      dets.size.should eq(1)
      dets.first.code.should eq("ssti")
    end
  end

  it "sends a JSON number as a string to a rule that asks one parameter at a time" do
    with_store do |store|
      detail = json_flow(store, %({"note":"x","id":3,"f":{"n":9}}))
      plan = Gori::Probe::Active::ErrorBasedSqli.new.plan(detail, unsafe).not_nil!
      plan.params.map(&.name).should eq(["note", "id", "f.n"])
      plan.followups[1..2].map { |r| json_body(r) }
        .should eq([%({"note":"x","id":"3'\\"","f":{"n":9}}), %({"note":"x","id":3,"f":{"n":"9'\\""}})])
      nosql = Gori::Probe::Active::NosqlOperatorInjection.new.plan(json_flow(store, %({"f":{"n":9}})), unsafe).not_nil!
      nosql.followups.map { |r| json_body(r) }.find!(&.includes?("\\u0024ne")).should eq(%({"f":{"n":{"\\u0024ne":9}}}))
    end
  end

  it "gives the cap to the application's parameters before paging and cache busters" do
    with_store do |store|
      flow = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/u?utm_source=a&page=1&limit=10&sort=name&q=x&id=3&tag=a&shop=b")
      plan = Gori::Probe::Active::ErrorBasedSqli.new.plan(flow, Gori::Probe::Active::Options::DEFAULT).not_nil!
      plan.params.map(&.name).should eq(["sort", "q", "id", "tag", "shop", "page"])
    end
  end

  it "asks the nested JSON values in a second request, numbers untouched" do
    with_store do |store|
      detail = json_flow(store, %({"q":"x","id":3,"f":{"sort":"asc"}}))
      flat = json_flow(store, %({"q":"x","id":3}))
      {Gori::Probe::Active::ReflectedParam.new => 3, Gori::Probe::Active::CrlfInjection.new => 2,
       Gori::Probe::Active::Ssti.new => 8, Gori::Probe::Active::CmdInjection.new => 4}.each do |rule, sent|
        plan = rule.plan(detail, unsafe).not_nil!
        plan.dedup_key.should eq(rule.dedup_key(detail, unsafe))
        bodies = [plan.request, *plan.followups].map { |r| json_body(r) }
        bodies.size.should eq(sent)
        bodies.each(&.should contain(%("id":3)))
        first, second = bodies[0], bodies[1]
        first.should contain(%("f":{"sort":"asc"}))
        second.should start_with(%({"q":"x",))
        second.should_not contain(%("sort":"asc"))
        # The last one of `reflected_param` is made up from the answers.
        rule.plan(flat, unsafe).not_nil!.followups.size.should eq(sent == 3 ? 1 : sent // 2 - 1)
      end
    end
  end

  it "reports a nested reflection with the request that showed it" do
    with_store do |store|
      rule = Gori::Probe::Active::ReflectedParam.new
      detail = json_flow(store, %({"q":"x","user":{"name":"bob"}}))
      plan = rule.plan(detail, unsafe).not_nil!
      echo = ->(i : Int32) { resp("<p>#{Gori::Probe::Active::ReflectedParam.probe_value(plan.params[i].canary)}</p>") }
      dets = rule.detections_all(plan, [resp("no"), echo.call(1)], detail)
      dets.map(&.evidence).should eq([%(user.name (json, "'<> survived))])
      dets.map(&.leg).should eq([1])
      # The first of two equal findings stands.
      rule.detections_all(plan, [echo.call(0), echo.call(1)], detail).map(&.leg).should eq([0])
    end
  end

  it "confirms a nested template and shell evaluation across both products" do
    with_store do |store|
      detail = json_flow(store, %({"q":"x","user":{"name":"bob"}}))
      ssti = Gori::Probe::Active::Ssti.new
      plan = ssti.plan(detail, unsafe).not_nil!
      c = plan.params[1].canary
      e = json_body(plan.followups[0])[/gq[0-9a-f]{8}(?="\})/]
      a, b, none = resp("#{c}49#{e}"), resp("#{c}56#{e}"), resp("no")
      ssti.stop_after?(plan, [none]).should be_false
      ssti.stop_after?(plan, [none, none]).should be_true
      ssti.stop_after?(plan, [none, a]).should be_false
      ssti.detections_all(plan, [none, a, none, b], detail).map { |d| {d.evidence, d.leg} }.should eq([{"user.name", 1}])
      ssti.detections_all(plan, [none, a, none, none], detail).should be_empty
      ssti.detections_all(plan, [none, a], detail).should be_empty

      cmd = Gori::Probe::Active::CmdInjection.new
      plan = cmd.plan(detail, unsafe).not_nil!
      c = plan.params[1].canary
      a, b = resp("#{c}u#{plan.params.last.name}#{c}u"), resp("#{c}u#{plan.params.last.canary}#{c}u")
      cmd.stop_after?(plan, [none]).should be_false
      cmd.stop_after?(plan, [none, none]).should be_true
      cmd.detections_all(plan, [none, a, none, b], detail).map { |d| {d.evidence, d.leg} }.should eq([{"user.name", 1}])
      cmd.detections_all(plan, [none, a, none, a], detail).should be_empty
    end
  end

  it "reflected-param does NOT mutate header/cookie in its single batched probe (deferred)" do
    # Header/cookie injection needs a per-slot multi-probe model (mutating Authorization/Cookie in
    # the one batched request would break every other param's reflection). Until that lands, the
    # value-injection rules stay on the body surfaces even under aggressive.
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/?q=1",
        req_headers: "User-Agent: curl\r\nCookie: sid=abc\r\n")
      rule = Gori::Probe::Active::ReflectedParam.new
      plan = rule.plan(detail, aggressive).not_nil!
      plan.params.map(&.location).uniq.should eq(["query"])
    end
  end

  describe "a JSON document that nothing calls one" do
    it "is read in a body of any type, and a form that only looks like one is still a form" do
      with_store do |store|
        body = %({"q":"x","n":5,"user":{"name":"bob"}})
        ["", "Content-Type: text/plain;charset=UTF-8\r\n", "Content-Type: application/x-www-form-urlencoded\r\n"].each do |type|
          d = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/a", method: "POST", req_headers: type, req_body: body)
          s = IP.enumerate(d, unsafe, IP::DEFAULT_LOCATIONS).not_nil!
          s.slots.map { |x| {x.loc.label, x.name} }.should eq([{"json", "q"}, {"json", "user.name"}])
          s.numbers.map(&.name).should eq(["n"])
          json_body(IP.build(d, [{s.slots[1], IP::Change.new(suffix: "%27")}])).should eq(%({"q":"x","n":5,"user":{"name":"bob'"}}))
        end
        form = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/a", method: "POST",
          req_headers: "Content-Type: application/x-www-form-urlencoded\r\n", req_body: "[a]=1&b=2")
        IP.enumerate(form, unsafe, IP::DEFAULT_LOCATIONS).not_nil!.slots.map(&.name).should eq(["[a]", "b"])
      end
    end

    it "is one surface whatever the length of its lists" do
      with_store do |store|
        keys = [%(["a"]), %(["a","b","c"]), %([{"k":"a"}])].map do |tags|
          d = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/s?tags=#{URI.encode_www_form(tags)}")
          Gori::Probe::Active::ErrorBasedSqli.new.dedup_key(d).not_nil!
        end
        keys[1].should eq(keys[0])
        keys[2].should_not eq(keys[0])
      end
    end

    it "is read out of a query or form parameter, which goes back as one value" do
      with_store do |store|
        input = URI.encode_www_form(%({"0":{"json":{"q":"a b","page":2}}}))
        target = "/trpc/search?batch=1&input=#{input}&sort=%5B%22id%22%2C%22ASC%22%5D&ids=%5B1%2C2%5D&x=1"
        d = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: target)
        s = IP.enumerate(d, unsafe, IP::DEFAULT_LOCATIONS).not_nil!
        s.slots.map(&.name).should eq(["batch", "input.0.json.q", "sort[0]", "ids", "x"])
        s.slots.map(&.key).should eq(["batch", "q", "sort", "ids", "x"])
        s.slots.map(&.nested).should eq([false, true, true, false, false])
        s.numbers.map(&.name).should eq(["input.0.json.page", "ids[0]"])

        sent = String.new(IP.build(d, [{s.slots[1], IP::Change.new(suffix: "%27%22")}, {s.slots[4], IP::Change.new(suffix: "%27")}]))
        params = URI::Params.parse(sent.lines.first.split(' ')[1].partition('?')[2])
        params["input"].should eq(%({"0":{"json":{"q":"a b'\\"","page":2}}}))
        params["x"].should eq("1'")
        sent.should contain("&sort=%5B%22id%22%2C%22ASC%22%5D&ids=%5B1%2C2%5D&")
        sent.should_not contain("Content-Length")
        # Untouched, the document keeps every byte of its spelling.
        String.new(IP.build(d, IP::NO_CHANGES)).should start_with("GET #{target} HTTP/1.1")

        form = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: "/a", method: "POST",
          req_headers: "Content-Type: application/x-www-form-urlencoded\r\nContent-Length: 30\r\n", req_body: "filter=%7B%22q%22%3A%22x%22%7D")
        s = IP.enumerate(form, unsafe, IP::DEFAULT_LOCATIONS).not_nil!
        json_body(IP.build(form, [{s.slots[0], IP::Change.new(wrap: { %({"$ne":), "}" })}])).should eq("filter=%7B%22q%22%3A%7B%22%24ne%22%3A%22x%22%7D%7D")
        # Rules that take the query alone see the parameter.
        IP.enumerate(d, unsafe, [Loc::Query]).not_nil!.slots.map(&.name).should eq(["batch", "input", "sort", "ids", "x"])
      end
    end
  end
end
