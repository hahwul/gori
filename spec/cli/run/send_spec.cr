require "../../spec_helper"

# `gori run send` (#1116) — the argument half. The request it builds is
# `Repeater::UrlRequest`'s (spec/repeater/url_request_spec.cr); what only this surface decides is
# how its flags combine, and every one of these refusals is one a command would otherwise have
# settled by silently dropping something the operator typed.
describe "gori run send (#1116)" do
  describe ".send_url_arg" do
    it "takes --url or one bare URL" do
      Gori::CLI::Run.send_url_arg("https://a.test/x", [] of String).should eq("https://a.test/x")
      Gori::CLI::Run.send_url_arg(nil, ["https://a.test/x"]).should eq("https://a.test/x")
    end

    it "refuses two answers to where, and none" do
      Gori::CLI::Run.send_url_arg("https://a.test", ["https://b.test"]).should be_a(Gori::CLI::Run::SendArgError)
      Gori::CLI::Run.send_url_arg(nil, ["https://a.test", "https://b.test"]).should be_a(Gori::CLI::Run::SendArgError)
      Gori::CLI::Run.send_url_arg(nil, [] of String).should be_a(Gori::CLI::Run::SendArgError)
      Gori::CLI::Run.send_url_arg("", [] of String).should be_a(Gori::CLI::Run::SendArgError)
    end
  end

  describe ".send_source_error" do
    it "lets a built request or one raw source through" do
      Gori::CLI::Run.send_source_error([] of String, method: "POST", headers: ["A: b"], body: "x", body_file: nil).should be_nil
      Gori::CLI::Run.send_source_error(["--request-file"], method: nil, headers: [] of String, body: nil, body_file: nil).should be_nil
    end

    # A raw request IS the method, headers and body; a -H beside it could only be dropped or
    # spliced into bytes the operator said to send as written.
    it "refuses a raw source beside a flag that builds a request, naming both" do
      err = Gori::CLI::Run.send_source_error(["--request-raw"], method: "PUT", headers: ["A: b"], body: nil, body_file: nil)
      err.not_nil!.should contain("--request-raw")
      err.not_nil!.should contain("-X/--method")
      err.not_nil!.should contain("-H/--header")
    end

    it "refuses two raw sources, and two bodies" do
      Gori::CLI::Run.send_source_error(["--request-file", "--request-stdin"], method: nil,
        headers: [] of String, body: nil, body_file: nil).not_nil!.should contain("cannot be combined")
      Gori::CLI::Run.send_source_error([] of String, method: nil, headers: [] of String,
        body: "a", body_file: "f").not_nil!.should contain("--body-file")
    end
  end

  describe ".send_header_pairs" do
    it "splits at the first colon and drops only the value's leading whitespace" do
      pairs = Gori::CLI::Run.send_header_pairs(["Accept: application/json", "X-T:\tv: w ", "Empty:"])
      pairs.should eq([{"Accept", "application/json"}, {"X-T", "v: w "}, {"Empty", ""}])
    end

    it "refuses a line that is not Name: value" do
      Gori::CLI::Run.send_header_pairs(["no colon"]).should be_a(Gori::CLI::Run::SendArgError)
      Gori::CLI::Run.send_header_pairs([": no name"]).should be_a(Gori::CLI::Run::SendArgError)
    end
  end

  # #1383: `-b` is curl's cookie and `-d` curl's body. A value with no `=` is a cookie-jar FILE
  # to curl — and what an old `-b '{"a":1}'` body looks like — so it is refused, not sent.
  describe ".cookie_header_value" do
    it "joins every -b into one Cookie value with curl's own `;`" do
      Gori::CLI::Run.cookie_header_value(["a=1", "b=2"], [] of String).should eq("a=1;b=2")
      Gori::CLI::Run.cookie_header_value([] of String, ["Cookie: x=1"]).should be_nil
    end

    it "refuses a cookie-jar file name, pointing a body at -d" do
      err = Gori::CLI::Run.cookie_header_value(["{\"a\":1}"], [] of String)
      err.should be_a(Gori::CLI::Run::SendArgError)
      err.as(Gori::CLI::Run::SendArgError).message.should contain("-d/--data")
    end

    it "refuses -b beside an explicit -H Cookie, in any case" do
      err = Gori::CLI::Run.cookie_header_value(["a=1"], ["cookie : z=1"])
      err.as(Gori::CLI::Run::SendArgError).message.should contain("both set the Cookie header")
    end
  end

  describe ".send_curl_defaults" do
    it "makes a body a form POST unless -X or -H said otherwise, as curl does" do
      m, h = Gori::CLI::Run.send_curl_defaults(nil, [{"A", "b"}], true)
      m.should eq("POST")
      h.should eq([{"A", "b"}, {"Content-Type", "application/x-www-form-urlencoded"}])
      m, h = Gori::CLI::Run.send_curl_defaults("PUT", [{"content-type", "application/json"}], true)
      m.should eq("PUT")
      h.should eq([{"content-type", "application/json"}])
    end

    it "leaves a bodyless request alone" do
      Gori::CLI::Run.send_curl_defaults(nil, [] of {String, String}, false).should eq({nil, [] of {String, String}})
    end
  end

  it "names -b among the flags a raw request source would ignore" do
    Gori::CLI::Run.send_source_error(["--request-raw"], method: nil, headers: [] of String, body: nil,
      body_file: nil, cookies: ["a=1"]).not_nil!.should contain("-b/--cookie")
  end

  # The review's case: an old `-b 'user=admin&pw=x'` body has an `=`, so the jar refusal lets it
  # through as a Cookie — it is said instead.
  describe ".cookie_as_body_note" do
    it "speaks up for a form-shaped value, or a body method with no body" do
      Gori::CLI::Run.cookie_as_body_note(["user=admin&pw=x"], nil, false).not_nil!.should contain("-d/--data")
      Gori::CLI::Run.cookie_as_body_note(["sid=1"], "post", false).should_not be_nil
    end

    it "stays quiet for an ordinary cookie, or when a body is given" do
      Gori::CLI::Run.cookie_as_body_note(["sid=1"], nil, false).should be_nil
      Gori::CLI::Run.cookie_as_body_note(["sid=1"], "POST", true).should be_nil
      Gori::CLI::Run.cookie_as_body_note([] of String, "POST", false).should be_nil
    end
  end
