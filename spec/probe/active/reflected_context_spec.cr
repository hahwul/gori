require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private alias A = Gori::Probe::Active
private ID = "reflected_context"

private HTML_HEAD = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n"

# The decoded value of `name` in the request line.
private def sent(req : String, name = "q") : String
  query = req.lines.first.split(' ')[1].partition('?')[2]
  URI::Params.parse(query)[name]? || ""
end

# A page that puts `q` through `draw`, captured with `value` and probed.
private def probe_page(store, value : String, draw : String -> String, status = "200 OK", type = "text/html",
                       target : String? = nil) : {Array(Gori::Probe::Detection), ProbeSimOrigin}
  target ||= "/page?q=#{URI.encode_www_form(value)}"
  flow = probe_capture_flow(store, HTML_HEAD, target: target, body: draw.call(value))
  origin = ProbeSimOrigin.new(->(req : String) { {status, "Content-Type: #{type}\r\n", draw.call(sent(req))} })
  {probe_run_only(ID, flow, origin), origin}
end

private ESCAPE = ->(v : String) { HTML.escape(v) }
# What `addslashes` and most hand-written escapers miss: the backslash itself.
private QUOTES_ONLY = ->(v : String) { v.gsub("'", "\\'").gsub("\"", "\\\"").gsub("<", "\\u003c") }
# What Rails' `j` does: the backslash as well.
private JS_SAFE   = ->(v : String) { v.gsub(/["'\\]/) { |c| "\\#{c}" }.gsub("<", "\\u003c") }
private JSON_SAFE = ->(v : String) { v.to_json[1..-2].gsub("<", "\\u003c") }

describe A::ReflectedContext do
  rule = A::ReflectedContext.new

  # {what, captured value, how the page shows it, evidence, requests}
  [
    {"a link of its own", "/home", ->(v : String) { "<a href=\"#{HTML.escape(v)}\">Back</a>" }, "a link starts with", 1},
    {"a link without quotes", "/home", ->(v : String) { "<a href=#{HTML.escape(v)}>Back</a>" }, "a link starts with", 1},
    {"a form action", "/home", ->(v : String) { "<form method=post action='#{HTML.escape(v)}'>" }, "a link starts with", 1},
    {"a script string", "shoes", ->(v : String) { "<script>var q='#{QUOTES_ONLY.call(v)}';</script>" }, "closes the string", 1},
    {"a double-quoted script string", "shoes", ->(v : String) { "<script>track({\"q\":\"#{QUOTES_ONLY.call(v)}\"})</script>" }, "closes the string", 1},
    {"an onclick string", "shoes", ->(v : String) { "<b onclick=\"go('#{HTML.escape(v)}')\">x</b>" }, "closes the string", 1},
    {"a javascript: link's string", "shoes", ->(v : String) { "<a href=\"javascript:go('#{HTML.escape(v)}')\">x</a>" }, "closes the string", 1},
    {"a template string", "shoes", ->(v : String) { "<script>var t=`Results for #{HTML.escape(v)}`;</script>" }, "template string", 1},
    {"code", "123", ->(v : String) { "<script>var page = #{HTML.escape(v)};</script>" }, "outside of any string", 1},
    {"an address a script goes to", "/home", ->(v : String) { "<script>location.href = \"#{JSON_SAFE.call(v)}\"</script>" }, "location is set to", 1},
    {"a string whose quote is escaped before its backslash", "shoes", ->(v : String) { "<script>var q='#{v.gsub("'") { "\\'" }.gsub("\\") { "\\\\" }.gsub("<", "\\u003c")}';</script>" }, "closes the string", 1},
    {"a percent-encoded value in a javascript: link's string", "shoes", ->(v : String) { "<a href=\"javascript:go('#{URI.encode_www_form(v)}')\">x</a>" }, "closes the string", 1},
    {"an attribute without quotes", "shoes", ->(v : String) { "<input name=q value=#{HTML.escape(v)}>" }, "ends an attribute without quotes", 1},
    {"a link with its slashes escaped", "/home", ->(v : String) { "<a href=\"#{HTML.escape(v).gsub("/", "&#x2F;")}\">x</a>" }, "a link starts with", 1},
    {"a script string behind forty product cards", "shoes", ->(v : String) { "<p>#{HTML.escape(v)}</p>" * 40 + "<script>var q='#{QUOTES_ONLY.call(v)}';</script>" }, "closes the string", 1},
    {"a template string behind two strings that are escaped", "shoes", ->(v : String) { "<script>var a=\"#{JSON_SAFE.call(v)}\",b='#{JS_SAFE.call(v)}',c=`#{HTML.escape(v)}`;</script>" }, "template string", 1},
    {"text decoded again", "shoes", ->(v : String) { "<p>#{URI.decode(HTML.escape(v))}</p>" }, "%3C came back as <", 1},
    {"text normalized after escaping", "shoes", ->(v : String) { "<p>#{HTML.escape(v).tr("＜＞＂", "<>\"")}</p>" }, "came back as <", 1},
  ].each do |what, value, draw, evidence, requests|
    it "flags #{what}" do
      with_store do |store|
        dets, origin = probe_page(store, value, draw)
        dets.map(&.code).should eq([ID])
        dets.first.severity.should eq(Gori::Store::Severity::Medium)
        dets.first.evidence.not_nil!.should contain(evidence)
        dets.first.evidence.not_nil!.should start_with("q (query)")
        origin.wire.size.should eq(requests)
      end
    end
  end

  # {what, captured value, how the page shows it}
  [
    {"escaped text", "shoes", ->(v : String) { "<p>#{HTML.escape(v)}</p>" }},
    {"a link behind a prefix", "home", ->(v : String) { "<a href=\"/go/#{HTML.escape(v)}\">x</a>" }},
    {"a link that must be a URL", "/home", ->(v : String) { v.starts_with?('/') ? "<a href=\"#{HTML.escape(v)}\">x</a>" : "<p>Bad link /home #{HTML.escape(v)}</p>" }},
    {"a link whose colon is encoded", "/home", ->(v : String) { "<a href=\"#{URI.encode_path(v).gsub(":", "%3A")}\">x</a>" }},
    {"an image", "/a.png", ->(v : String) { "<img src=\"#{HTML.escape(v)}\">" }},
    {"a string of a JSON encoder", "shoes", ->(v : String) { "<script>var q=\"#{JSON_SAFE.call(v)}\";</script>" }},
    {"a single-quoted string that escapes both", "shoes", ->(v : String) { "<script>var q='#{JS_SAFE.call(v)}';</script>" }},
    {"an onclick string that escapes both", "shoes", ->(v : String) { "<b onclick=\"go('#{HTML.escape(JS_SAFE.call(v))}')\">x</b>" }},
    {"a field that is called location", "Seoul", ->(v : String) { "<script>filters.location = \"#{JSON_SAFE.call(v)}\"; let location = \"#{JSON_SAFE.call(v)}\"</script>" }},
    {"a link that only shows without scripts", "/home", ->(v : String) { "<noscript><a href=\"#{HTML.escape(v)}\">x</a></noscript>" }},
    {"a string that starts with a brace", "shoes", ->(v : String) { "<script>var q='} #{JS_SAFE.call(v)}';</script>" }},
    {"an attribute that only starts with on", "123", ->(v : String) { "<x-item only=\"#{HTML.escape(v)}\"></x-item>" }},
    {"a data block", "shoes", ->(v : String) { "<script type=\"application/ld+json\">{\"q\":\"#{QUOTES_ONLY.call(v)}\"}</script>" }},
    {"a number", "123", ->(v : String) { v.to_i? ? "<script>var page = #{v};</script>" : "<p>123 is no page</p>" }},
    {"an attribute decoded again, its quote left encoded", "shoes", ->(v : String) { "<input value=\"#{HTML.escape(v).gsub("%3C", "<")}\">" }},
    {"the page's own javascript: links", "shoes", ->(v : String) { "<a href=\"javascript:void(0)\">x</a><p>#{HTML.escape(v)}</p>" }},
  ].each do |what, value, draw|
    it "does not flag #{what}" do
      with_store do |store|
        dets, origin = probe_page(store, value, draw)
        dets.should be_empty
        origin.wire.size.should be > 0
        origin.wire.size.should be <= 4
      end
    end
  end

  it "asks again with the captured host for a link that has to name it" do
    with_store do |store|
      draw = ->(v : String) {
        ok = v.starts_with?("https://acme.test/") || v.starts_with?("javascript://acme.test/")
        ok ? "<a href=\"#{HTML.escape(v)}\">x</a>" : "<p>Bad link https://acme.test/a</p>"
      }
      dets, origin = probe_page(store, "https://acme.test/a", draw)
      dets.map(&.evidence.not_nil!).first.should contain("a link starts with")
      origin.wire.size.should eq(2)
      sent(origin.wire[1]).should start_with("javascript://acme.test/%0A")
    end
  end

  it "does not ask about a value that only a comment, a name or a regular expression shows" do
    with_store do |store|
      ["<!-- shoes --><p>x</p>", "<script>/* shoes */ go()</script>", "<b shoes=1>x</b>", "<shoes>x</shoes>",
       "<script>var r = /shoes/i;</script>"].each do |body|
        flow = probe_capture_flow(store, HTML_HEAD, target: "/page?q=shoes", body: body)
        rule.dedup_key(flow).should be_nil
        rule.plan(flow).should be_nil
      end
    end
  end

  it "changes the telling parameters in one request and leaves the others as captured" do
    with_store do |store|
      draw = "<a href=\"/home\">x</a><p>shoes</p>"
      flow = probe_capture_flow(store, HTML_HEAD, target: "/page?q=shoes&next=/home&view=grid", body: draw)
      origin = ProbeSimOrigin.new(->(req : String) {
        {"200 OK", "Content-Type: text/html\r\n", "<a href=\"#{HTML.escape(sent(req, "next"))}\">x</a><p>#{HTML.escape(sent(req))}</p>"}
      })
      dets = probe_run_only(ID, flow, origin)
      dets.map(&.evidence.not_nil!).should eq(["next (query): a link starts with the javascript: address sent"])
      origin.wire.size.should eq(1)
      sent(origin.wire[0], "view").should eq("grid")
      sent(origin.wire[0]).should eq("shoes")
    end
  end

  it "asks about a number on its own, since the server may refuse the request over it" do
    with_store do |store|
      body = "<p>123</p><script>var q='shoes';</script>"
      flow = probe_capture_flow(store, HTML_HEAD, target: "/page?q=shoes&page=123", body: body)
      origin = ProbeSimOrigin.new(->(req : String) {
        if sent(req, "page").to_i?
          {"200 OK", "Content-Type: text/html\r\n", "<p>123</p><script>var q='#{QUOTES_ONLY.call(sent(req))}';</script>"}
        else
          {"400 Bad Request", "Content-Type: text/html\r\n", "<p>bad page</p>"}
        end
      })
      probe_run_only(ID, flow, origin).map(&.code).should eq([ID])
      origin.wire.size.should eq(1)
      sent(origin.wire[0], "page").should eq("123")
    end
  end

  it "costs one request for parameters that only text shows, and two where one of them is refused" do
    with_store do |store|
      body = "<p>shoes</p><i>name</i>"
      flow = probe_capture_flow(store, HTML_HEAD, target: "/page?q=shoes&sort=name", body: body)
      page = ->(req : String) { {"200 OK", "Content-Type: text/html\r\n", "<p>#{HTML.escape(sent(req))}</p><i>name</i>"} }
      lax = ProbeSimOrigin.new(page)
      probe_run_only(ID, flow, lax).should be_empty
      lax.wire.size.should eq(1)
      strict = ProbeSimOrigin.new(->(req : String) { sent(req, "sort") == "name" ? page.call(req) : {"400 Bad Request", "", "bad sort"} })
      probe_run_only(ID, flow, strict).should be_empty
      strict.wire.size.should eq(2)
    end
  end

  it "never sends more than it says, whatever is refused" do
    with_store do |store|
      body = "<a href=/home>x</a><a href=\"/next\">x</a><script>a='/home';b=\"/next\";c=`/home`;d=`/next`;e=/home/</script><p>5512</p>"
      flow = probe_capture_flow(store, HTML_HEAD, target: "/page?a=/home&b=/next&n=5512", body: body)
      most = 0
      (0...64).each do |mask|
        n = -1
        origin = ProbeSimOrigin.new(->(_req : String) { mask.bit(n += 1) == 1 ? {"400 Bad Request", "", "no"} : {"200 OK", "Content-Type: text/html\r\n", body} })
        probe_run_only(ID, flow, origin).should be_empty
        most = {most, origin.wire.size}.max
      end
      most.should eq(rule.requests_per_flow.end)
    end
  end

  it "asks about the refused ones one by one" do
    with_store do |store|
      body = "<b class=asc>asc</b><a href=\"/home\">x</a>"
      flow = probe_capture_flow(store, HTML_HEAD, target: "/page?dir=asc&next=/home", body: body)
      origin = ProbeSimOrigin.new(->(req : String) {
        if sent(req, "dir") == "asc"
          {"200 OK", "Content-Type: text/html\r\n", "<b>asc</b><a href=\"#{HTML.escape(sent(req, "next"))}\">x</a>"}
        else
          {"400 Bad Request", "Content-Type: text/html\r\n", "<p>bad order</p>"}
        end
      })
      probe_run_only(ID, flow, origin).map(&.evidence.not_nil!).first.should start_with("next (query): a link")
      origin.wire.size.should eq(3)
    end
  end

  it "reads neither a redirect nor an answer that is no page" do
    with_store do |store|
      link = ->(v : String) { "<a href=\"#{HTML.escape(v)}\">Back</a>" }
      probe_page(store, "/home", link, status: "302 Found")[0].should be_empty
      probe_page(store, "/home", link, type: "application/json", target: "/other?q=/home")[0].should be_empty
    end
  end

  it "has a key exactly for what it plans, by route and by the parameters the page shows" do
    with_store do |store|
      flow = ->(target : String, body : String) { probe_capture_flow(store, HTML_HEAD, target: target, body: body) }
      one = flow.call("/item/17?tab=specs&x=nothere", "<p>specs</p>")
      rule.dedup_key(one).should eq(rule.plan(one).not_nil!.dedup_key)
      (1..20).map { |i| rule.dedup_key(flow.call("/item/#{i}?tab=other&x=nothere", "<p>other</p>")) }.uniq!.size
        .should eq(Gori::Probe::Active::Route::SAMPLES)
      [flow.call("/item/1?tab=specs", "<p>nothing</p>"), flow.call("/item/1?tab=ab", "<p>ab</p>"),
       flow.call("/item/1?tab=spec", "<p>specs</p>"), flow.call("/item/1", "<p>specs</p>")].each do |quiet|
        rule.dedup_key(quiet).should be_nil
        rule.plan(quiet).should be_nil
      end
    end
  end

  # `sort` takes `name` only, and everything else is answered with `refusal`.
  {"400 Bad Request", "302 Found", "200 OK"}.each do |refusal|
    it "finds the flawed parameter beside a strict one that gets a #{refusal}" do
      with_store do |store|
        {
          {"sort=name&q=shoes", ->(sort : String, q : String) { "<b>#{HTML.escape(sort)}</b><p>#{URI.decode(HTML.escape(q)).scrub}</p>" }, 3},
          {"q=shoes&sort=name", ->(sort : String, q : String) { "<b>#{HTML.escape(sort)}</b><p>#{URI.decode(HTML.escape(q)).scrub}</p>" }, 2},
          {"sort=name&q=shoes", ->(sort : String, q : String) { "<b class=#{HTML.escape(sort)}><script>a=#{JSON_SAFE.call(q).inspect};b='#{QUOTES_ONLY.call(q)}'</script>" }, 4},
        }.each do |query, draw, most|
          flow = probe_capture_flow(store, HTML_HEAD, target: "/list?#{query}", body: draw.call("name", "shoes"))
          origin = ProbeSimOrigin.new(->(req : String) {
            sort = sent(req, "sort")
            sort == "name" ? {"200 OK", "Content-Type: text/html\r\n", draw.call(sort, sent(req))} : {refusal, "Content-Type: text/html\r\nLocation: /list\r\n", "<p>No results</p>"}
          })
          probe_run_only(ID, flow, origin).size.should eq(1), "#{query} #{refusal}"
          origin.wire.size.should be <= most
        end
      end
    end
  end

  it "does not take a page that ignores unknown values for a refusal" do
    with_store do |store|
      words = {"sort" => "newest", "view" => "grid", "category" => "lamps", "color" => "white"}
      draw = ->(price : String) { words.values.map { |word| "<option>#{word}</option>" }.join + "<p>#{price}</p>" }
      flow = probe_capture_flow(store, HTML_HEAD, target: "/products?#{URI::Params.encode(words)}&price=1000", body: draw.call("1000"))
      { {->(v : String) { URI.decode(HTML.escape(v)).scrub }, 1}, {ESCAPE, 0} }.each do |show, found|
        origin = ProbeSimOrigin.new(->(req : String) { {"200 OK", "Content-Type: text/html\r\n", draw.call(show.call(sent(req, "price")))} })
        probe_run_only(ID, flow, origin).size.should eq(found)
        origin.wire.size.should eq(2)
      end
    end
  end

  it "asks about a parameter in a script before eight in plain text" do
    with_store do |store|
      names = (1..8).map { |i| "f#{i}" }
      draw = ->(q : String) { names.map { |name| "<p>value-#{name}</p>" }.join + "<b onclick=\"go('#{HTML.escape(q)}')\">" }
      flow = probe_capture_flow(store, HTML_HEAD, target: "/p?#{names.map { |name| "#{name}=value-#{name}" }.join('&')}&q=shoes", body: draw.call("shoes"))
      origin = ProbeSimOrigin.new(->(req : String) { {"200 OK", "Content-Type: text/html\r\n", draw.call(sent(req))} })
      probe_run_only(ID, flow, origin).size.should eq(1)
      origin.wire.size.should eq(1)
    end
  end

  it "reads an attribute whose script holds the value many times, and what comes behind it" do
    with_store do |store|
      list = ->(c : String) { "<div onclick=\"list([#{(1..90).map { |i| "{id:#{i},cat:'#{HTML.escape(JS_SAFE.call(c))}',label:'a longer label of this item'}" }.join(',')}])\">" }
      flow = probe_capture_flow(store, HTML_HEAD, target: "/p?c=boots&q=shoes", body: list.call("boots") + "<a href=\"shoes\">x</a>")
      origin = ProbeSimOrigin.new(->(req : String) { {"200 OK", "Content-Type: text/html\r\n", list.call(sent(req, "c")) + "<a href=\"#{HTML.escape(sent(req))}\">x</a>"} })
      probe_run_only(ID, flow, origin).map(&.title).first.should contain("javascript: address")
    end
  end

  it "stays quiet about an address in front of another value" do
    with_store do |store|
      page = ->(a : String, b : String) { "<p>javascript://#{HTML.escape(a)}/x\n#{HTML.escape(b)}</p><a title='#{HTML.escape(a)}'>" }
      flow = probe_capture_flow(store, HTML_HEAD, target: "/p?a=shoes&q=boots", body: page.call("shoes", "boots"))
      origin = ProbeSimOrigin.new(->(req : String) { {"200 OK", "Content-Type: text/html\r\n", page.call(sent(req, "a"), sent(req))} })
      probe_run_only(ID, flow, origin).should be_empty
      plan = A::ReflectedContext.new.plan(flow).not_nil!
      body = page.call(plan.params[0].canary, plan.params[1].canary)
      A::ReflectedContext.new.stop_after?(plan, [Gori::Repeater::Result.new(HTML_HEAD.to_slice, body.to_slice, nil, 1_i64)]).should be_true
    end
  end
end

describe A::MarkupContext do
  places = ->(page : String) {
    at = [] of Int32
    from = 0
    while i = page.byte_index("CNRY", from)
      at << i
      from = i + 4
    end
    A::MarkupContext.places(page, at).map { |p| "#{p.kind}#{p.quote}" }
  }

  it "tells where a value stands" do
    places.call(%q(<a title='CNRY' href=" CNRY">CNRY</a><p>a < CNRY)).should eq(["Attribute'", "Link\"", "Text", "Text"])
    places.call("<!-- CNRY --><title>CNRY</title><CNRY><a CNRY=1>").should eq(["Nowhere", "RawText", "Nowhere", "Nowhere"])
    places.call(%q(<script>a="CNRY",b='CNRY',c=CNRY;/*CNRY*/</script>)).should eq(["Quoted\"", "Quoted'", "Code", "Nowhere"])
  end

  it "knows a template string behind an expression, a quote at its end included" do
    places.call("<script>a=`${b} CNRY`;c=`${'x'} CNRY`</script>").should eq(["Quoted`", "Quoted`"])
  end

  it "ends with a page that is cut anywhere" do
    page = %q(<a href="CNRY" onclick="go('CNRY')"><script>x="CNRY"</script><!-- CNRY --><p>CNRY)
    (0..page.bytesize).each { |size| places.call(page[0, size]).size.should be <= 5 }
  end

  it "tells a string that the page is sent to from a variable of the script's own" do
    { %q(location="CNRY"), %q(if(a){location='CNRY'}), %q(a&&(location="CNRY")), %q(window.location = "CNRY"), %q(top.location="CNRY"),
     %q(if(top!=self){top.location="CNRY"}), %q(function f(){return location="CNRY"}), %q(return void(location="CNRY")), %q(ok?location="CNRY":0),
     %q(class Foo{a(){}} location="CNRY"), %q(class Foo{go(){location="CNRY"}}), %q(function pop(){var top=(screen.height-300)/2} top.location="CNRY"),
     %q(var top=9;top.location="CNRY"), %q(function a(){var parent=$(this).parent()} function b(){parent.location="CNRY"}),
     %q(list.map(self => { self.x() }); self.location = "CNRY"), %q(self.location.href="CNRY"), %q(var u=1; location.replace("CNRY")), %q(window.open('CNRY')) }.each do |js|
      places.call("<script>#{js}</script>")[0].should start_with("Address"), js
    end
    { %q(function E(){var self=this; self.location = "CNRY"}), %q(nodes.forEach(function(parent){ parent.location = "CNRY" })),
     %q(function f(){var name="x", location = "CNRY"}), %q(let location; location = "CNRY"), %q(function draw(location = "CNRY"){}),
     %q(class Ev { location = "CNRY"; }), %q(class Ev { go(){} location = "CNRY"; }), %q(function a(){var top=1; if(a){top.location = "CNRY"}}), %q(let  location = "CNRY"), %q(o.location="CNRY"), %q(nodes.map(parent => { parent.location = "CNRY" })) }.each do |js|
      places.call("<script>#{js}</script>")[0].should start_with("Quoted"), js
    end
  end

  it "takes the start and the end of a regex and of a string from the lexer" do
    places.call(%q(<script>return /CNRY/i.test(s);f=s=>/CNRY/.test(s);r=/^[^/]+-CNRY$/i</script>)).should eq(["Nowhere"] * 3)
    places.call(%q(<script>t=s.replace(/,/g,'');p=CNRY;if(/[?&]id=/.test(u))go();q=CNRY</script>)).should eq(["Code", "Code"])
    places.call(%q(<script>c=`a ${on ? "on" : "off"} ${"CNRY"} CNRY ${CNRY}`</script>)).should eq(["Quoted\"", "Quoted`", "Code"])
  end

  it "ends a comment that is empty" do
    places.call(%q(<!--><b onclick="go('CNRY')"><!---><b title="CNRY"><!-- CNRY -->)).should eq(["Quoted'", "Attribute\"", "Nowhere"])
  end

  it "takes an expression of Alpine, Vue or AngularJS for a script" do
    { %q(<div x-data="{q:'CNRY'}">), %q(<b @click="go('CNRY')">), %q(<b :class="{on: a=='CNRY'}">), %q(<b v-if="a=='CNRY'">), %q(<b v-on:click.prevent="go('CNRY')">),
     %q(<b ng-init="q='CNRY'">), %q(<b data-ng-click="go('CNRY')">) }.each { |tag| places.call(tag).should eq(["Quoted'"]), tag }
    { %q(<b x-ref="it's 'CNRY'">), %q(<b v-slot:x="it's 'CNRY'">), %q(<b ng-app="it's 'CNRY'">), %q(<b data-x="'CNRY'">) }.each { |tag| places.call(tag).should eq(["Attribute\""]), tag }
  end
end
