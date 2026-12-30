require "../../spec_helper"
require "../../support/probe_harness"

private alias Passive = Gori::Probe::Passive

# A body scan's prefilter saves its time by saying no, so one that says no to a text its pattern
# matches is a silent miss. Every alternative of every gated or split pattern is fed here, and
# through `check` rather than the table, so the gate is on the path.
private def body_codes(body : String, *, type = "text/html", status = 200, target = "/") : Array({String, String?})
  row = Gori::Store::FlowRow.new(1_i64, 1_i64, "https", "GET", "acme.test", 443, target, status,
    body.bytesize.to_i64, Gori::Store::FlowState::Complete, content_type: type)
  detail = Gori::Store::FlowDetail.new(row, "HTTP/1.1", "GET #{target} HTTP/1.1\r\nHost: acme.test\r\n\r\n".to_slice,
    nil, "HTTP/1.1 #{status} X\r\nContent-Type: #{type}\r\n\r\n".to_slice, body.to_slice)
  Passive.analyze(detail).map { |d| {d.code, d.evidence} }
end

# `sample` alone, mid-page, and in either case.
private def forms(sample : String) : Array(String)
  [sample, "<p>x</p>\n#{sample}\n<p>y</p>", sample.upcase, sample.downcase]
end

describe "Passive body-scan prefilters" do
  it "takes each table prefilter from its own pattern" do
    gated = Passive::BodyLeaks.error_signatures.compact_map { |(pat, label, _, gate)| {pat, gate, label} if gate } +
            Passive::Secrets.patterns.compact_map { |(pat, label, gate)| {pat, gate, label} if gate }
    gated.size.should be > 4
    gated.each do |(pat, gate, label)|
      next if gate.source.includes?("(?<=") # asked in the next examples
      pat.source.includes?(gate.source).should be_true, "#{label}: #{gate.source} is no part of #{pat.source}"
      (gate.options & Regex::CompileOptions::IGNORE_CASE).should eq(pat.options & Regex::CompileOptions::IGNORE_CASE)
    end
  end

  it "lets every spelling of a connection string's password through" do
    behind = Passive::Secrets.patterns.select { |(_, _, gate, _)| gate.try(&.source.includes?("(?<=")) }
    behind.size.should eq(2)
    {"Password", "password", "PWD", "Pwd", "pwd"}.each do |name|
      {";#{name}=", "; #{name}=", ";#{name} =", "; #{name} ="}.each do |field|
        string = "Server=db1.acme.test;Database=app;User Id=sa#{field}Tr0ub4dor3"
        behind.count { |(pattern, _, gate, _)| pattern.matches?(string) && gate.not_nil!.matches?(string) }.should eq(1), string
        behind.count { |(pattern, _, _, _)| pattern.matches?(string) }.should eq(1), string
      end
    end
  end

  it "still reports each gated stack frame" do
    {"\tat com.acme.shop.Cart.add(Cart.java:42)"                             => "Java",
     "\tat com.acme.shop.Cart.add(Cart.kt:42)"                               => "Java",
     "\tat com.acme.shop.Cart.add(Cart.scala:42)"                            => "Java",
     "\tat com.acme.shop.Cart.add(Cart.groovy:42)"                           => "Java",
     "\tat com.acme.shop.Cart.add(cart.clj:42)"                              => "Java",
     "    at Object.<anonymous> (/srv/app/server.js:10:5)"                   => "Node",
     "  at org.springframework.web.servlet.FrameworkServlet.doGet("          => "Spring",
     "System.NullReferenceException: Object reference not set"               => ".NET",
     "System.Data.SqlClient.SqlException (0x80131904): Login failed"         => ".NET",
     "   at Acme.Web.Cart.Add(String id) in c:\\src\\Web\\Cart.cs:line 12\n" => ".NET",
    }.each do |frame, stack|
      found = body_codes("<pre>oops\n#{frame}\n</pre>").select { |(code, _)| code == "error_stack_leak" }
      found.compact_map(&.[1]).any?(&.downcase.includes?(stack.downcase)).should be_true, "#{frame.inspect}: #{found}"
    end
  end

  it "still reports a database URI under every scheme" do
    %w[postgres postgresql mysql mariadb mongodb mongodb+srv redis rediss amqp amqps clickhouse].each do |scheme|
      {"#{scheme}://app:s3cr3tpw99@db.internal/x", "#{scheme}:\\/\\/app:s3cr3tpw99@db.internal"}.each do |uri|
        body_codes(uri).should contain({"secret_in_body", "database URI with inline credentials"})
      end
    end
  end

  it "still reports each API-docs marker, in any case" do
    ["<script>GraphQLPlayground.init(</script>", "<script src=//cdn.test/graphql-playground-react/middleware.js>",
     "<script src=/graphiql.min.js>", "<link href='graphiql.css'>", "<script>renderGraphiQL(</script>", "<script>GraphiQL.createFetcher(</script>",
     "<script>SwaggerUIBundle({</script>", "<script src=\"swagger-ui-bundle.js\">", "<link href=./swagger-ui.min.css>", "<div id=\"swagger-ui\">",
     "<redoc spec-url='x'>", "<script src=redoc.standalone.js>", "<script>Redoc.init(</script>"].each do |marker|
      forms(marker).each do |page|
        body_codes(page).map(&.[0]).should contain("api_docs_exposed"), page
      end
    end
  end

  it "still reports each Ignition and web-console marker" do
    ["laravel-ignition", "\"ignitionConfig\"", "flare-client",
     "<div id='console' data-mount-point='/__web_console'>", "<div data-console-session='1' id=\"console\">"].each do |marker|
      body_codes("<p>#{marker}</p>", status: 500).map(&.[0]).should contain("debug_mode_exposed"), marker
    end
  end

  it "still fingerprints each React and Vue marker, and reads a version past the first match" do
    {"<div data-reactroot>" => "tech_react", "__REACT_DEVTOOLS_GLOBAL_HOOK__" => "tech_react",
     "<script src=/react-dom.js>" => "tech_react", "react-dom.production.min.js" => "tech_react",
     "<p data-v-1a2b3c4d>" => "tech_vue", "window.__VUE__=1" => "tech_vue", "Vue.createApp({})" => "tech_vue",
    }.each { |marker, code| body_codes(marker).map(&.[0]).should contain(code), marker }
    body_codes("<script src=/xreact-dom.js>").map(&.[0]).should_not contain("tech_react")
    # A script that looks for a framework is not made with it.
    looks = %(document.querySelector("[ng-version]")||document.querySelector("[data-reactroot]")||document.querySelector("[ng-app]"))
    (body_codes(looks).map(&.[0]) & ["tech_react", "tech_angular"]).should be_empty
    body_codes(%(Y(["ng-version","22.3.2"]))).map(&.[0]).should contain("tech_angular")
  end

  it "still reports each unclaimed-service page" do
    ["<Code>NoSuchBucket</Code>", "There isn't a GitHub Pages site here.",
     "Fastly error: unknown domain", "Sorry, this shop is currently unavailable."].each do |page|
      body_codes(page, status: 404).map(&.[0]).should contain("subdomain_takeover"), page
    end
  end

  it "finds a policy root, a ViewState and an anchored config line where they start" do
    ["<cross-domain-policy><allow-access-from domain=\"*\"/></cross-domain-policy>",
     "<CROSS-DOMAIN-POLICY><allow-access-from domain=\"*\"/></CROSS-DOMAIN-POLICY>"].each do |doc|
      body_codes(doc, type: "text/xml", target: "/crossdomain.xml").map(&.[0]).should contain("open_cross_domain_policy"), doc
    end
    {"__VIEWSTATE", "__ViewState", "javax.faces.ViewState", "JAVAX.FACES.VIEWSTATE"}.each do |name|
      Passive::SerializedObject.viewstate_marker.matches?("<input name=\"#{name}\">").should be_true, name
    end
    Passive::SerializedObject.viewstate_marker.matches?("the ViewState of a page").should be_false

    {"DB_PASSWORD=hunter2hunter", "APP_NAME=x\nJWT_SECRET = s3cr3tvalue99", "a\r\nREDIS_PASSWORD=hunter2hunter"}.each do |env|
      Passive::ExposedConfig.dotenv.matches?(env).should be_true, env
    end
    Passive::ExposedConfig.dotenv.matches?("see DB_PASSWORD=hunter2hunter").should be_false
  end

  it "still reports cleartext sub-resources by each element" do
    {"<script src=\"http://cdn.test/a.js\">" => "mixed_content", "<IFRAME SRC = 'http://cdn.test/'>" => "mixed_content",
     "<embed src=http://cdn.test/a.swf>" => "mixed_content", "<link rel=stylesheet href=http://cdn.test/a.css>" => "mixed_content",
     "<object data='http://cdn.test/a'>" => "mixed_content", "<img src=\"http://cdn.test/a.png\">" => "mixed_passive",
     "<VIDEO SRC=HTTP://CDN.TEST/a.mp4>" => "mixed_passive",
    }.each { |tag, code| body_codes(tag).map(&.[0]).should contain(code), tag }
  end

  it "indexes a message handler's data under every event name" do
    Passive::JsScan::MESSAGE_VARS.each do |name|
      lead = "var a = 1; el.innerHTML = "
      spans = Passive::JsScan.source_spans("#{lead}#{name}.data;")
      spans.map(&.[1]).should eq([Passive::JsScan::MESSAGE_DATA])
      spans[0][0].should eq([{lead.size, lead.size + name.size + 5}])
    end
    Passive::JsScan.source_spans("xe.data; e.dataset; name.data").should be_empty
  end
end