end

describe "gori run send -d @FILE" do
  it "says a -d naming an existing file is sent as text, and says nothing otherwise" do
    path = File.tempname("gori-send-body", ".txt")
    File.write(path, "a=1")
    begin
      note = Gori::CLI::Run.data_at_file_note(["@#{path}"]).not_nil!
      note.should contain("--body-file #{path}")
      Gori::CLI::Run.data_at_file_note(["@no-such-file-here"]).should be_nil
      Gori::CLI::Run.data_at_file_note(["a=1", "@"]).should be_nil
    ensure
      File.delete(path)
    end
  end
end

# A send the project budget refused never left gori, so the TUI and MCP write it no History
# flow and mint nothing for it. The three `gori run` sends (send, repeater send <id>, repeater
# flow) did both. Their tail calls `exit`, so this pins the wiring in the source, the way
# store_budget_spec pins the SQLite budget.
describe "gori run send — a budget-refused send" do
  it "records no History flow and runs no wire pass" do
    {"send.cr" => 1, "repeater.cr" => 2}.each do |file, n|
      src = File.read(File.join(__DIR__, "..", "..", "..", "src", "gori", "cli", "run", file))
      src.scan(/= plan\.wire_bytes/).size.should eq(0), "#{file}: wire pass not gated on the budget"
      src.scan(/= budget_wire\(plan, budget\)/).size.should eq(n), file
      src.scan(/record_repeater_send_to_history\(plan,/).size.should eq(n), file
      src.scan(/record_history && !budget/).size.should eq(n), "#{file}: a refused send is recorded"
    end
  end
end

# `-L` / `--max-redirs` (curl's letters, DESIGN.md §7 2026-11-29). The chain itself is the
# engine's (spec/repeater/redirect_wire_spec.cr); this surface owns the flags and the JSON keys,
# which it shares with MCP `send_request{follow_redirects}`.
describe "gori run send -L" do
  describe ".send_redirect_limit" do
    it "is off without -L, the default limit with it, and --max-redirs within the cap" do
      Gori::CLI::Run.send_redirect_limit(false, nil, grpc: false, sse_bounded: false).should be_nil
      Gori::CLI::Run.send_redirect_limit(true, nil, grpc: false, sse_bounded: false).should eq(Gori::Repeater::Redirect::DEFAULT_LIMIT)
      Gori::CLI::Run.send_redirect_limit(true, 0, grpc: false, sse_bounded: false).should eq(0)
      Gori::CLI::Run.send_redirect_limit(true, 20, grpc: false, sse_bounded: false).should eq(20)
    end

    it "refuses --max-redirs without -L, past the cap, and beside a knob a redirect has no use for" do
      Gori::CLI::Run.send_redirect_limit(false, 3, grpc: false, sse_bounded: false).as(Gori::CLI::Run::SendArgError)
        .message.should contain("only with -L")
      Gori::CLI::Run.send_redirect_limit(true, 21, grpc: false, sse_bounded: false).as(Gori::CLI::Run::SendArgError)
        .message.should contain("cap of 20")
      Gori::CLI::Run.send_redirect_limit(true, nil, grpc: true, sse_bounded: false).as(Gori::CLI::Run::SendArgError)
        .message.should contain("gRPC")
      Gori::CLI::Run.send_redirect_limit(true, nil, grpc: false, sse_bounded: true).as(Gori::CLI::Run::SendArgError)
        .message.should contain("--sse-events")
    end
  end

  it "reports each hop and why the chain stopped in the JSON object" do
    server = TCPServer.new("127.0.0.1", 0)
    port = server.local_address.port
    spawn do
      while conn = server.accept?
        conn.read_timeout = 500.milliseconds
        conn.read(Bytes.new(4096)) rescue nil
        conn << "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:1/x\r\nContent-Length: 0\r\nConnection: close\r\n\r\n" rescue nil
        conn.close rescue nil
      end
    end
    begin
      plan = Gori::Repeater::Plan.build(Gori::Repeater::PlanOptions.new(
        ["GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nCookie: a=1\r\n\r\n".to_slice], expand_request: false,
        origin: Gori::Repeater::Origin.new("http", "127.0.0.1", port)), ungated_outbound)
      wire = plan.wire_bytes
      chain = Gori::Repeater::Redirect.follow(plan, wire, plan.send_wire(wire), 5, -> { ungated_outbound }) { nil }
      j = JSON.parse(JSON.build { |b| b.object { Gori::CLI::Run.emit_redirects_json(b, chain) } })
      hop = j["redirects"].as_a.first
      hop["status"].as_i.should eq(302)
      hop["location"].as_s.should eq("http://127.0.0.1:1/x")
      hop["url"].as_s.should eq("http://127.0.0.1:1/x")
      hop["dropped_headers"].as_a.map(&.as_s).should eq(["Cookie"])
      hop["error"].as_s.should_not be_empty
      j["redirects_stopped"].as_s.should start_with(Gori::Repeater::Redirect::HOP_REFUSED)
    ensure
      server.close
    end
  end

  # Review finding 9. The send path ends in `exit`, so the wiring is pinned in the source, as
  # the budget spec above pins its own: a hop's History row is stamped by the `before` hook,
  # which runs before the hop goes out, never by the recorder that runs once it answered.
  it "stamps a hop's History row with the time it went out" do
    src = File.read(File.join(__DIR__, "..", "..", "..", "src", "gori", "cli", "run", "send.cr"))
    src.should contain("hop_at = Time.utc.to_unix_ms * 1000_i64")
    src.should contain("Repeater::Redirect.follow(plan, wire, result, limit, strict, nil, stamp)")
    src.should contain("record_repeater_send_to_history(hop_plan, hop_wire, hop_result, hop_at, nil, project)")
  end
end

# `--change-method` / `--body-as` (DESIGN.md §7, 2026-11-29). The rewrite is `Plan.build`'s
# (spec/repeater/plan_spec.cr) and `Repeater::Transform`'s; this surface owns the flags.
describe "gori run send --change-method / --body-as" do
  it "builds the transform the flags name, and none without them" do
    Gori::CLI::Run.send_transform(false, nil, false).should be_nil
    spec = Gori::CLI::Run.send_transform(true, "JSON", false).as(Gori::Repeater::Transform::Spec)
    spec.change_method.should be_true
    spec.body_as.should eq(Gori::Repeater::Transform::Encoding::Json)
    spec.sync_length.should be_true
    Gori::CLI::Run.send_transform(false, "xml", false).as(Gori::Repeater::Transform::Spec).change_method.should be_false
  end

  it "refuses an unknown encoding by name" do
    Gori::CLI::Run.send_transform(false, "yaml", false).as(Gori::CLI::Run::SendArgError)
      .message.should eq(%(--body-as "yaml" is not one of form, json, multipart, xml))
  end

  # `--verbatim` promises the bytes as typed; these two exist to rewrite them.
  it "refuses either beside --verbatim, and leaves --verbatim alone without them" do
    Gori::CLI::Run.send_transform(true, nil, true).as(Gori::CLI::Run::SendArgError).message.should contain("--verbatim")
    Gori::CLI::Run.send_transform(false, "form", true).as(Gori::CLI::Run::SendArgError).message.should contain("drop one")
    Gori::CLI::Run.send_transform(false, nil, true).should be_nil
  end

  it "reports what was rewritten as `transformed`, MCP's key, and nothing when nothing was" do
    notes = ["converted the body from JSON to form-urlencoded"]
    JSON.parse(JSON.build { |j| j.object { Gori::CLI::Run.emit_transformed_json(j, notes) } })["transformed"]
      .as_a.map(&.as_s).should eq(notes)
    JSON.build { |j| j.object { Gori::CLI::Run.emit_transformed_json(j, nil) } }.should eq("{}")
    # The command's tail exits, so the wiring to the plan is pinned in the source.
    src = File.read(File.join(__DIR__, "..", "..", "..", "src", "gori", "cli", "run", "send.cr"))
    src.should contain("transform: transform), outbound)")
    src.should contain("print_transformed(plan, format)")
    src.should contain("transformed: plan.transformed)")
  end
end
