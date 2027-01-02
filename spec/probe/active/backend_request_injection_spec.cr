require "html"
require "json"
require "uri"
require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private alias A = Gori::Probe::Active
private ID = "backend_request_injection"

private alias Answer = {String, String, String}

private JSON_CT = "Content-Type: application/json\r\n"
private USERS   = {"7" => "alice, two notebooks and a desk lamp", "8" => "bob, a red bicycle and a helmet"}
private NOBODY  = {"404 Not Found", JSON_CT, %({"error":"no such user"})}

private def user(id : String?) : Answer
  (text = USERS[id]?) ? {"200 OK", JSON_CT, {user: text}.to_json} : NOBODY
end

# The internal service: it reads a URL as any server does, and ignores what it does not know.
private def service(url : String) : Answer
  path, _, query = url.partition('#')[0].partition('?')
  params = URI::Params.parse(query)
  path = Path.posix(path).normalize.to_s
  if path == "/lookup"
    # A second value overrides the first one, and `full` has to be there.
    return {"400 Bad Request", JSON_CT, %({"error":"full is required"})} if params["full"]? != "1"
    return user(params.fetch_all("id").last?)
  end
  return NOBODY unless path.starts_with?("/users/")
  id, _, rest = path.lchop("/users/").partition('/')
  return {"200 OK", JSON_CT, %({"orders":[1042,1077],"of":"#{id}"})} if rest == "orders" && USERS.has_key?(id)
  user(path.lchop("/users/"))
end

private record Asked, path : String, params : URI::Params, body : String do
  def id : String
    params["id"]? || ""
  end
end

# An application that decodes the request and answers with what `app` returns.
private def app(&app : Asked -> Answer)
  ProbeSimOrigin.new(->(req : String) {
    head, _, body = req.partition("\r\n\r\n")
    path, _, query = head.lines.first.split(' ')[1].partition('?')
    app.call(Asked.new(URI.decode(path), URI::Params.parse(query), body))
  })
end

private def flow(store, target = "/api/user?id=7", *, method = "GET", status = 200, body : String? = nil, type = "application/json")
  probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", target: target, method: method, status: status, content_type: type,
    req_headers: body ? "Content-Type: application/json\r\nContent-Length: #{body.bytesize}\r\n" : "", req_body: body)
end

private def run(origin, target = "/api/user?id=7", opts = A::Options::DEFAULT, **kw) : Array(Gori::Probe::Detection)
  out = [] of Gori::Probe::Detection
  with_store { |store| out = probe_run_only(ID, flow(store, target, **kw), origin, opts) }
  out
end

