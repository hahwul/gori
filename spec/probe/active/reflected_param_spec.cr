require "html"
require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private alias A = Gori::Probe::Active

private HTML_OK = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n"

private def query(req : String) : URI::Params
  URI::Params.parse(req.lines.first.split(' ')[1].partition('?')[2])
end

# Refuses a `page` that is not a number, and prints `q` as it is.
private def validator : ProbeSimOrigin
  ProbeSimOrigin.new(->(req : String) {
    q = query(req)
    q["page"].to_i? ? {"200 OK", "Content-Type: text/html\r\n", "<p>#{q["q"]}</p>"} : {"400 Bad Request", "", "page: not a number"}
  })
end

describe A::ReflectedParam do
  # All parameters change in one request, so the one that has to be a number hid the others.
  it "asks again without the typed values when the server refused them" do
    with_store do |store|
      flow = probe_capture_flow(store, HTML_OK, target: "/s?q=lamp&page=2", body: "x")
      origin = validator
      probe_run_only("reflected_param", flow, origin).map(&.evidence).should eq([%(q (query, "'<> survived))])
      origin.wire.size.should eq(2)
      query(origin.wire[1])["page"].should eq("2")
      # Nothing refused: one request, as before.
      plain = ProbeSimOrigin.new(->(_req : String) { {"200 OK", "", "ok"} })
      probe_run_only("reflected_param", flow, plain).should be_empty
      plain.wire.size.should eq(1)
      # Nothing typed: the same question would go out twice.
      refusing = ProbeSimOrigin.new(->(_req : String) { {"400 Bad Request", "", "no"} })
      probe_run_only("reflected_param", probe_capture_flow(store, HTML_OK, target: "/s?q=lamp", body: "x"), refusing).should be_empty
      refusing.wire.size.should eq(1)
      # A flow that was refused from the start says nothing new by being refused again.
      flow = probe_capture_flow(store, "HTTP/1.1 400 Bad Request\r\n\r\n", target: "/s?q=lamp&page=2", status: 400, body: "no")
      again = ProbeSimOrigin.new(->(_req : String) { {"400 Bad Request", "", "no"} })
      probe_run_only("reflected_param", flow, again)
      again.wire.size.should eq(1)
    end
  end

  # `category` takes only what it knows, so every request that changes it is refused.
  it "asks about one value at a time when the text values are refused together" do
    with_store do |store|
      flow = probe_capture_flow(store, HTML_OK, target: "/s?q=lamp&category=books&page=2", body: "x")
      strict = ProbeSimOrigin.new(->(req : String) {
        q = query(req)
        q["category"] == "books" && q["page"].to_i? ? {"200 OK", "Content-Type: text/html\r\n", "<p>#{q["q"]}</p>"} : {"400 Bad Request", "", "no"}
      })
      probe_run_only("reflected_param", flow, strict).map(&.evidence).should eq([%(q (query, "'<> survived))])
      # All, those that take text, `q` and `category`.
      strict.wire.size.should eq(4)
      loose = ProbeSimOrigin.new(->(req : String) { {query(req)["page"].to_i? ? "200 OK" : "400 Bad Request", "", "ok"} })
      probe_run_only("reflected_param", flow, loose).should be_empty
      loose.wire.size.should eq(2)
      template = ProbeSimOrigin.new(->(req : String) {
        q = query(req)
        q["category"] == "books" && q["page"].to_i? ? {"200 OK", "", q["q"].gsub("{{7*7}}", "49").gsub("{{7*8}}", "56")} : {"400 Bad Request", "", "no"}
      })
      probe_run_only("ssti", flow, template).map(&.evidence).should eq(["q"])
      template.wire.size.should eq(5)
    end
  end

  it "takes a time with an offset, a list of ids and an empty field for typed values" do
    with_store do |store|
      {"since=2026-12-25T10:00:00%2B09:00", "since=2026-12-25+10:00:00", "ids=1,2,3", "min=", "on=true"}.each do |typed|
        flow = probe_capture_flow(store, HTML_OK, target: "/s?q=lamp&#{typed}", body: "x")
        String.new(A::ReflectedParam.new.plan(flow).not_nil!.followups[0]).lines.first.should end_with("&#{typed} HTTP/1.1"), typed
      end
      # All of them empty: any may take text.
      flow = probe_capture_flow(store, HTML_OK, target: "/s?q=&min=", body: "x")
      A::ReflectedParam.new.plan(flow).not_nil!.followups.first(2).map { |r| query(String.new(r)).count { |(_, v)| !v.empty? } }.should eq([1, 1])
    end
  end

  it "leaves user_token alone beside other fields only" do
    with_store do |store|
      names = ->(target : String) { A::ReflectedParam.new.plan(probe_capture_flow(store, HTML_OK, target: target, body: "x")).not_nil!.params.map(&.name) }
      names.call("/s?id=1&user_token=ab").should eq(["id"])
      names.call("/s?user_token=ab").should eq(["user_token"])
    end
  end

  it "gives the other batch rules the same second try" do
    with_store do |store|
      flow = probe_capture_flow(store, HTML_OK, target: "/s?q=lamp&page=2", body: "x")
      origin = ProbeSimOrigin.new(->(req : String) {
        q = query(req)
        next_header = q["q"].partition("\r\n")[2]
        q["page"].to_i? ? {"200 OK", "X-Search: #{q["q"].lines.first}\r\n#{next_header}\r\n", "ok"} : {"400 Bad Request", "", "no"}
      })
      probe_run_only("crlf_injection", flow, origin).map(&.evidence).should eq(["q"])
      template = ProbeSimOrigin.new(->(req : String) {
        q = query(req)
        q["page"].to_i? ? {"200 OK", "", q["q"].gsub("{{7*7}}", "49").gsub("{{7*8}}", "56")} : {"400 Bad Request", "", "no"}
      })
      probe_run_only("ssti", flow, template).map(&.evidence).should eq(["q"])
      template.wire.size.should eq(3)
    end
  end

  it "grades a raw quote by what stands around it" do
    with_store do |store|
      flow = probe_capture_flow(store, HTML_OK, target: "/s?q=lamp", body: "x")
      # The brackets are escaped, the quotes are not.
      page = ->(template : String) {
        ProbeSimOrigin.new(->(req : String) {
          {"200 OK", "Content-Type: text/html\r\n", template.sub("V") { query(req)["q"].gsub('<', "&lt;").gsub('>', "&gt;") }}
        })
      }
      medium, low = Gori::Store::Severity::Medium, Gori::Store::Severity::Low
      {
        %(<input name="q" value="V">)            => medium,
        %(<input name='q' value='V'>)            => medium,
        %(<script>\nvar q = "V";\n</script>)     => medium,
        %(<script>track('search', 'V')</script>) => medium,
        %(<p>You searched for V</p>)             => low,
        %(<p class="a">V</p>)                    => low,
        %(<script>var a = 1</script><p>= "V</p>) => low,
        # No browser runs these, and a quote alone leads out of neither.
        %(<!-- form <input value="V"> -->)                             => low,
        %(<!-- a --><input value="V">)                                 => medium,
        %(<script type="application/ld+json">{"query": "V"}</script>)  => low,
        %(<script type="text/javascript" defer>var q = "V"</script>)   => medium,
        %(<script nonce="x" type=module>var q = "V"</script>)          => medium,
        %(<script>\n  // query ("V")\nvar a = 1</script>)              => low,
        %(<script>var u = "https://acme.test/"; var q = "V";</script>) => medium,
        # A script that opened long before the value, or closed since.
        %(<script>\n#{"a = 1;\n" * 200}var q = "V";</script>)                                                        => medium,
        %(<script>\n#{"a = 1;\n" * 200}</script>#{"<p>text</p>" * 60}<p>q = "V</p>)                                  => low,
        %(<script type="application/json">{#{%("a": 1,\n) * 200}"query": "V"}</script>)                              => low,
        %(<script type="application/json">{#{%("a": 1,\n) * 65}"query": "V"}</script>)                               => low,
        %(<script id="a" data-x="#{"k" * 300}" type="application/json">{#{%("a": 1,\n) * 200}"query": "V"}</script>) => low,
        %(<p>#{"text " * 200}</p><p>query: "V"</p>)                                                                  => low,
      }.each { |template, severity| probe_run_only("reflected_param", flow, page.call(template)).map(&.severity).should eq([severity]), template }
      # Only the other quote comes back raw, which ends nothing.
      single = ProbeSimOrigin.new(->(req : String) {
        {"200 OK", "Content-Type: text/html\r\n", %(<input value="#{query(req)["q"].gsub('"', "&quot;").gsub('<', "&lt;").gsub('>', "&gt;")}">)}
      })
      probe_run_only("reflected_param", flow, single).map(&.severity).should eq([Gori::Store::Severity::Info])
    end
  end

  it "sees the tag behind quotes that a filter dropped or doubled" do
    with_store do |store|
      flow = probe_capture_flow(store, HTML_OK, target: "/s?q=lamp", body: "x")
      {
        ->(v : String) { v.delete("\"'") },
        ->(v : String) { v.gsub("'", "''") },
        ->(v : String) { v.gsub("'", "''").gsub("\"", "&quot;") },
      }.each do |filter|
        origin = ProbeSimOrigin.new(->(req : String) { {"200 OK", "Content-Type: text/html\r\n", "<p>#{filter.call(query(req)["q"])}</p>"} })
        probe_run_only("reflected_param", flow, origin).map(&.severity).should eq([Gori::Store::Severity::Medium])
      end
    end
  end

  # HTML knows no backslash, and a filter may know one kind of quote alone.
  it "sees the quote that ends an attribute or a string in front of the tag" do
    with_store do |store|
      flow = probe_capture_flow(store, HTML_OK, target: "/s?q=lamp", body: "x")
      slashed = ->(v : String) { v.gsub(/["']/) { |quote| "\\#{quote}" } }
      medium, info = Gori::Store::Severity::Medium, Gori::Store::Severity::Info
      {
        {medium, %(<input value="V">), slashed},
        {medium, %(<input value='V'>), slashed},
        {medium, %(<input value="V">), ->(v : String) { v.delete('\'') }},
        {medium, %(<input value="V">), ->(v : String) { v.gsub("'", "''") }},
        {medium, %(<input value='V'>), ->(v : String) { v.delete("<") }},
        {medium, %(<input value='V'>), ->(v : String) { v.gsub(/[<>]/, "[removed]") }},
        {medium, %(<script>var q = 'V';</script>), ->(v : String) { v.gsub('<', '(').gsub('>', ')') }},
        {medium, %(<a href='/s?q=V'>x</a>), ->(v : String) { v.gsub('<', "&#060;").gsub('>', "&#062;") }},
        {info, %(<input value="V">), ->(v : String) { v.delete("\"'") }},
        {info, %(<input value="V">), ->(v : String) { v.gsub('"', "&quot;").gsub("'", "\\'") }},
        {medium, %(<a onclick="name='V'">), ->(v : String) { v.gsub("'", "&#39;") }},
        {medium, %(<script>var s={"q":"V","u":"\\/home"};</script>), ->(v : String) { v.delete('\'') }},
      }.each do |severity, template, filter|
        origin = ProbeSimOrigin.new(->(req : String) { {"200 OK", "Content-Type: text/html\r\n", template.sub("V") { filter.call(query(req)["q"]) }} })
        probe_run_only("reflected_param", flow, origin).map(&.severity).should eq([severity]), "#{template} #{filter.call("\"'<>")}"
      end
    end
  end

  # JSON escapes the quote and leaves the rest, which is all it has to.
  it "reads a JSON answer that escaped the quote as escaped" do
    with_store do |store|
      flow = probe_capture_flow(store, HTML_OK, target: "/api?q=lamp", body: "x")
      answer = ->(type : String, body : String -> String) {
        ProbeSimOrigin.new(->(req : String) { {"200 OK", "Content-Type: #{type}\r\n", body.call(query(req)["q"])} })
      }
      json = ->(v : String) { {query: v}.to_json }
      raw = ->(v : String) { %({"query":"#{v}"}) }
      severity = ->(origin : ProbeSimOrigin) { probe_run_only("reflected_param", flow, origin).map(&.severity) }
      severity.call(answer.call("application/json", json)).should eq([Gori::Store::Severity::Info])
      severity.call(answer.call("application/json", raw)).should eq([Gori::Store::Severity::Low])
      # The same bytes in a page are a tag.
      severity.call(answer.call("text/html", json)).should eq([Gori::Store::Severity::Medium])
    end
  end

  it "knows its canary in capitals" do
    with_store do |store|
      flow = probe_capture_flow(store, HTML_OK, target: "/s?q=lamp", body: "x")
      {
        ->(v : String) { v.upcase },
        ->(v : String) { v.capitalize },
      }.each do |recase|
        origin = ProbeSimOrigin.new(->(req : String) { {"200 OK", "Content-Type: text/html\r\n", "<h1>#{recase.call(query(req)["q"])}</h1>"} })
        probe_run_only("reflected_param", flow, origin).map(&.evidence).should eq([%(q (query, "'<> survived))])
      end
    end
  end

  # `/^\d+/` lets through whatever starts with a number.
  it "asks again with a typed value in front of what it plants" do
    with_store do |store|
      flow = probe_capture_flow(store, HTML_OK, target: "/s?id=42", body: "x")
      origin = ProbeSimOrigin.new(->(req : String) {
        id = query(req)["id"]
        id.matches?(/\A\d+/) ? {"200 OK", "Content-Type: text/html\r\n", "<p>No item #{id}</p>"} : {"400 Bad Request", "", "no"}
      })
      probe_run_only("reflected_param", flow, origin).map(&.evidence).should eq([%(id (query, "'<> survived))])
      origin.wire.map { |req| query(req)["id"][0, 4] }.last.should eq("42gq")
      origin.wire.size.should eq(2)
      template = ProbeSimOrigin.new(->(req : String) {
        id = query(req)["id"]
        id.matches?(/\A\d+/) ? {"200 OK", "", id.gsub("{{7*7}}", "49").gsub("{{7*8}}", "56")} : {"400 Bad Request", "", "no"}
      })
      probe_run_only("ssti", flow, template).map(&.evidence).should eq(["id"])
    end
  end

  # `parseInt("42…")` is 42, so only a value with no number in front reaches the page about it.
  it "reaches the page that says a value is no number" do
    with_store do |store|
      flow = probe_capture_flow(store, HTML_OK, target: "/s?id=42", body: "x")
      {"reflected_param" => %(id (query, "'<> survived)), "ssti" => "id"}.each do |rule, evidence|
        origin = ProbeSimOrigin.new(->(req : String) {
          id = query(req)["id"]
          page = "<p>No item #{id.gsub("{{7*7}}", "49").gsub("{{7*8}}", "56")}</p>"
          id.to_i?(strict: false) ? {"200 OK", "Content-Type: text/html\r\n", "<p>Item</p>"} : {"400 Bad Request", "Content-Type: text/html\r\n", page}
        })
        probe_run_only(rule, flow, origin).map(&.evidence).should eq([evidence])
      end
    end
  end

  # V8 quotes what it could not read: `Unexpected token 'g', "gq…" is not valid JSON`.
  it "asks about a parameter that holds JSON as a whole too" do
    with_store do |store|
      flow = probe_capture_flow(store, HTML_OK, target: "/s?filter=%7B%22q%22%3A%22lamp%22%7D&page=1", body: "x")
      broken = ProbeSimOrigin.new(->(req : String) {
        filter = query(req)["filter"]
        valid = JSON.parse(filter) rescue nil
        valid ? {"200 OK", "Content-Type: text/html\r\n", "ok"} : {"400 Bad Request", "Content-Type: text/html\r\n", "not JSON: #{filter}"}
      })
      probe_run_only("reflected_param", flow, broken).map(&.evidence).should eq([%(filter (query, "'<> survived))])
      cookie = ProbeSimOrigin.new(->(req : String) { {"200 OK", "Set-Cookie: f=#{query(req)["filter"]}\r\n", "ok"} })
      probe_run_only("crlf_injection", flow, cookie).map(&.evidence).should eq(["filter"])
    end
  end

  it "asks about typed values one at a time as well" do
    with_store do |store|
      flow = probe_capture_flow(store, HTML_OK, target: "/s?id=42&zip=90210", body: "x")
      strict = ProbeSimOrigin.new(->(req : String) {
        q = query(req)
        q["id"].to_i? ? {"200 OK", "Content-Type: text/html\r\n", "<p>#{q["zip"]}</p>"} : {"400 Bad Request", "", "no"}
      })
      probe_run_only("reflected_param", flow, strict).map(&.evidence).should eq([%(zip (query, "'<> survived))])
      strict.wire.size.should eq(3)
      plain = ProbeSimOrigin.new(->(_req : String) { {"200 OK", "", "ok"} })
      probe_run_only("reflected_param", flow, plain).should be_empty
      plain.wire.size.should eq(1)
    end
  end

  # `json_encode` writes `<\/`, so no `</script>` comes through, and with JSON_UNESCAPED_SLASHES one does. Rails'
  # `j` escapes no other slash than that.
  it "asks for an end tag where a script printed the value, which tells whether one would come through" do
    with_store do |store|
      flow = probe_capture_flow(store, HTML_OK, target: "/s?q=lamp&page=1", body: "x")
      {
        "json_encode"    => ->(json : String) { json.gsub("/", "\\/") },
        "j"              => ->(json : String) { json.gsub("</", "<\\/") },
        "JSON.stringify" => ->(json : String) { json },
      }.each do |name, encoder|
        origin = ProbeSimOrigin.new(->(req : String) { {"200 OK", "Content-Type: text/html\r\n", "<script>var q = #{encoder.call(query(req)["q"].to_json)};</script>"} })
        found = probe_run_only("reflected_param", flow, origin)
        found.map(&.severity).should eq([name == "JSON.stringify" ? Gori::Store::Severity::Medium : Gori::Store::Severity::Low]), name
        origin.wire.size.should eq(2)
        query(origin.wire[0])["q"].should end_with(%("'<>))
        query(origin.wire[1])["q"].should end_with(%("'<></x))
        query(origin.wire[1])["page"].should eq(query(origin.wire[0])["page"])
      end
    end
  end

  it "keeps the finding where the end tag is refused, and looks at the other places of a value without one" do
    with_store do |store|
      flow = probe_capture_flow(store, HTML_OK, target: "/s?q=lamp", body: "x")
      guarded = ProbeSimOrigin.new(->(req : String) {
        q = query(req)["q"]
        q.includes?('/') ? {"400 Bad Request", "", "no"} : {"200 OK", "Content-Type: text/html\r\n", "<script>var q = #{q.to_json};</script>"}
      })
      probe_run_only("reflected_param", flow, guarded).map(&.severity).should eq([Gori::Store::Severity::Medium])
      both = ProbeSimOrigin.new(->(req : String) {
        q = query(req)["q"]
        {"200 OK", "Content-Type: text/html\r\n", "<script>var q = #{q.to_json.gsub("/", "\\/")};</script><a title='#{q.gsub('<', "&lt;").gsub('>', "&gt;")}'>x</a>"}
      })
      probe_run_only("reflected_param", flow, both).map(&.title).should eq(["Reflected parameter (a quote ends the attribute or script string it stands in)"])
    end
  end

  # The page of an id that is not there, a redirect that names the address and a limiter say nothing of the script.
  it "believes only the script about the end tag" do
    with_store do |store|
      flow = probe_capture_flow(store, HTML_OK, target: "/s?id=7&q=lamp", body: "x")
      html = "Content-Type: text/html\r\n"
      script = ->(q : String) { {"200 OK", html, "<script>dl.push(#{q.to_json})</script>"} }
      run = ->(answer : URI::Params -> {String, String, String}) {
        origin = ProbeSimOrigin.new(->(req : String) { answer.call(query(req)) })
        {probe_run_only("reflected_param", flow, origin).map(&.severity), origin.wire.size}
      }
      medium, low = [Gori::Store::Severity::Medium], [Gori::Store::Severity::Low]
      run.call(->(q : URI::Params) { q["id"] == "7" ? {"200 OK", html, "<p>#{HTML.escape(q["q"])}</p>"} : script.call(q["q"]) }).should eq({medium, 2})
      { {"302 Found", "Location: /\r\n#{html}"}, {"429 Too Many Requests", html}, {"403 Forbidden", html} }.each do |status, head|
        run.call(->(q : URI::Params) { q["q"].includes?("</") ? {status, head, "<p>#{HTML.escape(q["q"])}</p>"} : script.call(q["q"]) }).should eq({medium, 2}), status
      end
      # Nor does the end tag in a place where it does nothing.
      quoted = ->(text : String) { text.gsub('&', "&amp;").gsub('"', "&quot;") }
      run.call(->(q : URI::Params) { {"200 OK", html, %(<div data-q="#{quoted.call(q["q"])}"></div><script>S=#{q["q"].to_json.gsub("/", "\\/")}</script>)} }).should eq({low, 2})
    end
  end

  # State that is written as JSON in a string of JSON, and servers that shorten a path.
  it "needs to see the slash escaped to believe that no end tag comes through" do
    with_store do |store|
      flow = probe_capture_flow(store, HTML_OK, target: "/s?q=lamp", body: "x")
      php = ->(text : String) { text.to_json.gsub("/", "\\/") }
      {
        ->(q : String) { "JSON.parse(#{{q: q}.to_json.to_json})" } => Gori::Store::Severity::Medium,
        ->(q : String) { "JSON.parse('#{{q: q}.to_json.gsub("\\", "\\\\").gsub("'", "\\'")}')" } => Gori::Store::Severity::Medium,
        ->(q : String) { q.rchop('/').to_json } => Gori::Store::Severity::Medium,
        ->(q : String) { Path.posix(q).normalize.to_s.to_json } => Gori::Store::Severity::Medium,
        ->(q : String) { q.gsub('"', "%22").gsub('\'', "%27").to_json } => Gori::Store::Severity::Medium,
        ->(q : String) { "JSON.parse(#{php.call(php.call(q))})" } => Gori::Store::Severity::Low,
        ->(q : String) { php.call(q) } => Gori::Store::Severity::Low,
        ->(q : String) { q.to_json.gsub("/", "\\u002F") } => Gori::Store::Severity::Low,
      }.each_with_index do |(script, severity), i|
        origin = ProbeSimOrigin.new(->(req : String) { {"200 OK", "Content-Type: text/html\r\n", "<script>var s = #{script.call(query(req)["q"])};</script>"} })
        {i, probe_run_only("reflected_param", flow, origin).map(&.severity)}.should eq({i, [severity]})
      end
    end
  end

  it "takes the title of a drawing for markup" do
    with_store do |store|
      flow = probe_capture_flow(store, HTML_OK, target: "/s?q=lamp", body: "x")
      {"<svg><title>V</title></svg>" => Gori::Store::Severity::Medium, "<title>V</title>" => Gori::Store::Severity::Low}.each do |page, severity|
        origin = ProbeSimOrigin.new(->(req : String) { {"200 OK", "Content-Type: text/html\r\n", page.sub("V") { query(req)["q"].to_json.gsub("/", "\\/") }} })
        probe_run_only("reflected_param", flow, origin).map(&.severity).should eq([severity]), page
      end
    end
  end

  # `strip_tags` in front of JSON that stands in a string or an attribute of the other quote.
  it "keeps the second quote where the page goes on with the first" do
    with_store do |store|
      flow = probe_capture_flow(store, HTML_OK, target: "/s?q=lamp", body: "x")
      run = ->(page : String) {
        origin = ProbeSimOrigin.new(->(req : String) { {"200 OK", "Content-Type: text/html\r\n", page.sub("V", query(req)["q"].delete("<>"))} })
        probe_run_only("reflected_param", flow, origin).map(&.severity)
      }
      run.call(%(<script>var s=JSON.parse('{"q":"V","n":1}')</script>)).should eq([Gori::Store::Severity::Medium])
      run.call(%(<script>el.innerHTML='<b class="V">'</script>)).should eq([Gori::Store::Severity::Medium])
      run.call(%(<div data-props='{"q":"V"}'></div>)).should eq([Gori::Store::Severity::Medium])
    end
  end

  # `os.path.basename`, and a server that takes no `/` in a file name.
  it "sends no slash to begin with" do
    with_store do |store|
      flow = probe_capture_flow(store, HTML_OK, target: "/d?file=report.pdf&q=lamp", body: "x")
      origin = ProbeSimOrigin.new(->(req : String) {
        q = query(req)
        q["file"].includes?('/') ? {"400 Bad Request", "", "no"} : {"200 OK", "Content-Type: text/html\r\n", "<p>#{q["q"]}</p>"}
      })
      probe_run_only("reflected_param", flow, origin).map(&.evidence).should eq([%(q (query, "'<> survived))])
      origin.wire.size.should eq(1)
    end
  end

  it "counts a raw echo behind as many as it looks at, and no quote that the page has itself" do
    with_store do |store|
      flow = probe_capture_flow(store, HTML_OK, target: "/s?q=lamp", body: "x")
      run = ->(page : String -> String) {
        probe_run_only("reflected_param", flow, ProbeSimOrigin.new(->(req : String) { {"200 OK", "Content-Type: text/html\r\n", page.call(query(req)["q"])} })).map(&.severity)
      }
      encoded = ->(v : String) { v.gsub('<', "%3C").gsub('>', "%3E").gsub('"', "%22") }
      run.call(->(q : String) { %(<a href="/s?q=#{encoded.call(q)}">x</a>) * 80 + "<script>var q = #{q.to_json}</script>" }).should eq([Gori::Store::Severity::Medium])
      word = ->(v : String) { v.gsub(/\W/, "") }
      [%(<script>var a=x=="V" ? "1":"2";</script>), %(<img alt="V"/>"Best lamps"), %(<input value="V"/> "Results"), %(<a title="V">- "Lamps"</a>)].each do |page|
        run.call(->(q : String) { page.sub("V", word.call(q)) }).should eq([Gori::Store::Severity::Info]), page
      end
    end
  end

  # An icon as a drawing program exports it.
  it "reads the page behind an empty title of an SVG" do
    with_store do |store|
      flow = probe_capture_flow(store, HTML_OK, target: "/s?q=lamp", body: "x")
      {"<svg><title/><path/></svg>", "<svg><defs><style/></defs></svg>", "<svg><title>a</title></svg>"}.each do |icon|
        origin = ProbeSimOrigin.new(->(req : String) { {"200 OK", "Content-Type: text/html\r\n", %(#{icon}<input value="#{query(req)["q"].gsub('<', "&lt;").gsub('>', "&gt;")}">)} })
        probe_run_only("reflected_param", flow, origin).map(&.severity).should eq([Gori::Store::Severity::Medium]), icon
      end
    end
  end

  # `index.php?page=search&q=…` sends a page it does not know to the home page.
  it "asks again where a page that says 200 shows none of the values" do
    with_store do |store|
      flow = probe_capture_flow(store, HTML_OK, target: "/index.php?page=search&q=red+lamp", body: "<h1>Results for red lamp</h1>")
      router = ProbeSimOrigin.new(->(req : String) {
        q = query(req)
        {"200 OK", "Content-Type: text/html\r\n", q["page"] == "search" ? "<h1>Results for #{q["q"]}</h1>" : "<h1>Welcome</h1>"}
      })
      probe_run_only("reflected_param", flow, router).map(&.evidence).should eq([%(q (query, "'<> survived))])
      router.wire.size.should be <= 4
      # A page that never showed them says nothing by not showing them.
      flow = probe_capture_flow(store, HTML_OK, target: "/index.php?page=search&q=red+lamp", body: "<h1>Results</h1>")
      plain = ProbeSimOrigin.new(->(_req : String) { {"200 OK", "Content-Type: text/html\r\n", "<h1>Welcome</h1>"} })
      probe_run_only("reflected_param", flow, plain).should be_empty
      plain.wire.size.should eq(1)
      # Nor is a split header looked for again when it was the page alone that showed them.
      flow = probe_capture_flow(store, HTML_OK, target: "/index.php?page=search&q=red+lamp", body: "<h1>Results for red lamp</h1>")
      router.wire.clear
      probe_run_only("crlf_injection", flow, router).should be_empty
      router.wire.size.should eq(1)
    end
  end

  it "reads the place of a value that comes many times, and of one in an expression" do
    with_store do |store|
      flow = probe_capture_flow(store, HTML_OK, target: "/s?q=lamp", body: "x")
      encoded = ->(v : String) { v.gsub('<', "&lt;").gsub('>', "&gt;").gsub('"', "&quot;") }
      {
        %(#{"<!-- V --><p>V</p>" * 20}<a href='V'>x</a>) => Gori::Store::Severity::Medium,
        %(#{"<!-- V --><p>V</p>" * 20}<a href="V">x</a>) => Gori::Store::Severity::Low,
        %(<div id="app"><b @click="go('V')">x</b></div>) => Gori::Store::Severity::Medium,
      }.each do |page, severity|
        origin = ProbeSimOrigin.new(->(req : String) { {"200 OK", "Content-Type: text/html\r\n", page.gsub("V") { encoded.call(query(req)["q"]) }} })
        probe_run_only("reflected_param", flow, origin).map(&.severity).should eq([severity]), page[-60..]? || page
      end
    end
  end
end
