require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private alias Lfi = Gori::Probe::Active::LfiParamTraversal
private alias Options = Gori::Probe::Active::Options

private TEXT   = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n"
private PASSWD = "##\n# User Database\n##\nnobody:*:-2:-2::/var/empty:/usr/bin/false\nroot:*:0:0:System:/var/root:/bin/sh\n"

private def flow(store, target : String, body = "the manual", **kw)
  probe_capture_flow(store, TEXT, **kw, target: target, content_type: "text/plain", body: body)
end

private def reply(status : Int32, body : String) : Gori::Repeater::Result
  Gori::Repeater::Result.new("HTTP/1.1 #{status} X\r\n\r\n".to_slice, body.to_slice, nil, 1_i64)
end

private def lines(plan) : Array(String)
  ([plan.request] + plan.followups).map { |b| String.new(b).lines.first.split(' ')[1] }
end

describe Lfi do
  # `open(BASE + "x/../docs/a.pdf")` is ENOENT on a real filesystem: `x` has to exist.
  it "folds through the value's own first directory, which exists" do
    with_store do |store|
      rule = Lfi.new
      sent = lines(rule.plan(flow(store, "/f?file=docs/a.pdf")).not_nil!)
      # Last, a climb past any document root: a server that drops what climbs out answers it too.
      sent.pop.should eq("/f?file=docs/#{Array.new(8, "%2e%2e").join('/')}/docs/a.pdf")
      sent.pop.should start_with("/f?file=docs/a.pdf&__gori_cache_bust=")
      sent.should eq(
        ["/f?file=docs/../docs/a.pdf", "/f?file=docs/%2e%2e/docs/a.pdf", "/f?file=docs/zzznope/docs/a.pdf",
         "/f?file=docs/zzzgone/docs/a.pdf", "/f?file=docs/a.pdf"])
      lines(rule.plan(flow(store, "/f?file=/srv/www/a.pdf")).not_nil!).first(2).should eq(
        ["/f?file=/srv/../srv/www/a.pdf", "/f?file=/srv/%2e%2e/srv/www/a.pdf"])
      lines(rule.plan(flow(store, "/f?file=a.pdf")).not_nil!)[0].should eq("/f?file=x/../a.pdf")
    end
  end

  it "takes the parameter that names a file, not the first one with a slash" do
    with_store do |store|
      name = ->(target : String) { Lfi.new.plan(flow(store, target)).try(&.params.first.name) }
      name.call("/f?back=/list&file=docs/a.pdf").should eq("file")
      name.call("/f?back=/list&src=a.pdf").should eq("src")
      name.call("/f?back=/list&next=/a").should eq("back")
      {"tz=Asia/Seoul", "tz=America/Argentina/Ushuaia", "accept=image/png", "from=12/24/2026", "day=2026/12/24",
       "sig=k3/Zp9aB7cD2eF4g==", "ref=https://acme.test/docs/index.html"}.each { |pair| name.call("/f?#{pair}").should be_nil, pair }
      # None of them takes the slot of the parameter behind it, and neither does a token.
      {"day=2026/12/24", "sig=k3/Zp9aB7cD2eF4g==", "ref=https://acme.test/docs/index.html", "csrf_token=aZ/9bY8cX7dW6eV5fU",
       "__VIEWSTATE=/wEPDwUKLTU0OTg0"}.each { |pair| name.call("/f?#{pair}&view=reports/2026").should eq("view"), pair }
      name.call("/f?path=2026/12/report").should eq("path")
      name.call("/f?src=file:///srv/www/a.pdf").should eq("src")
      name.call("/f?img=image/logo.png").should eq("img")
      name.call("/f?view=text/intro").should eq("view")
      # A flag under a name that says file.
      name.call("/f?name=reports/q1.pdf&download=true").should eq("name")
      name.call("/f?view=pages/home.html&sort=name&dir=asc").should eq("view")
    end
  end

  it "does not let a bare file name stand for a value with a directory" do
    with_store do |store|
      bare, dir = flow(store, "/f?file=a.pdf"), flow(store, "/f?file=docs/a.pdf")
      rule = Lfi.new
      rule.dedup_key(bare).should_not eq(rule.dedup_key(dir))
      {bare, dir}.each { |d| rule.dedup_key(d).should eq(rule.plan(d).not_nil!.dedup_key) }
      rule.limits(bare, Options::DEFAULT).not_nil!.should contain("/etc/passwd")
      rule.limits(dir, Options::DEFAULT).should be_nil
    end
  end

  it "folds a JSON value too, by replacing it" do
    with_store do |store|
      body = %({"file":"docs/a.pdf"})
      detail = flow(store, "/f", method: "POST", req_body: body,
        req_headers: "Content-Type: application/json\r\nContent-Length: #{body.bytesize}\r\n")
      plan = Lfi.new.plan(detail, Options.new(allow_unsafe: true)).not_nil!
      sent = String.new(plan.request).partition("\r\n\r\n")[2]
      JSON.parse(sent)["file"].as_s.should eq("docs/../docs/a.pdf")
    end
  end

  # No server percent-decodes a part of a form.
  it "folds a multipart value by its text" do
    with_store do |store|
      body = "--B1\r\nContent-Disposition: form-data; name=\"file\"\r\n\r\ndocs/a.pdf\r\n--B1--\r\n"
      detail = flow(store, "/f", method: "POST", req_body: body,
        req_headers: "Content-Type: multipart/form-data; boundary=B1\r\nContent-Length: #{body.bytesize}\r\n")
      plan = Lfi.new.plan(detail, Options.new(allow_unsafe: true)).not_nil!
      String.new(plan.request).should contain("\r\n\r\ndocs/../docs/a.pdf\r\n--B1--")
    end
  end

  it "asks for /etc/passwd under aggressive only, and reports it as a read outside the directory" do
    with_store do |store|
      detail = flow(store, "/f?file=a.pdf")
      rule = Lfi.new
      lines(rule.plan(detail).not_nil!).any?(&.includes?("passwd")).should be_false
      plan = rule.plan(detail, Options.new(allow_unsafe: true, aggressive: true)).not_nil!
      sent = lines(plan)
      sent[2].should eq("/f?file=#{"../" * 8}etc/passwd")
      sent[4].should eq("/f?file=/etc/passwd")
      miss = reply(404, "no such file")
      det = rule.detections_all(plan, [miss, miss, miss, miss, reply(200, PASSWD)], detail)
      det.map(&.severity).should eq([Gori::Store::Severity::Critical])
      # Wherever the page puts it, but not the tail of another name.
      ["<pre>#{PASSWD.lines.last}</pre>", {content: PASSWD}.to_json, {content: PASSWD.lines.last}.to_json].each do |body|
        rule.detections_all(plan, [miss, miss, miss, miss, reply(200, body)], detail).size.should eq(1), body
      end
      rule.detections_all(plan, [miss, miss, miss, miss, reply(200, "chroot:x:0:0:")], detail).should be_empty
      det[0].leg.should eq(4)
      det[0].evidence.not_nil!.should contain("absolute path")
      rule.detections_all(plan, [miss] * 8, detail).should be_empty
      # A page that already shows such a line proves nothing by showing it again.
      shown = flow(store, "/g?file=a.pdf", PASSWD)
      rule.detections_all(plan, [miss, miss, miss, reply(200, PASSWD), miss], shown).should be_empty
    end
  end

  # A refused fold drops the controls, never the passwd reads that sit before them.
  it "stops before the controls when no fold was served, after the passwd reads under aggressive" do
    with_store do |store|
      detail = flow(store, "/f?file=a.pdf")
      rule = Lfi.new
      miss = reply(404, "no such file")
      { {Options::DEFAULT, 2}, {Options.new(allow_unsafe: true, aggressive: true), 5} }.each do |opts, sent|
        origin = ProbeSimOrigin.new(->(_req : String) { {"404 Not Found", "", "no such file"} })
        probe_run_only("lfi_param_traversal", detail, origin, opts).should be_empty
        origin.wire.size.should eq(sent)
      end
      # The passwd reads belong to AGGRESSIVE: a control that prints the file is not one.
      plan = rule.plan(detail).not_nil!
      rule.detections_all(plan, [miss, miss, reply(200, PASSWD), miss, miss], detail).should be_empty
    end
  end

  it "does not report a page that prints a value with a directory, whatever it is" do
    with_store do |store|
      page = ->(value : String) { reply(200, "<p>You asked for #{value}</p>") }
      detail = flow(store, "/p?file=docs/a.pdf", "<p>You asked for docs/a.pdf</p>")
      rule = Lfi.new
      plan = rule.plan(detail).not_nil!
      results = lines(plan).map { |line| page.call(URI.decode_www_form(line.partition("file=")[2])) }
      rule.detections_all(plan, results, detail).should be_empty
    end
  end

  # The kernel stops at `/` too, so a climb says nothing about an absolute value.
  it "tells a read of any absolute path from a page tree by /proc/self/root" do
    with_store do |store|
      serve = ->(root : String, linux : Bool) do
        ProbeSimOrigin.new(->(req : String) {
          file = URI::Params.parse(req.lines.first.split(' ')[1].partition('?')[2])["file"]
          path = Path.posix("/#{file}").normalize.to_s
          path = path.lchop("/proc/self/root") if linux && root.empty?
          found = !file.includes?("zzz") && "#{root}#{path}" == "/srv/app/docs/a.pdf"
          found ? {"200 OK", "Content-Type: text/plain\r\n", "the manual"} : {"404 Not Found", "", "no such file"}
        })
      end
      system, page = flow(store, "/f?file=/srv/app/docs/a.pdf"), flow(store, "/f?file=%2Fdocs%2Fa.pdf")
      lines(Lfi.new.plan(page).not_nil!).last.should eq("/f?file=/proc/self/root%2Fdocs%2Fa.pdf")
      any = probe_run_only("lfi_param_traversal", system, serve.call("", true))
      any.map { |d| {d.severity, d.leg} }.should eq([{Gori::Store::Severity::High, 6}])
      probe_run_only("lfi_param_traversal", system, serve.call("", false)).map(&.severity).should eq([Gori::Store::Severity::Medium])
      # The same page tree under a root of its own answers every fold, and is no finding.
      probe_run_only("lfi_param_traversal", page, serve.call("/srv/app", true)).should be_empty
      Lfi.new.limits(system, Options::DEFAULT).should be_nil
      Lfi.new.limits(page, Options::DEFAULT).not_nil!.should contain("Linux")
      ["/srv/a.pdf", "%2Fvar%2Fa.pdf", "/home/bob/a.txt", "\\/opt\\/a"].each { |v| Lfi::SYSTEM_DIR.matches?(v).should be_true, v }
      ["/home/news.html", "/docs/a.pdf", "srv/app/a.pdf", "/variant/a"].each { |v| Lfi::SYSTEM_DIR.matches?(v).should be_false, v }
    end
  end

  # `?page=en/home` picked by its first segment never touches a path. The control shares that
  # segment, so it gets the same page and nothing is reported.
  it "does not report a router that reads only the first segment" do
    with_store do |store|
      detail = flow(store, "/p?page=en/home", "welcome")
      rule = Lfi.new
      plan = rule.plan(detail).not_nil!
      results = lines(plan).map { |line| line.partition("page=")[2].starts_with?("en/") ? reply(200, "welcome") : reply(404, "no") }
      rule.detections_all(plan, results, detail).should be_empty
    end
  end

  # `include "pages/" . $_GET["page"] . ".php"`, where PHP folds the path before it opens the file.
  it "takes the word a PHP front controller includes" do
    with_store do |store|
      name = ->(target : String) { Lfi.new.plan(flow(store, target)).try(&.params.first.name) }
      name.call("/index.php?page=about").should eq("page")
      name.call("/?view=home").should eq("view")
      name.call("/index.php?lang=en").should eq("lang")
      {"/list?page=about", "/index.php?page=2", "/?lang=en", "/?sort=name", "/index.php?q=lamp"}.each { |target| name.call(target).should be_nil, target }
      # Behind a parameter that names a file whatever the page is.
      name.call("/index.php?lang=en&file=report").should eq("file")
      name.call("/view.php?page=home&template=report").should eq("template")

      detail = flow(store, "/index.php?page=about", "about us")
      serve = ->(open : String -> String?) {
        ProbeSimOrigin.new(->(req : String) {
          page = URI::Params.parse(req.lines.first.split(' ')[1].partition('?')[2])["page"]
          open.call(page).try { |body| {"200 OK", "Content-Type: text/plain\r\n", body} } || {"500 Internal Server Error", "", "failed to open stream"}
        })
      }
      included = serve.call(->(page : String) : String? { "about us" if Path.posix("pages/#{page}").normalize.to_s == "pages/about" })
      probe_run_only("lfi_param_traversal", detail, included).size.should eq(1)
      # A list of pages with a default, and one that looks at the last segment only.
      listed = serve.call(->(page : String) : String? { page.in?("about", "contact") ? "about us" : "welcome" })
      probe_run_only("lfi_param_traversal", detail, listed).should be_empty
      based = serve.call(->(page : String) : String? { page.split('/').last == "about" ? "about us" : "welcome" })
      probe_run_only("lfi_param_traversal", detail, based).should be_empty
    end
  end
end
