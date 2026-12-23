# What the tools that SEND leave behind, without sending anything.
#
# Steps, a retest and the smuggling confirm check each run their real engine here, against a
# canned shop in place of the network. The rows are therefore the ones a run writes: the
# comparisons, verdicts and evidence come from gori and not from this file.

class Gori::Store
  # `record_steps_run` compares a run with the moment its steps last changed, and the DOM table
  # stamps rows as they are written. Both go on History's clock instead of on today's.
  def date_demo_steps(scenario_id : Int64, at : Int64) : Nil
    ok = exec_task_ok ->(c : DB::Connection) {
      c.exec("UPDATE steps_scenarios SET created_at = ?, changed_at = ? WHERE id = ?", at, at, scenario_id)
      nil
    }
    raise "could not date the demo scenario" unless ok
  end

  def date_demo_dom(id : Int64, first : Int64, last : Int64) : Nil
    ok = exec_task_ok ->(c : DB::Connection) {
      c.exec("UPDATE dom_events SET first_at = ?, last_at = ? WHERE id = ?", first, last, id)
      nil
    }
    raise "could not date the demo DOM events" unless ok
  end
end

class DemoTools
  API    = "api.demo.test"
  SHOP   = "shop.demo.test"
  LEGACY = "legacy.demo.test"

  # The marker an active check planted in a review, in the shape `Miner::Canary` mints.
  STORED_MARKER = "gq5f1c0a7e"

  CHECKOUT = "Checkout"

  # The storefront's own scripts. The DOM tab's rows point into them by line and column, so
  # `place` reads both from this text.
  SEARCH_JS = <<-JS
    (function () {
      var q = new URLSearchParams(location.search).get("q");
      var box = document.getElementById("results");
      function title(v) {
        box.insertAdjacentHTML("afterbegin", "<h2>Results for " + v + "</h2>");
      }
      if (q) title(q);
      fetch("/api/search/suggest?q=" + encodeURIComponent(q || ""));
      window.addEventListener("message", function (e) {
        if (e.origin.indexOf("demo.test") < 0) return;
        box.innerHTML = e.data.html;
      });
      window.addEventListener("message", function (e) {
        document.body.className = e.data.theme;
      });
      window.addEventListener("message", function (e) {
        if (e.origin !== "https://pay.demo.test") return;
        location.href = "/orders/" + e.data.order;
      });
    })();

    JS
  THEME_JS = <<-JS
    (function () {
      var theme = new URLSearchParams(location.search).get("theme");
      if (theme) document.head.appendChild(document.createElement("script")).src = theme;
      if (window.name) setTimeout(window.name, 0);
      fetch("/api/cart").then(function (r) { return r.text(); }).then(function (cart) {
        document.getElementById("cart").innerHTML = cart;
      });
    })();

    JS
  SCRIPTS = {"search.js" => SEARCH_JS, "theme.js" => THEME_JS}

  def initialize(@store : Gori::Store, @jwt : String)
  end

  # One recorded exchange. `head` is a whole request head without its framing headers.
  private def exchange(at : Int64, request : String, status : Int32, reason : String, body : String,
                       *, host : String = API, ctype = "application/json", req_body : String? = nil,
                       dur_us = 24_000_i64, source : Gori::FlowSource::Kind = :proxy,
                       ref : String? = nil, wire : String? = nil) : {Int64, Bytes}
    method, target = request.split(' ')
    head = String.build do |b|
      b << request << " HTTP/1.1\r\nHost: " << host << "\r\nAuthorization: Bearer " << @jwt << "\r\n"
      b << "Content-Type: application/json\r\nContent-Length: " << req_body.bytesize << "\r\n" if req_body
      b << "\r\n"
    end
    if wire # sent as it stands
      head, gap, req_body = wire.partition("\r\n\r\n")
      head += gap
    end
    id = @store.insert_flow(Gori::Store::CapturedRequest.new(
      created_at: at, scheme: "https", host: host, port: 443, method: method, target: target,
      http_version: "HTTP/1.1", head: head.to_slice, body: req_body.try(&.to_slice),
      source: source, source_surface: source.proxy? ? nil : Gori::FlowSource::Surface::Tui, source_ref: ref))
    resp_head = "HTTP/1.1 #{status} #{reason}\r\nServer: nginx/1.25.3\r\nContent-Type: #{ctype}\r\n" \
                "Content-Length: #{body.bytesize}\r\n\r\n"
    @store.update_response(Gori::Store::CapturedResponse.new(
      flow_id: id, status: status, reason: reason, content_type: ctype, head: resp_head.to_slice,
      body: body.to_slice, ttfb_us: dur_us // 2, duration_us: dur_us))
    {id, resp_head.to_slice}
  end

  # ## Steps

  # A checkout that never asks whether the order was paid for: `confirm` reads the cart only.
  private class CheckoutBackend < Gori::Steps::Backend
    REASONS = {200 => "OK", 201 => "Created", 401 => "Unauthorized", 409 => "Conflict"}

    @pass = 0
    @cart = false
    @charges = 0
    @sent = 0

    def initialize(&@record : Int32, String, String, Int32, String, String, Int64 -> {Int64, Bytes})
    end

    def begin_pass(forget : Set(String)) : Nil
      @pass += 1
      @cart = false
      @charges = 0
    end

    def send(shot : Gori::Steps::Shot, pass : String) : Gori::Steps::Answer
      @sent += 1
      path = URI.parse(shot.step.url).path
      status, body = answer(path, shot.slot)
      took = 31_000_i64 + (@sent * 7 % 11) * 2_300
      ref = "scenario #{CHECKOUT} · #{pass} · step #{shot.step.item.position}"
      flow, head = @record.call(@sent, "#{shot.step.method} #{path}", ref, status, REASONS[status], body, took)
      Gori::Steps::Answer.new(reply: Gori::Steps::Reply.wire(status, head, body.to_slice),
        duration_us: took, bytes: (head.size + body.bytesize).to_i64, flow_id: flow)
    end

    private def answer(path : String, slot : String?) : {Int32, String}
      return {401, %({"error":"sign in to continue"})} if slot == "anonymous"
      if path.ends_with?("/cart")
        @cart = true
        return {201, %({"cart_id":"c-77#{@pass}1","items":1,"total":1999})}
      end
      return {409, %({"error":"the cart is empty"})} unless @cart
      case path.rpartition('/').last
      when "shipping" then {200, %({"shipping":"standard","total":2499})}
      when "payment"
        @charges += 1
        {200, %({"payment":"captured","amount":2499,"charges":#{@charges}})}
      else
        {200, %({"order_id":"A-2#{@pass.to_s.rjust(3, '0')}","status":"confirmed","paid":#{@charges > 0},"total":2499})}
      end
    end
  end

  STEPS = [
    {"add to cart", "POST", "cart", %({"product_id":42,"qty":1})},
    {"shipping", "PUT", "shipping", %({"method":"standard"})},
    {"payment", "POST", "payment", %({"card_token":"tok_demo","amount":2499})},
    {"confirm", "POST", "confirm", %({"accept_terms":true})},
  ]

  # The checkout scenario with a finished run, from `at` on. `position` is the first free place
  # in the Repeater strip, where its four sessions go.
  def steps(position : Int32, at : Int64) : Gori::Store::StepsScenario
    sessions = STEPS.map_with_index do |(name, method, path, body), i|
      request = "#{method} /v1/checkout/#{path} HTTP/1.1\r\nHost: #{API}\r\nAuthorization: Bearer #{@jwt}\r\n" \
                "Content-Type: application/json\r\nContent-Length: #{body.bytesize}\r\n\r\n#{body}"
      id = @store.insert_repeater("https://#{API}", request.to_slice, false, true, nil, position + i)
      @store.set_repeater_name(id, name)
      @store.set_repeater_tags(id, "checkout")
      id
    end
    scenario = create_scenario(CHECKOUT, sessions, at)
    pay, confirm = @store.steps_items(scenario.id).last(2).map(&.id)
    @store.add_steps_variants(scenario.id, [
      {"", [Gori::Steps::Edit.skip(pay)]},
      {"", [Gori::Steps::Edit.repeat(pay, 2)]},
      {"", [Gori::Steps::Edit.move(confirm, 1)]},
      {"", [Gori::Steps::Edit.send_as(confirm, "anonymous")]},
    ])
    run_checkout(scenario, at + 1_000_000)
    scenario
  end

  # A scenario nobody has run, over sessions the project already has.
  def unrun_scenario(name : String, sessions : Array(Int64), at : Int64) : Gori::Store::StepsScenario
    scenario = create_scenario(name, sessions, at)
    items = @store.steps_items(scenario.id)
    @store.add_steps_variants(scenario.id, [
      {"", [Gori::Steps::Edit.skip(items.first.id)]},
      {"stale token, other user", [Gori::Steps::Edit.skip(items.first.id), Gori::Steps::Edit.send_as(items.last.id, "customer")]},
    ])
    scenario
  end

  private def create_scenario(name : String, sessions : Array(Int64), at : Int64) : Gori::Store::StepsScenario
    id = @store.create_steps_scenario(name, sessions)
    @store.date_demo_steps(id, at)
    @store.get_steps_scenario(id) || raise "could not write the demo scenario #{name}"
  end

  private def run_checkout(scenario : Gori::Store::StepsScenario, at : Int64) : Nil
    bodies = STEPS.to_h { |(_, _, path, body)| {path, body} }
    backend = CheckoutBackend.new do |n, request, ref, status, reason, body, took|
      exchange(at + n * 180_000, request, status, reason, body, dur_us: took,
        req_body: bodies[request.rpartition('/').last], source: :steps, ref: ref)
    end
    plan = Gori::Steps::Plan.build(@store, scenario, ["anonymous"])
    report = Gori::Steps::Engine.new(plan, backend, gap: Time::Span.zero).run
    cells = report.cells.map { |c| Gori::Steps.row(c, report.unsteady) }
    run = Gori::Store::StepsRun.new(0_i64, scenario.id, at, at + (report.requests + 1) * 180_000,
      "tui", report.requests, report.note)
    raise "could not write the demo Steps run" if @store.record_steps_run(run, cells) == 0
  end

  # File "confirm without payment" the way `⇧F` does: an issue with the answer as evidence and a
  # retest that repeats the variant.
  def file_unpaid_order(scenario : Gori::Store::StepsScenario) : Int64
    grid = Gori::Steps::Grid.load(@store, scenario, ["anonymous"])
    unpaid = grid.plan.passes.first.id
    filed = Gori::Steps::Finding.file(@store, grid, unpaid, grid.plan.steps.last.id,
      title: "An order is confirmed without a payment", severity: Gori::Store::Severity::High)
    raise "could not file the demo Steps finding: #{filed}" if filed.is_a?(String)
    filed.issue
  end

  # ## Retest

  # The IDOR check's four sends. `up: false` is the run whose login step never connected.
  private class RetestBackend < Gori::Retest::Backend
    def initialize(@up : Bool, &@record : Gori::Retest::Planned, Int32, String -> Int64)
    end

    def send(p : Gori::Retest::Planned) : Gori::Retest::Observation
      unless @up
        return Gori::Retest::Observation.new(error: "connect: connection refused (auth.demo.test:443)", duration_us: 3_100_i64)
      end
      body = p.role.setup? ? %({"access_token":"demo","expires_in":3600}) : %({"id":2,"name":"Bob","email":"bob@demo.test","role":"admin"})
      Gori::Retest::Observation.new(status: 200, body: body.to_slice, duration_us: 29_000_i64,
        bytes: body.bytesize.to_i64, flow_id: @record.call(p, 200, body))
    end
  end

  # Two runs of `issue`'s retest: one that could not log in, and one that shows the flaw is
  # still there.
  def retest_runs(issue : Int64, first : Int64, second : Int64) : Nil
    planned = Gori::Retest.plan(@store, issue)
    retest(issue, planned, first, Gori::FlowSource::Surface::Cli, RetestBackend.new(false) { 0_i64 })
    retest(issue, planned, second, Gori::FlowSource::Surface::Tui, RetestBackend.new(true) do |p, status, body|
      url = URI.parse(p.url)
      n = p.step.position
      sent = @store.get_repeater_full(p.step.ref_id) || raise "no Repeater session for demo retest step #{n}"
      exchange(second + n * 200_000, "#{p.method} #{url.path}", status, "OK", body, host: url.host || API,
        source: :retest, ref: "issue ##{issue} step #{n}", wire: String.new(sent.request)).first
    end)
  end

  private def retest(issue, planned, at : Int64, surface : Gori::FlowSource::Surface, backend) : Nil
    results = Gori::Retest::Engine.new(backend).run(planned)
    _, status = @store.record_retest_run(issue, at, at + 1_200_000, Gori::Retest.verdict(results),
      Gori::Retest.tally(results), results, surface: surface.token)
    raise "could not write the demo retest run: #{status}" unless status.ok?
  end

  # ## DOM

  # What two hooked pages reported: writes to sinks, and how `message` listeners check a sender.
  def dom(first : Int64, last : Int64) : Int32
    home = "https://#{SHOP}/"
    search = "https://#{SHOP}/search?q=widgets"
    payload = %(<img src=x onerror=alert(document.domain)>)
    @store.record_dom_events(SHOP, [
      write("innerHTML", "", "<ul class=\"cart\"><li>Blue Widget × 2</li></ul>", home, "\t#{place(".innerHTML = cart", "theme.js")}", 14_i64),
      write("setTimeout", "window.name", "refresh('spring-sale')", home, "\t#{place("setTimeout(", "theme.js")}", 2_i64),
      write("script.src", "query:theme", "/themes/spring.js", "#{home}?theme=/themes/spring.js", "\t#{place(".src = theme", "theme.js")}", 1_i64),
      write("innerHTML", "message", "<p>Free shipping today</p>", search, "\t#{place("box.innerHTML")}", 5_i64),
      write("insertAdjacentHTML", "query:q", "<h2>Results for widgets</h2>", search,
        "title\t#{place("box.insertAdjacentHTML")}\n\t#{place("title(q)")}", 3_i64),
      write("innerHTML", "hash", payload, "#{home}##{URI.encode_path_segment(payload)}", "\thttps://cdn.demo.test/assets/app.min.js:3:31", 2_i64),
      listener(1, "https://ads.partner.example", %({"theme":"spring"}), search, 9_i64),
      listener(2, "https://pay.demo.test", %({"order":"A-1042"}), search, 1_i64),
      listener(0, "https://widget.demo.test", %({"html":"<p>Free shipping today</p>"}), search, 5_i64),
    ])
    rows = [Gori::Dom::Kind::Sink, Gori::Dom::Kind::Listener].flat_map { |kind| @store.dom_events(kind) }
    rows.sort_by(&.id).each_with_index { |row, i| @store.date_demo_dom(row.id, first + i * 20_000_000, last + i * 20_000_000) }
    rows.size
  end

  private def write(name : String, source : String, value : String, page_url : String, stack : String, hits : Int64) : Gori::Dom::Entry
    dom_entry(:sink, name, source, value, page_url, stack, "", "", hits)
  end

  # `handler` counts the listeners of `SEARCH_JS`. What it does with the origin is read from its
  # own source, as a real report's is.
  private def listener(handler : Int32, origin : String, message : String, page_url : String, hits : Int64) : Gori::Dom::Entry
    code = SEARCH_JS.scan(/addEventListener\("message", (function \(e\) \{.*?\n  \})\)/m)[handler][1]
    dom_entry(:listener, Gori::Dom::OriginCheck.classify(code), "", code, page_url, "\t#{place(code)}", origin, message, hits)
  end

  private def dom_entry(kind : Gori::Dom::Kind, name, source, value : String, page_url : String, stack : String,
                        origin, message, hits) : Gori::Dom::Entry
    frame = Gori::Dom::Stack.frames(stack).first
    page = page_url.partition('#')[0].partition('?')[0]
    Gori::Dom::Entry.new(kind, page, page_url, name, source, frame.location, value, value.size.to_i64, stack, origin, message, hits)
  end

  # Where `code` sits in one of `SCRIPTS`, as a stack frame names it.
  private def place(code : String, script : String = "search.js") : String
    before = SCRIPTS[script].partition(code)[0]
    "https://#{SHOP}/assets/#{script}:#{before.count('\n') + 1}:#{before.size - (before.rindex('\n') || -1)}"
  end

  # ## Second-order reflection

  # A review whose author field an active check filled with its marker, and the product page
  # that later renders it. The passive scan joins the two through the planted-marker ledger.
  def stored_marker(at : Int64) : Nil
    review = %({"author":"alice","rating":5,"text":"Sturdy, and the blue is lovely."})
    planted, _ = exchange(at, "POST /v1/products/42/reviews", 201, "Created", %({"id":311,"status":"published"}), req_body: review)
    page = "<!doctype html>\n<html><head><title>Blue Widget</title></head>\n<body><h1>Blue Widget</h1>" \
           "<section id=reviews><p><b>alice</b> Sturdy, and the blue is lovely.</p>" \
           "<p><b>#{STORED_MARKER}</b> Sturdy, and the blue is lovely.</p></section></body></html>\n"
    exchange(at + 40_000_000, "GET /products/42", 200, "OK", page, host: SHOP, ctype: "text/html; charset=utf-8")
    @store.insert_probe_planted([{STORED_MARKER, "json", "author"}], "reflected_param", API, planted)
  end

  # ## Request smuggling

  # A front end that shares its back-end connections: the request hidden in an attack answers
  # whichever request comes next.
  private class SharedBackend < Gori::Fuzz::Backend
    getter origin : Gori::Fuzz::Origin
    @hidden = false

    def initialize(@origin)
    end

    def send(bytes : Bytes) : Gori::Repeater::Result
      request = String.new(bytes)
      hides = request.includes?(Gori::SmugglingConfirm::CANARY_MARK)
      if request.starts_with?("POST")
        @hidden = hides
        return answer("200 OK", "ok\n")
      end
      return answer("200 OK", "<h1>Legacy portal</h1>\n") unless hides || @hidden
      @hidden = false
      answer("404 Not Found", "<h1>Not Found</h1>\n")
    end

    private def answer(status : String, body : String) : Gori::Repeater::Result
      head = "HTTP/1.1 #{status}\r\nServer: gunicorn\r\nContent-Type: text/html\r\nContent-Length: #{body.bytesize}\r\n\r\n".to_slice
      Gori::Repeater::Result.new(head, body.to_slice, Gori::Proxy::Codec::Http1.parse_response_head(head), 18_000_i64)
    end
  end

  # Two leads from the timing check: one taken through Confirm smuggling…, which files the pair
  # that proves it, and one still waiting for that.
  def smuggling(confirmed_flow : Int64, lead_flow : Int64) : Nil
    lead("request_smuggling_clte", LEGACY, "CL.TE", confirmed_flow)
    lead("request_smuggling_cl0", API, "CL.0", lead_flow)
    issue = @store.probe_issues.find { |i| i.code == "request_smuggling_clte" && i.host == LEGACY } || raise "no demo smuggling finding"
    target = Gori::SmugglingConfirm.target_for(@store, issue)
    raise "could not confirm the demo smuggling finding: #{target}" if target.is_a?(String)
    backend = SharedBackend.new(target.origin)
    report = Gori::SmugglingConfirm.check(target, backend, backend) || raise "the demo smuggling check was stopped"
    raise "the demo smuggling check was #{report.verdict}: #{report.note}" unless report.verdict.confirmed?
    Gori::SmugglingConfirm.save(@store, issue, report) || raise "could not save the demo smuggling verdict"
  end

  private def lead(code : String, host : String, technique : String, flow : Int64) : Nil
    url = @store.get_flow(flow).try(&.row.url) || raise "no flow for the demo #{technique} lead"
    @store.upsert_probe_issue(Gori::Probe::Detection.new(code, "active", host, url,
      "Possible HTTP request smuggling (#{technique})", Gori::Store::Severity::High,
      evidence: "#{technique}: the conflicting request changed what came next, and its control did not", flow_id: flow))
  end

  # ## gRPC server reflection

  # `demo.Greeter` and `demo.Prices` as a server's reflection service describes them, so their
  # calls show field names. `demo.Admin` and `demo.Legacy` stay without a schema.
  def grpc_schema(at : Int64) : Nil
    file = proto(
      {1, "demo.proto"}, {2, "demo"},
      {4, message("HelloRequest", {"name", 9})},
      {4, message("HelloReply", {"message", 9}, {"cart_items", 5})},
      {4, message("WatchRequest", {"store", 9}, {"limit", 5})},
      {4, message("Price", {"sku", 9}, {"cents", 5})},
      {6, proto({1, "Greeter"}, {2, proto({1, "SayHello"}, {2, ".demo.HelloRequest"}, {3, ".demo.HelloReply"})})},
      {6, proto({1, "Prices"}, {2, proto({1, "Watch"}, {2, ".demo.WatchRequest"}, {3, ".demo.Price"}, {6, 1})})},
      {12, "proto3"})
    set = Gori::Protobuf::Reflection.descriptor_set([file])
    schema = Gori::Protobuf::Schema.parse(set)
    raise "the demo descriptor does not parse: #{schema}" if schema.is_a?(String)
    ok = @store.put_grpc_reflection("https://#{API}:443", "grpc.reflection.v1.ServerReflection", 2, 1, set, at)
    raise "could not write the demo gRPC schema" unless ok
  end

  private def message(name : String, *fields : {String, Int32}) : Bytes
    parts = [{1, name.as(String | Bytes | Int32)}]
    fields.each_with_index { |(field, type), i| parts << {2, proto({1, field}, {3, i + 1}, {4, 1}, {5, type}).as(String | Bytes | Int32)} }
    proto(parts)
  end

  private def proto(*parts : {Int32, String | Bytes | Int32}) : Bytes
    proto(parts.to_a.map { |(n, v)| {n, v.as(String | Bytes | Int32)} })
  end

  # Protobuf fields: a number as a varint, anything else with its length in front.
  private def proto(parts : Array({Int32, String | Bytes | Int32})) : Bytes
    io = IO::Memory.new
    parts.each do |(number, value)|
      varint(io, (number << 3) | (value.is_a?(Int32) ? 0 : 2))
      case value
      in Int32  then varint(io, value)
      in String then varint(io, value.bytesize); io << value
      in Bytes  then varint(io, value.size); io.write(value)
      end
    end
    io.to_slice
  end

  private def varint(io : IO, value : Int32) : Nil
    while value >= 0x80
      io.write_byte(((value & 0x7f) | 0x80).to_u8)
      value >>= 7
    end
    io.write_byte(value.to_u8)
  end
end
