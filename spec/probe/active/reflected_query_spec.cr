require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private alias A = Gori::Probe::Active
private ID = "reflected_query"

private HTML_HEAD = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n"

private def query_of(req : String) : String
  req.lines.first.split(' ')[1].partition('?')[2]
end

describe A::ReflectedQuery do
  rule = A::ReflectedQuery.new

  it "flags a canonical link that prints the decoded query" do
    with_store do |store|
      flow = probe_capture_flow(store, HTML_HEAD, target: "/news", body: %q(<link rel=canonical href="https://acme.test/news">))
      origin = ProbeSimOrigin.new(->(req : String) {
        {"200 OK", "Content-Type: text/html\r\n", %(<link rel=canonical href="https://acme.test/news?#{URI.decode(query_of(req))}">)}
      })
      dets = probe_run_only(ID, flow, origin)
      dets.map(&.code).should eq(["reflected_param"])
      dets.first.severity.should be >= Gori::Store::Severity::Medium
      origin.wire.size.should eq(1)
    end
  end

  it "asks for an end tag where a script prints the query" do
    with_store do |store|
      flow = probe_capture_flow(store, HTML_HEAD, target: "/news", body: %q(<a href="/news">))
      {true, false}.each do |escapes|
        origin = ProbeSimOrigin.new(->(req : String) {
          json = URI.decode(query_of(req)).to_json
          {"200 OK", "Content-Type: text/html\r\n", "<script>var q = #{escapes ? json.gsub("/", "\\/") : json};</script>"}
        })
        probe_run_only(ID, flow, origin).size.should eq(escapes ? 0 : 1)
        origin.wire.size.should eq(2)
      end
    end
  end

  it "asks about one article of a blog, a slash behind its title or none" do
    with_store do |store|
      key = ->(target : String) { rule.dedup_key(probe_capture_flow(store, HTML_HEAD, target: target, body: "<a href=#{target}>")).not_nil! }
      key.call("/blog/my-first-long-post/").should eq(key.call("/blog/another-very-long-post/"))
      key.call("/blog/my-first-long-post").should eq(key.call("/blog/another-very-long-post"))
      key.call("/blog/").should_not eq(key.call("/news/"))
      key.call("/").should_not eq(key.call("/blog/"))
    end
  end

  it "does not report the query repeated as it was sent, or escaped" do
    with_store do |store|
      flow = probe_capture_flow(store, HTML_HEAD, target: "/news", body: %q(<a href="/news">))
      [->(q : String) { q }, ->(q : String) { HTML.escape(URI.decode(q)) }].each do |show|
        origin = ProbeSimOrigin.new(->(req : String) { {"200 OK", "Content-Type: text/html\r\n", %(<a href="/news?#{show.call(query_of(req))}">)} })
        probe_run_only(ID, flow, origin).should be_empty
        origin.wire.size.should eq(1)
      end
    end
  end

  it "asks only where a page prints its address or a link that is a query, once per route" do
    with_store do |store|
      flow = ->(target : String, body : String) { probe_capture_flow(store, HTML_HEAD, target: target, body: body) }
      asked = [flow.call("/", "<p>home</p>"), flow.call("/news", %q(<a href="?lang=ko">)), flow.call("/a/news", "<a href=/a/news>"),
               flow.call("/cart", "<form action=cart>"), flow.call("/news", "<a href=?lang=en>")]
      asked.each { |detail| rule.dedup_key(detail).should eq(rule.plan(detail).not_nil!.dedup_key) }
      [flow.call("/news", "<p>nothing</p>"), flow.call("/news?x=1", "<a href=/news>"),
       probe_capture_flow(store, HTML_HEAD, target: "/news", body: "<a href=/news>", method: "POST"),
       probe_capture_flow(store, HTML_HEAD, target: "/news", body: "/news", content_type: "application/json")].each do |detail|
        rule.dedup_key(detail).should be_nil
        rule.plan(detail).should be_nil
      end
      [{"/p", "<p>hello</p>"}, {"/en", "<link href=\"/english.css\">"}].each { |(path, body)| rule.dedup_key(flow.call(path, body)).should be_nil }
      post = ->(slug : String) { rule.dedup_key(flow.call("/blog/#{slug}", "/blog/#{slug}")) }
      post.call("edit-user-profile.php").should_not eq(post.call("list-all-orders.php"))
      post.call("how-to-tie-a-knot").should eq(post.call("ten-more-good-knots"))
      post.call("about").should_not eq(post.call("contact"))
    end
  end
end