describe A::BackendRequestInjection do
  rule = A::BackendRequestInjection.new

  describe "flags" do
    it "a value pasted into the query of a backend request" do
      origin = app { |r| service("/lookup?id=#{r.id}&full=1") }
      d = run(origin).first
      d.code.should eq(ID)
      d.severity.should eq(Gori::Store::Severity::Medium)
      d.evidence.should eq("query param `id` (& adds a parameter)")
      d.leg.should eq(3)
      String.new(d.proof.not_nil!.request).should match(/\?id=7%26gq[0-9a-f]{8}%3D1 HTTP/)
      # Captured and its quotes, then `&` and `!`, `x` and `&`, `&` and `-`, and the captured request three times.
      origin.wire.size.should eq(11)
      origin.wire.uniq.size.should eq(11)
    end

    it "a value pasted into the path of one" do
      origin = app { |r| service("/users/#{r.id}") }
      d = run(origin).first
      d.evidence.should eq("query param `id` (# and ? end the path)")
      d.leg.should eq(9)
      origin.wire.size.should eq(12)
    end

    it "a value pasted inside the path of one" do
      origin = app { |r| service("/users/#{r.id}/orders") }
      d = run(origin).first
      d.evidence.should eq("query param `id` (/. is resolved as a path)")
      d.leg.should eq(15)
      String.new(d.proof.not_nil!.request).should start_with("GET /api/user?id=7%2F. HTTP")
      origin.wire.size.should eq(13)
    end

    # The quotes say that nothing reads the value, and the inert text says that something does.
    it "one whose quotes are taken out" do
      {->(id : String) { service("/lookup?id=#{id}&full=1") } => {"& adds a parameter", 12},
       ->(id : String) { service("/users/#{id}") }            => {"# and ? end the path", 13},
       ->(id : String) { service("/users/#{id}/orders") }     => {"/. is resolved as a path", 14}}.each do |backend, (context, sent)|
        origin = app { |r| backend.call(r.id.delete(%('"))) }
        run(origin).first.evidence.should eq("query param `id` (#{context})")
        origin.wire.size.should eq(sent)
      end
    end

    # `!` is nothing to a service that reads the number, and `&`, `#` and `?` are refused in front of it.
    it "one inside a path where only the number is read" do
      origin = app do |r|
        next {"400 Bad Request", "", "invalid"} if r.id.matches?(/[&#?]/)
        path = Path.posix("/users/#{r.id}/orders").normalize.to_s
        path.match(/\A\/users\/(\d+)[^\/]*\/orders\z/).try { |m| user(m[1]) } || NOBODY
      end
      run(origin).first.evidence.should eq("query param `id` (/. is resolved as a path)")
    end

    it "one whose first inert text got no answer of the application" do
      n = 0
      origin = app { |r| (n += 1) == 3 ? {"503 Service Unavailable", "", "busy"} : service("/lookup?id=#{r.id.delete(%('"))}&full=1") }
      run(origin).size.should eq(1)
    end

    it "one behind a gateway that answers 502, or that names the value it did not find" do
      origin = app do |r|
        status, type, body = service("/lookup?id=#{r.id}&full=1")
        status == "200 OK" ? {status, type, body} : {"502 Bad Gateway", "", "bad gateway"}
      end
      run(origin).size.should eq(1)
      origin = app do |r|
        status, type, body = service("/users/#{r.id}/orders")
        status == "200 OK" ? {status, type, body} : {status, type, %({"error":"no orders for #{r.id}"})}
      end
      run(origin).size.should eq(1)
    end

    it "one inside a path whose value has a dot" do
      {"alice@acme.test", "john.smith", "acme.com", "v1.beta", "me@acme.md"}.each do |id|
        origin = app { |r| Path.posix("/users/#{r.id}/orders").normalize.to_s == "/users/#{id}/orders" ? user("7") : NOBODY }
        run(origin, "/api/user?id=#{id}").first.evidence.should eq("query param `id` (/. is resolved as a path)")
      end
    end

    it "one behind a service that has another answer to an unknown route than to an unknown record" do
      origin = app do |r|
        path = "/users/#{r.id}".partition(/[?#]/)[0]
        id = path.lchop("/users/")
        next {"404 Not Found", "", "no such route"} if id.includes?('/')
        USERS.has_key?(id) ? user(id) : {"200 OK", JSON_CT, "[]"}
      end
      run(origin).size.should eq(1)
    end

    it "one in front of which an unknown parameter is refused" do
      origin = app { |r| r.params.any? { |(name, _)| name != "id" } ? {"400 Bad Request", "", "unknown parameter"} : service("/users/#{r.id}") }
      run(origin).size.should eq(1)
    end

    it "an id at the end of the path" do
      origin = app { |r| service("/users/#{r.path.rpartition('/')[2]}?full=1") }
      d = run(origin, "/api/users/7?tab=orders").first
      d.evidence.should eq("path segment `7` (# and ? end the path)")
      String.new(d.proof.not_nil!.request).should match(%r{\AGET /api/users/7%23gq[0-9a-f]{8}%3D1\?tab=orders HTTP})
    end

    # A site draws "not found" in the same frame, with a 200.
    it "one whose record that is not there is a message in a long page" do
      frame = (1..80).map { |i| "<li class=nav>Section #{%w[alpine birch cedar dogwood elm fir][i % 6]} guide and price list</li>" }.join
      site = ->(answer : Answer) {
        shown = answer[0] == "200 OK" ? "<h1>#{answer[2].gsub(/[{}"\[\]]/, " ")}</h1><p>delivered to the front door, paid by card</p>" : "<p class=alert>We could not find it</p>"
        {"200 OK", "Content-Type: text/html\r\n", "<html><ul>#{frame}</ul>#{shown}</html>"}
      }
      {"/lookup?id=%s&full=1" => "&", "/users/%s" => "#", "/users/%s/orders" => "/."}.each do |url, delimiter|
        hits = run(app { |r| site.call(service(url.sub("%s", r.id))) })
        hits.size.should eq(1), url
        hits[0].evidence.not_nil!.should contain("(#{delimiter} ")
      end
      run(app { |r| site.call(user(r.id)) }).should be_empty
    end

    # The quotes get the right record then, without the mark of the value, and so does a delimiter.
    it "one whose quotes are taken out, in a page that marks the value" do
      frame = (1..80).map { |i| "<li class=nav>Section #{%w[alpine birch cedar dogwood elm fir][i % 6]} guide and price list</li>" }.join
      {"", frame}.each do |nav|
        origin = app do |r|
          status, _, body = service("/users/#{r.id.delete(%('"))}")
          tabs = {"7", "8"}.map { |id| %(<a#{" class=active" if id == r.id}>#{id}</a>) }.join
          {status, "Content-Type: text/html\r\n", status == "200 OK" ? "<html>#{nav}#{tabs}<p>#{body}</p></html>" : "<h1>Not found</h1>"}
        end
        run(origin).map(&.evidence).should eq(["query param `id` (# and ? end the path)"])
      end
    end

    # `/-` and `/.` are what the rule sends.
    it "one whose page prints the value, and has the characters of a path itself" do
      {"tolerance +/- 5 percent", %(<a href="/.">top</a>), "GNU/- tools"}.each do |text|
        origin = app do |r|
          status, _, body = service("/users/#{r.id}")
          {status, "Content-Type: text/html\r\n", "<html><p>You asked for #{HTML.escape(r.id)}</p><p>#{text}</p><p>#{body}</p></html>"}
        end
        run(origin).size.should eq(1), text
      end
    end

    it "one of several parameters, and a JSON field under unsafe" do
      origin = app { |r| r.params["lang"]? == "en" ? service("/users/#{r.id}") : {"400 Bad Request", "", "lang"} }
      run(origin, "/api/user?lang=en&id=7&v=2").first.evidence.should eq("query param `id` (# and ? end the path)")
      origin = app { |r| service("/lookup?id=#{JSON.parse(r.body)["id"]}&full=1") }
      run(origin, "/api/user", method: "POST", body: %({"id":7})).should be_empty
      origin.wire.should be_empty
      d = run(origin, "/api/user", A::Options.new(allow_unsafe: true), method: "POST", body: %({"id":7})).first
      d.evidence.should eq("json param `id` (& adds a parameter)")
    end

    it "one whose page prints the value it was sent, or changes a word every time" do
      origin = app do |r|
        status, type, body = service("/lookup?id=#{r.id}&full=1")
        {status, type, "<title>#{HTML.escape(r.id)}</title><a href=\"/login?next=%2Fapi%3Fid%3D#{URI.encode_www_form(r.id)}\">#{body}</a>"}
      end
      run(origin).size.should eq(1)
      n = 0
      origin = app do |r|
        status, type, body = service("/lookup?id=#{r.id}&full=1")
        {status, type, "#{body} #{"a sentence of the page that stays as it is, " * 20} rendered in #{n += 1} ms"}
      end
      run(origin).size.should eq(1)
    end
  end

  describe "stays silent on" do
    it "a value that is data, whatever is behind it" do
      sent = [] of Int32
      {
        "a lookup"                  => app { |r| user(r.id) },
        "an encoded one"            => app { |r| service("/lookup?id=#{URI.encode_www_form(r.id)}&full=1") },
        "a parameter nobody reads"  => app { |_| user("7") },
        "a number read off it"      => app { |r| user(r.id.to_i?(strict: false).to_s) },
        "one stripped"              => app { |r| user(r.id.gsub(/[^0-9a-z]/, "")) },
        "one cut at any sign"       => app { |r| user(r.id[/\A\w+/]) },
        "one split at a question"   => app { |r| user(r.id.partition('?')[0]) },
        "one split at a hash"       => app { |r| user(r.id.partition('#')[0]) },
        "a MySQL comment"           => app { |r| r.id =~ /\A(\d+)(#.*)?\z/ ? user($1) : {"500 Error", "", "SQL syntax"} },
        "a name cleaned of signs"   => app { |r| user(r.id.gsub(/[^\w-]/, "")) },
        "one without dots, slashes" => app { |r| user(r.id.gsub(/[.\/]/, "")) },
        "one kept to a few signs"   => app { |r| user(r.id.gsub(/[^\w\s,-]/, "")) },
        "one with its end cut off"  => app { |r| user(r.id.rstrip("/.")) },
        "a date that takes signs"   => app { |r| r.id =~ /\A(\d+)(?:\/[.,]+)*\z/ ? user($1) : NOBODY },
        "a host name read off it"   => app { |r| r.id.matches?(/[!]|\Ax/) ? NOBODY : user(r.id[/\A[^\/?#]+/]) },
        "a file name kept as it is" => app { |r| r.id.in?("7", "7.") ? user("7") : NOBODY },
        "a page for every path"     => app { |_| {"200 OK", "Content-Type: text/html\r\n", "<div id=root></div>"} },
      }.each do |what, origin|
        fail(what) unless run(origin).empty? && run(origin, "/api/users/7").empty?
        sent << origin.wire.size
      end
      # Five for the value of one parameter that is looked up, more where one delimiter is no part of it.
      sent.max.should be <= 15
      app = app { |r| user(r.id) }
      run(app)
      app.wire.size.should eq(5)
      # Three where nothing reads it.
      app = app { |_| user("7") }
      run(app)
      app.wire.size.should eq(3)
    end

    it "a page that prints the value and does nothing else with it" do
      {
        ->(s : String) { HTML.escape(s) },
        ->(s : String) { URI.encode_www_form(s) },
        ->(s : String) { URI.encode_www_form(URI.encode_www_form(s)) },
        ->(s : String) { s.gsub("&", "\\u0026").gsub("=", "\\u003d") },
        ->(s : String) { s.gsub(/[^a-z0-9]+/i, "-") },
        ->(s : String) { s.upcase },
      }.each do |spell|
        run(app { |r| {"200 OK", "Content-Type: text/html\r\n", "<p>No results for #{spell.call(r.id)}</p>"} }).should be_empty
      end
    end

    it "a page that names it, with the one request, also where JSON has a backslash in front" do
      {"/", "\\/", "%2F", "&#x2F;"}.each do |slash|
        origin = app { |r| {"200 OK", JSON_CT, %({"filter":"#{r.id.delete("'\"").gsub("/", slash)}","items":["lamp","desk"]})} }
        run(origin).should be_empty
        origin.wire.size.should eq(3), slash
      end
    end

    # The captured request, the quotes, and one of each kind that a limiter turned down.
    it "a parameter that a limiter stands in front of from then on" do
      sent = 0
      origin = app { |_| (sent += 1) > 2 ? {"429 Too Many Requests", "", "slow down"} : user("7") }
      run(origin).should be_empty
      origin.wire.size.should eq(4)
    end

    it "a filter that lets one of the characters through" do
      # Marks are refused and `&` is not, and nothing reads the value.
      run(app { |r| r.id.matches?(/\A[\w&=#?.\/]*\z/) ? user("7") : {"403 Forbidden", "", "blocked"} }).should be_empty
      # The same on a parameter that is looked up.
      run(app { |r| r.id.matches?(/\A[\w&=#?]*\z/) ? user(r.id) : {"403 Forbidden", "", "blocked"} }).should be_empty
      # The other way round, a limiter that strikes the odd legs once.
      n = 0
      run(app { |_| (n += 1) == 3 ? {"429 Too Many Requests", "", ""} : user("7") }).should be_empty
      n = 0
      run(app { |_| (n += 1) == 3 ? {"500 Error", "", ""} : user("7") }).should be_empty
    end

    it "an endpoint that alternates by itself" do
      (2..6).each do |nodes|
        nodes.times do |bad|
          { {"200 OK", "", "another build of the same application"}, {"500 Error", "", ""}, {"404 Not Found", "", ""} }.each do |other|
            n = -1
            origin = app { |_| (n += 1) % nodes == bad ? other : user("7") }
            run(origin, "/api/user?id=7&a=1&b=2").should be_empty
          end
        end
      end
    end

    it "a file that is looked up in its directory" do
      {"report.pdf", "backup.7z", "photo.JPG", "page.tpl", "setup.exe", "team.ics"}.each do |name|
        files = app { |r| Path.posix(r.params["file"]).normalize.to_s == name ? {"200 OK", "", "the report"} : NOBODY }
        run(files, "/get?file=#{name}").should be_empty
      end
    end

    # The id moves the SimHash by a few bits as luck has it, and leaves the shape.
    it "a long page with an id of its own, where all that is asked gets one answer" do
      frame = (1..40).map { |i| "<li class=nav>Section #{%w[alpine birch cedar dogwood elm fir][i % 6]} guide and price list</li>" }.join
      rng = Random.new(11)
      {false, true}.each do |prints|
        150.times do
          origin = app do |r|
            shown = r.id == "7" ? "<h1>alice</h1><p>two notebooks and a desk lamp</p>" : "<p class=empty>We could not find anything for you</p>"
            {"200 OK", "Content-Type: text/html\r\n", "<ul>#{frame}</ul>#{"<p>Item #{HTML.escape(r.id)}</p>" if prints}#{shown}<small>Request id #{UUID.random(rng)}</small>"}
          end
          run(origin).should be_empty
        end
      end
    end

    it "a parameter that nothing reads, in three requests, whatever the page prints" do
      {->(s : String) { s }, ->(s : String) { HTML.escape(s) }, ->(s : String) { URI.encode_www_form(s) }}.each do |spell|
        origin = app { |r| {"200 OK", "Content-Type: text/html\r\n", "<link rel=canonical href='/api/user?id=#{spell.call(r.id)}'><p>lamps</p>"} }
        run(origin).should be_empty
        origin.wire.size.should eq(3)
      end
    end

    it "an endpoint that fails, or whose page is another one every time" do
      run(app { |_| {"503 Unavailable", "", ""} }).should be_empty
      words = %w[tea bicycle garden winter notebook pencil candle orange harbor violin]
      rng = Random.new(7)
      40.times do
        run(app { |_| {"200 OK", "", "<p>#{Array.new(12) { words.sample(rng) }.join(' ')}</p>"} }).should be_empty
      end
    end
  end

  describe "plans nothing for" do
    it "a value that is a URL, a path or a query, an answer that was no success, and a file" do
      with_store do |store|
        ["/go?next=https%3A%2F%2Fa.test%2F", "/go?next=/home", "/go?f=a%3D1%26b%3D2", "/go", "/users/me", "/users/7/", "/"].each do |target|
          rule.dedup_key(flow(store, target)).should be_nil
          rule.plan(flow(store, target)).should be_nil
        end
        rule.plan(flow(store, status: 404)).should be_nil
        rule.plan(flow(store, method: "HEAD")).should be_nil
        rule.plan(flow(store, "/img/20260102.png", type: "image/png")).should be_nil
      end
    end
  end

  it "asks once for a route, and keys the plan as dedup_key does" do
    with_store do |store|
      key = ->(target : String) { rule.dedup_key(flow(store, target)).not_nil! }
      key.call("/api/users/7").should eq(key.call("/api/users/8"))
      key.call("/api/users/7?tab=a").should eq(key.call("/api/users/8?tab=b"))
      key.call("/api/users/7").should_not eq(key.call("/api/users/7?tab=a"))
      key.call("/api/users?tab=a").should_not eq(key.call("/api/teams?tab=a"))
      ["/api/users/7", "/a?x=1&y=2", "/api/users/7?tab=a&b=2&c=3&d=4"].each do |target|
        [A::Options::DEFAULT, A::Options.new(aggressive: true)].each do |opts|
          f = flow(store, target)
          rule.dedup_key(f, opts).should eq(rule.plan(f, opts).not_nil!.dedup_key)
        end
      end
      rule.dedup_key(flow(store, "/users/me"), A::Options.new(aggressive: true)).should_not be_nil
    end
    rule.requests_per_flow.should eq(2..88)
  end

  it "keeps the bytes of the request it does not change" do
    with_store do |store|
      plan = rule.plan(flow(store, "/a/7?x=%41+b&flag&y=%ff")).not_nil!
      plan.params.map(&.name).should eq(["x", "y", "7"])
      # The quotes of both, then 22 requests for each target.
      String.new(plan.followups[2]).should match(/\AGET \/a\/7\?x=%41\+b%2Fgq\w+%3D1&flag&y=%ff HTTP/)
      String.new(plan.followups[3]).should match(/\AGET \/a\/7\?x=%41\+b%26gq\w+%3D1&flag&y=%ff HTTP/)
      String.new(plan.followups[2 + 2 * 22 + 7]).should match(/\AGET \/a\/7%23gq\w+%3D1\?x=%41\+b&flag&y=%ff HTTP/)
    end
  end

  it "reads a page of many KB in linear time" do
    big = "%2525&amp;#x26;" * 14_000
    start = Time.instant
    run(app { |r| {"200 OK", "", "#{big}#{r.id}"} }).should be_empty
    (Time.instant - start).should be < 3.seconds
  end
end
