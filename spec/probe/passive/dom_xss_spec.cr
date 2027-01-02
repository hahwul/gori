require "../../spec_helper"
require "../../support/probe_harness"

# --- file-local harness (mirrors spec/probe_spec.cr's private with_store/capture_flow/analyze) ---

# Insert a flow + response and return its full FlowDetail (what the analyzer feeds Passive).
private def capture_flow(store, resp_head : String = "HTTP/1.1 200 OK\r\n\r\n", *,
                         scheme = "https", host = "acme.test", target = "/", status = 200,
                         content_type : String? = "text/html", body : String? = nil,
                         method = "GET", req_headers = "", req_body : String? = nil) : Gori::Store::FlowDetail
  head = String.build do |io|
    io << method << " " << target << " HTTP/1.1\r\nHost: " << host << "\r\n" << req_headers << "\r\n"
  end
  req = Gori::Store::CapturedRequest.new(
    created_at: 1_000_i64, scheme: scheme, host: host, port: scheme == "https" ? 443 : 80,
    method: method, target: target, http_version: "HTTP/1.1",
    head: head.to_slice, body: req_body.try(&.to_slice), source: Gori::FlowSource::Kind::Proxy)
  id = store.insert_flow(req)
  store.update_response(Gori::Store::CapturedResponse.new(
    flow_id: id, status: status, head: resp_head.to_slice, body: body.try(&.to_slice),
    reason: "OK", content_type: content_type, duration_us: 1_i64))
  store.get_flow(id).not_nil!
end

# Run passive analysis on one flow and return ONLY the dom_xss detections.
private def dom(store, **kw) : Array(Gori::Probe::Detection)
  Gori::Probe::Passive.analyze(capture_flow(store, **kw)).select { |d| d.code == "dom_xss" }
end

# HTML page carrying an inline <script> body.
private def html_script(js : String) : String
  "<!doctype html><html><body><script>#{js}</script></body></html>"
end

describe Gori::Probe::Passive::DomXss do
  describe "#info" do
    it "declares the dom_xss rule under the client category" do
      info = Gori::Probe::Passive::DomXss.new.info
      info.id.should eq("dom_xss")
      info.category.should eq(Gori::Probe::Category::CLIENT)
    end
  end

  # (1) source flows into an HTML sink in ONE statement.
  describe "same-statement source → sink" do
    it "flags location.hash flowing into innerHTML (inline HTML script)" do
      with_store do |store|
        dets = dom(store, body: html_script("el.innerHTML = location.hash"))
        dets.size.should eq(1)
        d = dets.first
        d.code.should eq("dom_xss")
        d.category.should eq(Gori::Probe::Category::CLIENT)
        d.severity.should eq(Gori::Store::Severity::Medium)
        d.evidence.should eq("location.hash → innerHTML")
        d.title.should eq("Possible DOM-based XSS (innerHTML sink)")
        d.host.should eq("acme.test")
      end
    end

    # (2) application/javascript body: document.write(location.search).
    it "flags document.write(location.search) in a JavaScript response body" do
      with_store do |store|
        dets = dom(store, content_type: "application/javascript",
          body: "document.write(location.search)")
        dets.size.should eq(1)
        dets.first.evidence.should eq("location.search → document.write")
        dets.first.severity.should eq(Gori::Store::Severity::Medium)
      end
    end

    it "also accepts a text/ecmascript content-type as executable JS" do
      with_store do |store|
        dets = dom(store, content_type: "text/ecmascript",
          body: "eval(location.hash)")
        dets.size.should eq(1)
        dets.first.evidence.should eq("location.hash → eval")
      end
    end

    it "does not treat a JSON profile parameter as a JavaScript media type" do
      with_store do |store|
        dom(store, content_type: "application/json; profile=application/javascript",
          body: "eval(location.hash)").should be_empty
      end
    end

    it "correlates a source that appears BEFORE the sink in the same statement" do
      with_store do |store|
        dets = dom(store, body: html_script("$(location.hash).html(out)"))
        dets.size.should eq(1)
        dets.first.evidence.should eq("location.hash → jQuery.html()")
        # Which element it is says nothing about what goes into it.
        dom(store, body: html_script("document.getElementById(location.hash).innerHTML = out")).should be_empty
      end
    end

    it "treats outerHTML and the += form as the innerHTML sink" do
      with_store do |store|
        dom(store, body: html_script("el.outerHTML = location.hash"))
          .map(&.evidence).should eq(["location.hash → innerHTML"])
        dom(store, body: html_script("el.innerHTML += location.hash"))
          .map(&.evidence).should eq(["location.hash → innerHTML"])
      end
    end
  end

  # (3) dedup: one detection per distinct source→sink SHAPE per host.
  describe "per-host dedup by source→sink shape" do
    it "collapses two identical innerHTML=location.hash into one detection" do
      with_store do |store|
        body = "<html><body>" \
               "<script>a.innerHTML = location.hash</script>" \
               "<script>b.innerHTML = location.hash</script>" \
               "</body></html>"
        dets = dom(store, body: body)
        dets.size.should eq(1)
        dets.first.evidence.should eq("location.hash → innerHTML")
      end
    end

    it "keeps DISTINCT shapes as separate detections" do
      with_store do |store|
        body = "<html><body>" \
               "<script>el.innerHTML = location.hash</script>" \
               "<script>document.write(location.search)</script>" \
               "</body></html>"
        dets = dom(store, body: body)
        dets.compact_map(&.evidence).sort!.should eq([
          "location.hash → innerHTML",
          "location.search → document.write",
        ])
      end
    end
  end

  # (4) a bare sink with no source does NOT flag.
  describe "bare sink (no source)" do
    it "does not flag el.innerHTML = sanitize(x)" do
      with_store do |store|
        dom(store, body: html_script("el.innerHTML = sanitize(userInput)")).should be_empty
      end
    end

    it "does not flag document.write of a static string" do
      with_store do |store|
        dom(store, content_type: "application/javascript",
          body: "document.write(\"<b>static</b>\")").should be_empty
      end
    end

    it "does not flag an innerHTML == comparison (negative lookahead on '=')" do
      with_store do |store|
        # `innerHTML ==` is a read/compare, not an assignment sink: the (?!=) guard rejects it.
        dom(store, body: html_script("if (el.innerHTML == location.hash) { warn() }")).should be_empty
      end
    end

    it "does not flag an argument-less .html() (a getter, not a sink)" do
      with_store do |store|
        # `$(el).html()` READS markup. The sink needs something written INTO it, which is what
        # the (?!\)) guard asks for — the same read-vs-write distinction as innerHTML's (?!=).
        dom(store, body: html_script("var cur = location.hash + $('#out').html()")).should be_empty
      end
    end

    it "does not flag a URLSearchParams built from untainted input" do
      with_store do |store|
        # `URLSearchParams` was a source in its own right, so this benign, extremely common line
        # paired it with the `location assignment` sink. The identifier says nothing about where
        # the data came from; a genuinely tainted construction names its own source instead.
        dom(store, body: html_script("location.href = \"/x?\" + new URLSearchParams(form)")).should be_empty
      end
    end
  end

  # (5) source/sink only inside a string or comment does NOT flag (client_code is stripped).
  describe "string/comment noise is stripped" do
    it "does not flag a source→sink that lives in a // line comment" do
      with_store do |store|
        dom(store, body: html_script("// el.innerHTML = location.hash")).should be_empty
      end
    end

    it "does not flag a source→sink that lives in a /* block */ comment" do
      with_store do |store|
        dom(store, body: html_script("/* el.innerHTML = location.hash */")).should be_empty
      end
    end

    it "does not flag a source→sink that lives entirely inside a string literal" do
      with_store do |store|
        dom(store, body: html_script("var doc = \"el.innerHTML = location.hash\"")).should be_empty
      end
    end
  end

  # (6) template-literal sink: interpolation keeps the source as code.
  describe "template-literal sink" do
    it "flags innerHTML = `${location.hash}` (interpolated source survives strip)" do
      with_store do |store|
        dets = dom(store, body: html_script("el.innerHTML = `<p>${location.hash}</p>`"))
        dets.size.should eq(1)
        dets.first.evidence.should eq("location.hash → innerHTML")
      end
    end

    it "still flags an UNTERMINATED template literal without raising" do
      with_store do |store|
        # Truncated backtick string: the strip pass must not crash, and the interpolated
        # source is still recovered as code.
        dets = dom(store, content_type: "application/javascript",
          body: "el.innerHTML = `x${location.hash}")
        dets.map(&.evidence).should eq(["location.hash → innerHTML"])
      end
    end
  end

  # (7) every sink-kind evidence label resolves.
  describe "sink-kind labels" do
    cases = [
      {"el.insertAdjacentHTML('beforeend', location.hash)", "location.hash → insertAdjacentHTML"},
      {"document.writeln(location.search)", "location.search → document.write"},
      {"eval(location.hash)", "location.hash → eval"},
      {"new Function(location.hash)", "location.hash → Function"},
      {"setTimeout(location.hash, 10)", "location.hash → setTimeout/setInterval"},
      {"setInterval(location.hash, 10)", "location.hash → setTimeout/setInterval"},
      {"el.dangerouslySetInnerHTML = location.hash", "location.hash → dangerouslySetInnerHTML"},
      {"$('#out').html(location.hash)", "location.hash → jQuery.html()"},
      {"frame.srcdoc = location.hash", "location.hash → iframe.srcdoc"},
    ]

    cases.each do |(code, evidence)|
      it "labels #{evidence}" do
        with_store do |store|
          dets = dom(store, content_type: "application/javascript", body: code)
          dets.size.should eq(1)
          dets.first.evidence.should eq(evidence)
          dets.first.severity.should eq(Gori::Store::Severity::Medium)
        end
      end
    end
  end

  describe "postMessage data" do
    it "counts e.data only in a script that listens for messages" do
      with_store do |store|
        js = ->(code : String) { dom(store, content_type: "application/javascript", body: code).map(&.evidence) }
        js.call("window.addEventListener('message', (event) => { el.innerHTML = event.data })")
          .should eq(["postMessage data → innerHTML"])
        js.call("window.onmessage = function(e){ location.href = e.data.url }")
          .should eq(["postMessage data → location assignment"])
        # Whatever a minifier calls the event, inside the handler.
        js.call("window.addEventListener('message',function(t){n.innerHTML=t.data.html});")
          .should eq(["postMessage data → innerHTML"])
        js.call("window.addEventListener('message',(t=>{n.innerHTML=t.data.html}));").should eq(["postMessage data → innerHTML"])
        js.call("window.onmessage=t=>n.innerHTML=t.data;").should eq(["postMessage data → innerHTML"])
        js.call("window.addEventListener('message',t=>{go(t)});axios.get(u).then(t=>n.innerHTML=t.data)").should be_empty
        # An AJAX response and a jQuery event payload.
        js.call("axios.post('/api/checkout', x).then(e => window.location.href = e.data.url)").should be_empty
        js.call("$.ajax({success: function(msg){ $('#list').html(msg.data) }})").should be_empty
        # A socket, a feed or a worker answers the page itself.
        js.call("ws.onmessage = function(t){ n.innerHTML = t.data }").should be_empty
        js.call("socket.addEventListener('message', t => { n.innerHTML = t.data })").should be_empty
        js.call("w = new Worker('md.js'); w.onmessage = t => { n.innerHTML = t.data }").should be_empty
        # However many handlers come first.
        js.call("addEventListener('message',t=>{a(t.data)});" * 80 + "addEventListener('message',e=>{q.innerHTML=e.data});")
          .should eq(["postMessage data → innerHTML"])
      end
    end
  end

  # A source steers a navigation only where it can pick the scheme or the host.
  describe "navigation sinks" do
    [
      "window.location.href = window.location.href.split('?')[0]",
      "window.location = window.location.pathname",
      "location.href = location.pathname + '?page=' + n",
      "location.replace('https:' + window.location.href.substring(window.location.protocol.length))",
      "location.href = '/login' + location.search",
      "location.href = '/login?next=' + encodeURIComponent(location.pathname)",
      "window.open('https://social.test/share?url=' + encodeURIComponent(location.href), '_blank')",
      "if (location.pathname !== '/login') location.href = '/login'",
      "if (location.hash) location.href = '/app'",
      "const location = window.location.pathname",
      "this.location = H.fromUrl(window.location.href)",
      "this.location.replace(window.name)",
      "function f(){var a,b,location,c;location=window.location.href;location=location.substring(0,location.lastIndexOf(window.location.hash))}",
      "{let u=1,location=q();location=window.name}",
      "{let u=[1,2],location=q();if(u){f()}location=window.name}",
      # The app's own path, page or host in front of the value.
      "location.href = '/search?q=' + new URLSearchParams(location.search).get('q')",
      "location.href = '/검색?q=' + location.hash.slice(1)",
      "location.href = 'item.php?id=' + location.hash.slice(1)",
      "location.href = `/login?next=${escape(location.href)}`",
      "location = 'https://sso.test/login?rd=' + document.referrer",
      # Back to where the visitor came from.
      "window.location = document.referrer",
      "location.replace(document.referrer || '/')",
      "window.open('mailto:?subject=' + document.referrer)",
      "location.replace(new URL(a.getAttribute('href'), location.href))",
      # Tested, written, or another argument.
      "localStorage.getItem('token') || (location.href = '/login')",
      "-1 !== document.cookie.indexOf('m=1') && (window.location = u)",
      "/^\\/out/.test(location.pathname) || location.replace(u)",
      "document.cookie = 'token=; max-age=0', location.href = u",
      "window.open(u, window.name)",
    ].each do |code|
      it "does not flag #{code}" do
        with_store { |store| dom(store, content_type: "application/javascript", body: code).should be_empty }
      end
    end

    {
      "location.href = location.hash.slice(1)"                              => "location.hash → location assignment",
      "location.href = location.href.split('next=')[1]"                     => "location.href → location assignment",
      "location.href = location.href.split('next=').pop()"                  => "location.href → location assignment",
      "location = location.href.substring(location.href.indexOf('u=') + 2)" => "location.href → location assignment",
      "location.href = new URL(location.href).searchParams.get('next')"     => "location.href → location assignment",
      "document.location = decodeURIComponent(location.hash).slice(1)"      => "location.hash → location assignment",
      "location.replace(new URLSearchParams(location.search).get('u'))"     => "location.search → location.replace/assign",
      "location.href = document.referrer.split('next=')[1]"                 => "document.referrer → location assignment",
      "window.open(window.name)"                                            => "window.name → window.open",
      "frames[0].location = location.hash.slice(1)"                         => "location.hash → location assignment",
      "w.location.href = location.hash.slice(1)"                            => "location.hash → location assignment",
      "top.location = location.hash.substring(1)"                           => "location.hash → location assignment",
      "$window.location = location.hash.substring(1)"                       => "location.hash → location assignment",
      "location.href = '/' + location.hash.slice(1)"                        => "location.hash → location assignment",
      "location.href = 'https://' + location.hash.slice(1)"                 => "location.hash → location assignment",
      "location.href = '//' + location.hash.slice(1)"                       => "location.hash → location assignment",
      # Safe to call, and not the value.
      "location.href = safeDecodeURIComponent(new URLSearchParams(location.search).get('u'))"                => "location.search → location assignment",
      "location.href = urlSafeBase64Decode(location.hash.slice(1))"                                          => "location.hash → location assignment",
      "location.href = decodeURIComponent((''+location.search).split('next=')[1])"                           => "location.search → location assignment",
      "u = new URLSearchParams(location.search).get('n'), location.href = u"                                 => "location.search → location assignment",
      "(u = location.hash.slice(1)) && (location.href = u)"                                                  => "location.hash → location assignment",
      "(m = /next=([^&]*)/.exec(location.search)) && (location.href = m[1])"                                 => "location.search → location assignment",
      "u = '', u += new URLSearchParams(location.search).get('n'), location.href = u"                        => "location.search → location assignment",
      "location.href = '/login' === location.pathname ? new URLSearchParams(location.search).get('n') : '/'" => "location.search → location assignment",
      "(u => location.href = u)(location.hash.slice(1))"                                                     => "location.hash → location assignment",
    }.each do |code, evidence|
      it "flags #{code}" do
        with_store do |store|
          found = dom(store, content_type: "application/javascript", body: code)
          found.map { |d| {d.evidence, d.severity} }.should eq([{evidence, Gori::Store::Severity::Medium}])
        end
      end
    end
  end

  # One statement, and the value never reaches the sink.
  describe "a source whose value goes elsewhere" do
    [
      # tested
      "'#debug' === location.hash && (el.innerHTML = '<b>debug</b>')",
      "if (location.search.indexOf('lang=fr') > -1) el.innerHTML = 'Bonjour'",
      "el.innerHTML = location.hash.length > 1 ? 'filtered' : 'all'",
      "el.innerHTML = location.hash ? 'filtered' : 'all'",
      "el.innerHTML = localStorage.getItem('theme') === 'dark' ? '&#9728;' : '&#9790;'",
      "el.innerHTML = new URLSearchParams(location.search).get('v') === '2' ? a : b",
      "document.write(\"<script src='\" + (document.location.protocol == 'https:' ? a : b) + \"/x.js'>\")",
      # written, or in another expression
      "location.hash = '#step-2', el.innerHTML = 'Step 2'",
      "h = location.hash, el.innerHTML = 'Step 2'",
      "el.innerHTML = 'Step 2', track(location.href)",
      # harmless by the time it arrives
      "el.innerHTML = DOMPurify.sanitize(decodeURIComponent(location.hash.slice(1)))",
      "el.innerHTML = '<b>' + _.escape(location.hash.slice(1)) + '</b>'",
      "el.innerHTML = '<b>' + escapeHtml(new URLSearchParams(location.search).get('q')) + '</b>'",
      "document.write('<img src=/hit?r=' + escape(document.referrer) + ';u' + escape(document.URL) + '>')",
      "el.innerHTML = 'Page ' + parseInt(location.hash.slice(1), 10)",
      "$('#q').html($('<i>').text(location.hash.slice(1)))",
      # a timer that runs a function
      "location.hash && setTimeout(scrollToHash, 100)",
      "setTimeout(() => history.replaceState(null, '', location.pathname), 0)",
      "setTimeout(restoreScroll, 300, location.pathname)",
      # the page's own answer, and another link of a call chain
      "fetch(location.href).then(r => r.text()).then(t => el.innerHTML = t)",
      "fetch(location.pathname + '?partial=1')\n  .then(r => r.text())\n  .then(t => el.innerHTML = t)",
      "$.get(location.pathname)\n  .done(d => $('#x').html(d))",
      "$('#share')\n  .attr('href', 'https://x.test/s?u=' + location.href)\n  .html('Share')",
      "$('a[href=\"' + location.hash + '\"]')\n  .parent()\n  .html('<b>x</b>')",
      "(async () => { location.href.includes('t=1') && await new Promise(e => setTimeout(e, 1e3)) })()",
    ].each do |code|
      it "does not flag #{code}" do
        with_store { |store| dom(store, content_type: "application/javascript", body: code).should be_empty }
      end
    end

    {
      "e = location.hash.slice(1), el.innerHTML = e" => "location.hash → innerHTML",
      # The browser's `location` all the same.
      "var url,location;function go(){location=window.name}"                              => "window.name → location assignment",
      "function a(){{var u,location;}location=window.name}"                               => "window.name → location assignment",
      "function a(){const p=[user,location,e],n=1;location=window.name}"                  => "window.name → location assignment",
      "e = location.hash.slice(1) || 'home', t = decodeURIComponent(e), el.innerHTML = t" => "location.hash → innerHTML",
      "if (e = location.hash.slice(1)) el.innerHTML = e"                                  => "location.hash → innerHTML",
      "el.innerHTML = location.hash ? decodeURIComponent(location.hash) : ''"             => "location.hash → innerHTML",
      "el.innerHTML = location.hash.slice(1) || 'home'"                                   => "location.hash → innerHTML",
      # `escape` undone.
      "el.innerHTML = decodeURIComponent(escape(atob(location.hash.slice(1))))" => "location.hash → innerHTML",
      "eval(sanitize(location.hash))"                                           => "location.hash → eval",
      "setTimeout(\"go('\" + location.hash.slice(1) + \"')\", 100)"             => "location.hash → setTimeout/setInterval",
      "el.insertAdjacentHTML('beforeend', location.hash)"                       => "location.hash → insertAdjacentHTML",
      # Every way a minifier hands the value on.
      "e = '<a href=x>', e += location.hash.slice(1), e += '</a>', t.innerHTML = e"             => "location.hash → innerHTML",
      "e ||= location.hash.slice(1), t.innerHTML = e"                                           => "location.hash → innerHTML",
      "e = 'a' === n ? location.hash.slice(1) : '', t.innerHTML = e"                            => "location.hash → innerHTML",
      "e = location.hash.length > 1 ? location.hash.slice(1) : '', t.innerHTML = e"             => "location.hash → innerHTML",
      "(e = /[?&]q=([^&]*)/.exec(location.search)) && (t.innerHTML = decodeURIComponent(e[1]))" => "location.search → innerHTML",
      "e = (0, r.decode)(location.hash), t.innerHTML = e"                                       => "location.hash → innerHTML",
      "e = f(a, b) + location.hash.slice(1), t.innerHTML = e"                                   => "location.hash → innerHTML",
      "e = ['<a href=', location.hash, '>'].join(''), t.innerHTML = e"                          => "location.hash → innerHTML",
      "[, e] = location.hash.split('='), t.innerHTML = e"                                       => "location.hash → innerHTML",
      "o.push(location.hash.slice(1)), t.innerHTML = o.join('')"                                => "location.hash → innerHTML",
      "this.q = location.hash.slice(1), this.el.innerHTML = this.q"                             => "location.hash → innerHTML",
      "for (const n of location.hash.slice(1).split('&')) t.innerHTML += n"                     => "location.hash → innerHTML",
      "(e => t.innerHTML = e)(location.hash.slice(1))"                                          => "location.hash → innerHTML",
      "location.hash.slice(1).split('&').forEach(e => t.innerHTML += e)"                        => "location.hash → innerHTML",
      "fetch(location.hash.slice(1)).then(e => e.text()).then(e => t.innerHTML = e)"            => "location.hash → innerHTML",
      "t.innerHTML = n.replace(/\\)/g, '') + location.hash.slice(1)"                            => "location.hash → innerHTML",
      "t.innerHTML = new URL('', location.href).searchParams.get('q')"                          => "location.href → innerHTML",
      "setTimeout('go(' + location.hash.split('&').map(e => +e) + ')', 0)"                      => "location.hash → setTimeout/setInterval",
      "setTimeout(functionName + location.hash.slice(1), 0)"                                    => "location.hash → setTimeout/setInterval",
    }.each do |code, evidence|
      it "flags #{code}" do
        with_store do |store|
          dom(store, content_type: "application/javascript", body: code).map(&.evidence).should eq([evidence])
        end
      end
    end
  end

  # As a formatter leaves it.
  it "reads a statement broken over lines" do
    with_store do |store|
      js = ->(code : String) { dom(store, content_type: "application/javascript", body: code).map(&.evidence) }
      hash = "decodeURIComponent(location.hash.slice(1))"
      [
        "el.innerHTML =\n  '<h1>' + #{hash} + '</h1>';",
        "el.innerHTML =\r\n\r\n  '<h1>' +\r\n  #{hash};",
        "el.innerHTML = q\n  ? 'Results for ' + #{hash}\n  : '';",
        "el.innerHTML = '<h1>'\n  // the title\n  + #{hash};",
      ].each { |code| js.call(code).should eq(["location.hash → innerHTML"]), code }
      js.call("document.write(\n  '<img src=/t?u=' +\n    document.URL +\n    '>'\n);").should eq(["document.URL → document.write"])
      js.call("location.href =\n  new URLSearchParams(location.search).get('next') || '/';").should eq(["location.search → location assignment"])
      # Two statements without semicolons, and two declarations.
      js.call("el.innerHTML = safe\nvar h = location.hash").should be_empty
      js.call("var h = location.hash,\n    el = $('#x').html('ready');").should be_empty
    end
  end

  describe "encodeURIComponent" do
    it "lowers an HTML sink, and changes nothing for a code sink or a second, raw source" do
      with_store do |store|
        js = ->(code : String) {
          dom(store, content_type: "application/javascript", body: code).map { |d| {d.evidence, d.severity} }
        }
        js.call("el.innerHTML = '<a href=/login?next=' + encodeURIComponent(location.pathname)")
          .should eq([{"location.href (URI-encoded) → innerHTML", Gori::Store::Severity::Low}])
        js.call("eval('f(' + encodeURIComponent(location.hash) + ')')")
          .should eq([{"location.hash → eval", Gori::Store::Severity::Medium}])
        js.call("el.innerHTML = encodeURIComponent(location.pathname) + location.hash")
          .should eq([{"location.hash → innerHTML", Gori::Store::Severity::Medium}])
      end
    end
  end

  # A range of taint sources all resolve to their fixed labels.
  describe "source labels" do
    sources = {
      "location.href"             => "location.href",
      "location.pathname"         => "location.href",
      "document.URL"              => "document.URL",
      "document.referrer"         => "document.referrer",
      "document.cookie"           => "document.cookie",
      "window.name"               => "window.name",
      "history.state"             => "history.state",
      "localStorage.getItem('k')" => "web storage",
    }

    sources.each do |expr, label|
      it "labels #{expr} as #{label}" do
        with_store do |store|
          dets = dom(store, content_type: "application/javascript", body: "el.innerHTML = #{expr}")
          dets.size.should eq(1)
          dets.first.evidence.should eq("#{label} → innerHTML")
        end
      end
    end
  end

  # (8) early gate: empty scripts / non-HTML-non-JS content-type → no detection.
  describe "gating" do
    it "does not flag when the content-type is text/plain" do
      with_store do |store|
        dom(store, content_type: "text/plain", body: "el.innerHTML = location.hash").should be_empty
      end
    end

    it "does not flag when there is no content-type" do
      with_store do |store|
        dom(store, content_type: nil, body: "el.innerHTML = location.hash").should be_empty
      end
    end

    it "does not flag an empty body" do
      with_store do |store|
        dom(store, body: nil).should be_empty
        dom(store, body: "").should be_empty
      end
    end

    it "does not flag an empty <script></script> block" do
      with_store do |store|
        dom(store, body: "<html><body><script></script></body></html>").should be_empty
      end
    end

    it "skips an EXTERNAL <script src=...> even if it has decorative inline text" do
      with_store do |store|
        body = "<script src=\"/app.js\">el.innerHTML = location.hash</script>"
        dom(store, body: body).should be_empty
      end
    end

    it "skips a non-JS <script type> data/template island" do
      with_store do |store|
        body = "<script type=\"application/json\">{\"x\":\"el.innerHTML = location.hash\"}</script>"
        dom(store, body: body).should be_empty
      end
    end
  end

  # What counts as reaching the sink; the doc comment states it.
  describe "documented heuristic limits" do
    it "follows a source through a variable, but not one that a function fills" do
      with_store do |store|
        dom(store, body: html_script("var x = location.hash; el.innerHTML = x;")).size.should eq(1)
        dom(store, body: html_script("var x = render(location.hash); el.innerHTML = x;")).should be_empty
        dom(store, body: html_script("o.x = location.hash; el.innerHTML = o.x;")).should be_empty
      end
    end

    it "does NOT correlate a source separated from the sink by a statement boundary" do
      with_store do |store|
        # Newline-separated statements: source is not in the sink's statement window.
        dom(store, content_type: "application/javascript",
          body: "var t = location.hash\nel.innerHTML = safe").should be_empty
      end
    end
  end

  # Window boundary: WINDOW = 250 chars each side (measured on the stripped code).
  describe "statement window boundary" do
    it "flags a source within the window on the same long statement" do
      with_store do |store|
        filler = "a" * 100
        dom(store, content_type: "application/javascript",
          body: "el.innerHTML = concat(#{filler} + location.hash)")
          .map(&.evidence).should eq(["location.hash → innerHTML"])
      end
    end

    it "does NOT flag a source pushed beyond the 250-char window" do
      with_store do |store|
        filler = "a" * 300 # > WINDOW; no ; { } newline and no source substring inside
        dom(store, content_type: "application/javascript",
          body: "el.innerHTML = concat(#{filler} + location.hash)").should be_empty
      end
    end
  end

  # Unicode / multibyte forces the Array(Char) strip path (offset-preserving).
  describe "unicode / multibyte inputs" do
    it "flags with CJK + emoji in a trailing comment (non-ASCII strip path)" do
      with_store do |store|
        dets = dom(store, body: html_script("el.innerHTML = location.hash; // 안녕 世界 🎉"))
        dets.map(&.evidence).should eq(["location.hash → innerHTML"])
      end
    end

    it "does NOT flag when the whole source→sink sits inside a CJK comment" do
      with_store do |store|
        dom(store, body: html_script("// 안녕 el.innerHTML = location.hash 世界")).should be_empty
      end
    end

    it "flags across a multibyte block comment separating source and sink code" do
      with_store do |store|
        dets = dom(store, content_type: "application/javascript",
          body: "el.innerHTML = /* 세계 コメント */ location.hash")
        dets.map(&.evidence).should eq(["location.hash → innerHTML"])
      end
    end
  end

  # Adversarial / malformed input must be handled safely.
  describe "adversarial input" do
    it "scrubs invalid UTF-8 bytes and still flags the clean script" do
      with_store do |store|
        body = String.new(html_script("el.innerHTML = location.hash").to_slice + Bytes[0xff, 0xfe, 0x80])
        dets = dom(store, body: body)
        dets.map(&.evidence).should eq(["location.hash → innerHTML"])
      end
    end

    it "completes quickly on a large repetitive body and dedups to one detection" do
      with_store do |store|
        huge = "el.innerHTML = location.hash;\n" * 5_000
        dets = [] of Gori::Probe::Detection
        elapsed = Time.measure { dets = dom(store, content_type: "application/javascript", body: huge) }
        dets.size.should eq(1)
        dets.first.evidence.should eq("location.hash → innerHTML")
        elapsed.should be < 5.seconds
      end
    end

    it "does not hang on a long backtracking-bait body with no source" do
      with_store do |store|
        bait = ".innerHTML=" + ("a" * 50_000)
        elapsed = Time.measure do
          dom(store, content_type: "application/javascript", body: bait).should be_empty
        end
        elapsed.should be < 5.seconds
      end
    end
  end

  # Each of these took from 7 to 54 seconds: the work per sink grew with the script.
  it "stays quick on a script built to be read again and again" do
    with_store do |store|
      {
        "a=location.hash,b=a," * 6_000 + "t.innerHTML=b",
        "t.innerHTML=(" * 9_000 + "location.hash",
        "location.hash+(" * 6_000 + "t.innerHTML=" * 6_000,
        "addEventListener('message',t=>{t.data;" * 3_000 + "n.innerHTML=t.data",
        "/[(]/.test(location.hash)&&" * 4_000 + "(t.innerHTML=e)",
      }.each_with_index do |code, i|
        Time.measure { dom(store, content_type: "application/javascript", body: code) }.total_seconds.should be < 3.0, "script #{i}"
      end
    end
  end

  it "reads the value React code gives dangerouslySetInnerHTML" do
    with_store do |store|
      [%q(h("div",{dangerouslySetInnerHTML:{__html:location.hash.slice(1)}})),
       "<div dangerouslySetInnerHTML={{ __html: location.hash }} />"].each do |code|
        dom(store, content_type: "application/javascript", body: code).map(&.evidence)
          .should eq(["location.hash → dangerouslySetInnerHTML"]), code
      end
      dom(store, content_type: "application/javascript", body: %q(h("div",{dangerouslySetInnerHTML:{__html:t}}))).should be_empty
    end
  end

  it "keeps reading after a regex literal inside a template interpolation" do
    with_store do |store|
      code = %q(const a=`<a title="${s.replace(/"/g,'&quot;')}">`;b.innerHTML=location.hash;)
      dom(store, content_type: "application/javascript", body: code).size.should eq(1)
      divided = %q(const a=`${ a / b / "x" }`;b.innerHTML="location.hash";)
      dom(store, content_type: "application/javascript", body: divided).should be_empty
    end
  end

  it "does not report a navigation that stays on the page's own URL" do
    with_store do |store|
      {
        %q(window.location.replace("".concat(window.location.origin).concat(window.location.pathname));),
        %q(window.location.href="".concat(t,"/login?next=").concat(window.location.pathname);),
        %q(window.location.href=updateQueryStringParameter(window.location.href,"page",2);),
        %q(window.location=removeURLParameter(window.location.href,"utm");),
        %q(window.location=URI(window.location.href).setSearch("sort",v).toString();),
        %q(location.replace(location.pathname+location.search.replace(/x=[^&]*/,"$1"));),
        %q(location.href=`${location.pathname}?q=${location.hash.slice(1)}`;),
      }.each { |code| dom(store, content_type: "application/javascript", body: code).should be_empty, code }
      {
        %q(location.href=new URL(location.href).searchParams.get("next");),
        %q(location.href=new URL(window.location).searchParams.get("next");),
        %q(location.href=getParameterByName("next",location.href);),
        %q(location.href=getRedirectUrl(location.href);),
        %q(location.href=url.parse(location.href,true).query.next;),
        %q(location.href=/next=([^&]*)/.exec(location.href)[1];),
        %q(window.location.href=new URLSearchParams(window.location?.search).get("next");),
        %q(location.href=location.pathname+location.hash.slice(1);),
        %q(var _a;location.href=(_a=new URLSearchParams(location.search).get("next"))!==null&&_a!==void 0?_a:"/";),
      }.each { |code| dom(store, content_type: "application/javascript", body: code).size.should eq(1), code }
    end
  end

  it "does not report a source that only picks a value, is compared behind a default, or is escaped" do
    with_store do |store|
      {
        %q(app.innerHTML=routes[location.hash.slice(1)]||notFound;),
        %q(el.innerHTML=(location.hash||"#home")==="#home"?a:b;),
        %q(el.innerHTML=JSON.parse(localStorage.getItem("cart")||"[]").length;),
        %q(el.innerHTML=Math.max(1,location.hash.slice(1));),
        %q(el.innerHTML="<b>"+esc(location.hash.slice(1))+"</b>";),
        %q(el.innerHTML=he.encode(location.hash.slice(1));),
      }.each { |code| dom(store, content_type: "application/javascript", body: code).should be_empty, code }
      {
        %q(el.innerHTML=[location.hash].join("");),
        %q(el.innerHTML=(location.hash||"#home").slice(1);),
        %q(el.innerHTML=base64.encode(location.hash.slice(1));),
      }.each { |code| dom(store, content_type: "application/javascript", body: code).size.should eq(1), code }
    end
  end

  it "takes e.data for a message only from the window, and not from a request beside it" do
    with_store do |store|
      {
        "n.port1.onmessage=w;axios.get(u).then(e=>{r.innerHTML=e.data});",
        "ws.onmessage=function(e){el.innerHTML=JSON.parse(e.data).html};",
        "es.addEventListener('message',function(e){el.innerHTML=e.data});",
        "window.addEventListener('message',h);axios.get(u).then(function(e){el.innerHTML=e.data.html});",
        "window.addEventListener('message',h);$.ajax({success:function(e){el.innerHTML=e.data.html}});",
      }.each { |code| dom(store, content_type: "application/javascript", body: code).should be_empty, code }
      mixed = "axios.get(u).then(e=>{a.innerHTML=e.data});function h(e){el.innerHTML=e.data.html}window.addEventListener('message',h);"
      dom(store, content_type: "application/javascript", body: mixed).map(&.evidence).should eq(["postMessage data → innerHTML"])
    end
  end

  it "reads markup handed to jQuery's insertion methods and setHTMLUnsafe" do
    with_store do |store|
      dom(store, content_type: "application/javascript", body: %q(x.append("<li>"+location.hash+"</li>");)).map(&.evidence)
        .should eq(["location.hash → jQuery insertion"])
      dom(store, content_type: "application/javascript", body: "x.setHTMLUnsafe(location.hash.slice(1));").size.should eq(1)
      dom(store, content_type: "application/javascript", body: %q(form.append("url",location.href);)).should be_empty
    end
  end

  it "reads the scripts a page runs, not one in a comment or a data island" do
    with_store do |store|
      code = "el.innerHTML=location.hash.slice(1);"
      page = ->(html : String) { probe_analyze_html(store, "<html><body>#{html}</body></html>").count(&.code.==("dom_xss")) }
      page.call("<script>#{code}</script>").should eq(1)
      page.call(%(<script data-src="x">#{code}</script>)).should eq(1)
      page.call("<!-- <script>#{code}</script> -->").should eq(0)
      page.call("<!--[if lt IE 9]><script>a()</script><script>#{code}</script><![endif]-->").should eq(0)
      page.call("<!-- a --><script>#{code}</script><!-- b -->").should eq(1)
      page.call(%(<script>var a="<!--";</script><script>#{code}</script>)).should eq(1)
      page.call(%(<script type="text/x-magento-init">#{code}</script>)).should eq(0)
      page.call(%(<script type="text/markdown">#{code}</script>)).should eq(0)
      page.call(%(<script type="text/x-javascript">#{code}</script>)).should eq(1)
      # Comments that never close cost one walk, not one each.
      Time.measure { page.call("<!-- <script>a</script>" * 10_000) }.total_seconds.should be < 3.0
      # 2.3 s, when each blank could stand on either side of the quote that is not there.
      Time.measure { page.call("<script type=#{" " * 64_000}>#{code}</script>").should eq(1) }.total_seconds.should be < 1.0
    end
  end

  it "keeps a script that a stray <!-- stands before" do
    with_store do |store|
      code = "el.innerHTML=location.hash;"
      page = ->(body : String) { dom(store, body: "<html><body>#{body}</body></html>").size }
      page.call(%(<script type="application/json">{"a":"<!--"}</script><script>#{code}</script>)).should eq(1)
      page.call(%(<a title="<!--">x</a><script>#{code}</script><!-- end -->)).should eq(1)
      page.call(%(<script src="/a.js"><!-- x</script><script>#{code}</script><!-- end -->)).should eq(1)
      page.call("<!-- a --!><script>#{code}</script><!-- b -->").should eq(1)
      page.call("<title>a <!-- b</title><script>#{code}</script>").should eq(1)
      page.call("<!-- a --!><!-- <script>#{code}</script> -->").should eq(0)
    end
  end

  it "reads a value taken out of the whole URL, whatever the helper is called" do
    with_store do |store|
      {
        %q(location.href=(new URL(document.location)).searchParams.get("next");),
        %q(location.href=qs.parse(location.href).next;),
        %q(location.href=queryString.parse(location.href).redirect_uri;),
        %q(location.href=getUrlKey("redirect",location.href);),
        %q(location.replace(getUrlValue(location.href,"returnUrl"));),
        %q(location.href=qs("next",location.href);),
        %q(location.href=$.url(location.href).attr("next");),
        %q(location.href=decodeURIComponent(location.href.replace(/^.*next=/,""));),
      }.each { |code| dom(store, body: html_script(code)).size.should eq(1), code }
      {
        %q(location.href=url.parse(location.href).pathname;),
        %q(location.href=(updateParam(location.href,"page",2));),
        %q(location.href=location.href.replace(/^http:/,"https:");),
      }.each { |code| dom(store, body: html_script(code)).should be_empty, code }
    end
  end

  it "tells the message's data from that of a request the handler sent first" do
    with_store do |store|
      listen = ->(body : String) { dom(store, body: html_script("window.addEventListener('message',e=>{#{body}});")).size }
      listen.call(%q($.get("/ping").done(function(e){log(e)});x.innerHTML=e.data)).should eq(1)
      listen.call(%q(fetch("/p").then(e=>e.json());x.innerHTML=e.data.html)).should eq(1)
      listen.call(%q(fetch("/p").then(e=>{x.innerHTML=e.data.html}))).should eq(0)
      dom(store, body: html_script(%q(new Promise(r=>window.addEventListener("message",r,{once:!0})).then(e=>{x.innerHTML=e.data.html});))).size.should eq(1)
    end
  end

  it "takes a window under another name for one, and a socket for none" do
    with_store do |store|
      {
        %q((function(w,d){w.addEventListener("message",function(e){x.innerHTML=e.data})})(window,document);),
        %q(f.contentWindow.addEventListener("message",function(e){x.innerHTML=e.data});),
      }.each { |code| dom(store, body: html_script(code)).size.should eq(1), code }
      {
        %q(var s=new WebSocket(u);s.addEventListener("message",function(e){x.innerHTML=e.data});),
        %q(port.addEventListener("message",function(e){x.innerHTML=e.data});),
        %q(s.onmessage=function(e){x.innerHTML=e.data};),
      }.each { |code| dom(store, body: html_script(code)).should be_empty, code }
    end
  end

  describe "what the app or a checked sender decides" do
    js = ->(code : String) {
      found = [] of {String?, Gori::Store::Severity}
      with_store do |store|
        dom(store, content_type: "application/javascript", body: code).each { |d| found << {d.evidence, d.severity} }
      end
      found
    }
    medium = Gori::Store::Severity::Medium
    low = Gori::Store::Severity::Low

    it "does not report a message from a sender the handler checks" do
      {
        %q(window.addEventListener("message",e=>{if(e.origin!==T)return;el.innerHTML=e.data});),
        %q(window.addEventListener("message",function(t){if(t.source===frame.contentWindow){el.innerHTML=t.data}});),
        %q(function onMsg(e){if(!A.includes(e.origin))return;el.innerHTML=e.data}window.addEventListener("message",onMsg);),
        # A function of the script's own that is named for the check, or another module's.
        %q(window.addEventListener("message",e=>{isTrusted(e)&&(location.href=e.data.url)});),
        %q(window.addEventListener("message",e=>{if(!isAllowedOrigin(e))return;el.innerHTML=e.data});),
        %q(window.addEventListener("message",e=>{if(!(0,r.isFromParent)(e))return void 0;location.href=e.data.url});),
        # The sender under the name a pattern gives it.
        %q(window.addEventListener("message",({data:t,origin:n})=>{if(n!==T)return;el.innerHTML=t});),
      }.each { |code| js.call(code).should be_empty, code }
      {
        %q(window.addEventListener("message",e=>{el.innerHTML=e.data});),
        %q(window.addEventListener("message",e=>{if(e.origin.indexOf("trusted.com")<0)return;el.innerHTML=e.data});),
        # Another handler's check says nothing about this one.
        %q(window.addEventListener("message",e=>{if(e.origin!==T)return;run(e.data)});window.addEventListener("message",e=>{el.innerHTML=e.data});),
        # Any frame may send a consent call.
        %q(window.addEventListener("message",e=>{if(e.data.__tcfapiReturn&&e.origin!==T){}el.innerHTML=e.data});),
        %q($(window).on("message",function(e){$("#x").html(e.originalEvent.data)});),
        # What kind of message it is, and no judge of the sender.
        %q(window.addEventListener("message",e=>{if(dataSource.kind(e)==="nav")el.innerHTML=e.data});),
        %q(window.addEventListener("message",e=>{if(validate(e)==="nav")el.innerHTML=e.data});),
        %q(window.addEventListener("message",e=>{if(invalidate(e))el.innerHTML=e.data});),
        %q(window.addEventListener("message",e=>{if(isResourceEvent(e))el.innerHTML=e.data});),
        %q(window.addEventListener("message",e=>{if(isAllowedType(e))el.innerHTML=e.data});),
        %q(window.addEventListener("message",e=>{if(isUntrusted(e))el.innerHTML=e.data});),
        %q(window.addEventListener("message",e=>{if(isMessageValid(e))el.innerHTML=e.data});),
        %q(window.addEventListener("message",e=>{if(isValidCommand(e))el.innerHTML=e.data});),
        %q(window.addEventListener("message",e=>{if(isOriginalEvent(e))el.innerHTML=e.data});),
        %q(window.addEventListener("message",e=>{logSource(e)&&(el.innerHTML=e.data)});),
        %q(eventer(messageEvent,function(t){el.innerHTML=t.data},false);),
      }.each { |code| js.call(code).map(&.[1]).should eq([medium]), code }
    end

    it "trusts only the code that a sender check guards" do
      listen = ->(body : String) { "window.addEventListener(\"message\",function(e){#{body}});" }
      [
        %q(if(e.origin!==location.origin){console.warn("odd");return}el.innerHTML=e.data),
        %q(if(location.origin!==e.origin)throw new Error("odd");el.innerHTML=e.data),
        %q(if(!e.data||e.origin!==A)return;el.innerHTML=e.data),
        %q(if(e.origin!==A&&e.origin!==B)return;el.innerHTML=e.data),
        %q(if(A.indexOf(e.origin)===-1)return;el.innerHTML=e.data),
        %q(if(A.indexOf(e.origin)>-1){el.innerHTML=e.data}),
        %q(if(!(e.origin===A||e.origin===B))return;el.innerHTML=e.data),
        %q(if(e.origin===A&&e.data.html)el.innerHTML=e.data.html),
        %q(e.origin===A&&(el.innerHTML=e.data)),
        %q(e.origin!==A||(el.innerHTML=e.data)),
        %q(if(e.source!==frame.contentWindow)return;el.innerHTML=e.data),
        %q(if(!/^https:\/\/(\w+\.)?acme\.com$/.test(e.origin))return;el.innerHTML=e.data),
        %q(if(!e.origin.endsWith(".acme.com"))return;el.innerHTML=e.data),
        %q(if(new URL(e.origin).hostname!=="acme.com")return;el.innerHTML=e.data),
        %q(if(!A.some(function(o){return o===e.origin}))return;el.innerHTML=e.data),
        %q(if(!isAllowed(e.origin))return;el.innerHTML=e.data),
        %q(if(e.origin!=="https://search.acme.com")return;el.innerHTML=e.data),
        %q(if(!HOSTS.includes(new URL(e.origin).hostname))return;el.innerHTML=e.data),
        %q(if(!new URL(e.origin).hostname.endsWith(".acme.com"))return;el.innerHTML=e.data),
        %q(if(e.origin!==(cfg.origin||window.location.origin))return;el.innerHTML=e.data),
        %q(if(!_.includes(ORIGINS,e.origin))return;el.innerHTML=e.data),
        %q(if(!/^https:\/\/[^/]+\.acme\.com$/.test(e.origin))return;el.innerHTML=e.data),
        %q(if(ALLOWED[e.origin]){el.innerHTML=e.data}),
        %q(if(e.origin!==new URL(frame.src).origin)return;el.innerHTML=e.data),
        %q(switch(e.data.type){case"a":if(e.origin!==A)return;el.innerHTML=e.data;break}),
        "if (e.origin !== A) {\n  console.warn('odd')\n  return\n}\nel.innerHTML = e.data",
        "if (e.origin !== A) return\nel.innerHTML = e.data",
      ].each { |body| js.call(listen.call(body)).should be_empty, body }
      js.call(%q(window.addEventListener("message",({origin,data:t})=>{if(origin!==A)return;run(t)});)).should be_empty
      [
        # The origin is only looked at, or asked too late.
        %q(if(e.origin!==location.origin)console.warn("odd");el.innerHTML=e.data),
        %q(if(e.origin!==location.origin){console.warn("odd")}el.innerHTML=e.data),
        %q(console.log(e.origin);el.innerHTML=e.data),
        %q(if(!e.origin)return;el.innerHTML=e.data),
        %q(el.innerHTML=e.data;if(e.origin!==A)return;run()),
        # The other side of the check, or a way around it.
        %q(if(e.origin===A)run();else el.innerHTML=e.data),
        %q(if(e.origin===A)return;el.innerHTML=e.data),
        %q(if(A.indexOf(e.origin)>-1)return;el.innerHTML=e.data),
        %q(if(e.origin!==A&&e.data.strict)return;el.innerHTML=e.data),
        %q(if(e.origin===A||e.data.debug)el.innerHTML=e.data),
        %q(if(e.data.a){if(e.origin!==A)return;run()}el.innerHTML=e.data),
        %q(if(e.origin!==A){if(strict)return}el.innerHTML=e.data),
        "if (e.origin === A) run()\nel.innerHTML = e.data",
        # A look-alike host passes, or anybody does.
        %q(if(e.origin.indexOf(location.hostname)===-1)return;el.innerHTML=e.data),
        %q(if(!e.origin.endsWith(document.domain))return;el.innerHTML=e.data),
        %q(if(!e.origin.match(/acme\.com/))return;el.innerHTML=e.data),
        %q(if(!/acme\.com$/.test(e.origin))return;el.innerHTML=e.data),
        %q(if(!HOSTS.test(e.origin))return;el.innerHTML=e.data),
        %q(if("https://www.acme.com".indexOf(e.origin)===-1)return;el.innerHTML=e.data),
        %q(if(new URL(e.origin).hostname.indexOf("acme.com")===-1)return;el.innerHTML=e.data),
        %q(if(e.source!==window.parent)return;el.innerHTML=e.data),
        %q(if(e.source===opener){el.innerHTML=e.data}),
        %q(if(typeof e.origin==="string"){el.innerHTML=e.data}),
        %q(if(isString(e.origin)&&e.data){el.innerHTML=e.data}),
        %q(if(e.origin==="null"){el.innerHTML=e.data}),
        %q(if(e.origin!==e.data.origin)return;el.innerHTML=e.data),
        %q(if(e.origin!==new URL(document.referrer).origin)return;el.innerHTML=e.data),
        %q(if(e.origin!==new URLSearchParams(location.search).get("origin"))return;el.innerHTML=e.data),
        # The check covers less than it seems to.
        %q(switch(e.data.type){case"a":if(e.origin!==A)return;save(e.data);break;case"b":el.innerHTML=e.data}),
        "if(e.origin!==A){\n if(strict)\n  return;\n}\nel.innerHTML=e.data",
        %q(if(e.data.a){if(e.origin!==A)return;x=e.data.k.replace(/{/g,"")}el.innerHTML=e.data),
        %q(if(document.referrer.indexOf(e.origin)!==0)return;el.innerHTML=e.data),
        %q(if(!/^https:\/\/.*acme\.com$/.test(e.origin))return;el.innerHTML=e.data),
        %q(if(!/^https:\/\/a\.com|https:\/\/b\.com$/.test(e.origin))return;el.innerHTML=e.data),
        %q(if(!e.origin.match(/^https?:\/\/.+$/))return;el.innerHTML=e.data),
        %q(if(e.origin!==getParameterByName("origin"))return;el.innerHTML=e.data),
        %q(if(e.origin!==location.ancestorOrigins[0])return;el.innerHTML=e.data),
        %q(if(e.source!==parent.window)return;el.innerHTML=e.data),
        %q(if(getDomain(e.origin).indexOf("acme.com")===-1)return;el.innerHTML=e.data),
        %q(if(!isValidUrl(e.origin))return;el.innerHTML=e.data),
        %q(if(!e.origin.endsWith(".com"))return;el.innerHTML=e.data),
        %q(if(ALLOWED[e.origin]===undefined){el.innerHTML=e.data}),
        %q(if(A.filter(o=>o===e.origin).length===0){el.innerHTML=e.data}),
        %q(if(!(e.origin===A||e.data.token))return;el.innerHTML=e.data),
        %q(if(e.origin!==(getQueryParam("o")||A))return;el.innerHTML=e.data),
        %q(if(e.origin===A)for(const x of y){x()}el.innerHTML=e.data),
        %q(if(e.data.a){run()}else if(e.origin!==A){return}el.innerHTML=e.data),
        %q(if(e.data.a)if(e.origin!==A)return;el.innerHTML=e.data),
        # Somebody else's origin.
        %q(if(u.origin!==A)return;el.innerHTML=e.data),
      ].each { |body| js.call(listen.call(body)).map(&.[1]).should eq([medium]), body }
    end

    it "knows the check of a sender however a compiler or a list writes it" do
      listen = ->(body : String) { js.call("window.addEventListener(\"message\",function(e){#{body}});") }
      sink = "n.innerHTML=e.data.html"
      ["if(-1!==t.indexOf(e.origin)){#{sink}}", "if(-1===t.indexOf(e.origin))return;#{sink}", "if(0>t.indexOf(e.origin))return;#{sink}", "-1<t.indexOf(e.origin)&&(#{sink})",
       "var origin=e.origin||e.originalEvent.origin;if(origin!==\"https://widget.example.net\")return;#{sink}",
       "const {origin:o,data:d}=e;if(o!==A)return;#{sink}", "const h=new URL(e.origin).hostname;if(!HOSTS.includes(h))return;#{sink}",
       "var s=e.source;if(s!==frame.contentWindow)return;#{sink}",
       "(0,r.isTrustedOrigin)(e.origin)&&(#{sink})",
       "var t;e.source===(null===(t=r.current)||void 0===t?void 0:t.contentWindow)&&(#{sink})",
       "var t;if(e.source!==((t=r.current)===null||t===void 0?void 0:t.contentWindow))return;#{sink}",
       "e.origin!==t?console.warn(\"x\"):#{sink}", "return !A.includes(e.origin)?0:(#{sink})", "return A.includes(e.origin)?(#{sink}):0", "e.origin===t?#{sink}:console.warn(\"x\")", "if(e.origin!==t){log()}else{#{sink}}", "if(e.origin!==t)log();else #{sink}",
       "e.origin===`https://search.example.net`&&(#{sink})"].each { |body| listen.call(body).should be_empty, body }
    end

    it "does not take what only looks like one for a check" do
      listen = ->(body : String) { js.call("window.addEventListener(\"message\",function(e){#{body}});") }
      sink = "n.innerHTML=e.data.html"
      ["if(-1===t.indexOf(e.origin)){#{sink}}", "if(-1!==t.indexOf(e.origin))return;#{sink}",
       "var o=e.origin;console.log(o);#{sink}", "var o=e.data.origin;if(o!==A)return;#{sink}", "var o=e.origin;o=e.data.o;if(o!==A)return;#{sink}",
       "var o=e.origin;if(o.indexOf(\"acme.test\")<0)return;#{sink}", "var o=e.origin;list.forEach(function(o){if(o!==A)return});#{sink}",
       "var s=e.source;if(s!==window.parent)return;#{sink}", "e.source===(null===(t=window.opener)||void 0===t?void 0:t)&&(#{sink})",
       "if(e.source===null){#{sink}}", "return !A.includes(e.origin)?(#{sink}):0", "var t=!A.includes(e.origin)?(#{sink}):0", "e.origin===t?log():#{sink}", "e.origin!==t?#{sink}:log()", "if(e.origin!==t)log();#{sink}",
       "e.origin===`https://${e.data.host}`&&(#{sink})", "x?log(e.origin):#{sink}"].each { |body| listen.call(body).should_not be_empty, body }
    end

    it "takes messageEvent for a window's only in the snippet's own call" do
      js.call(%q(eventer(messageEvent,function(t){el.innerHTML=t.data},false);)).should_not be_empty
      js.call(%q(this.socket.on(messageEvent,function(t){el.innerHTML=t.data});)).should be_empty
    end

    it "still reports a redirect to a decoded or optional cut of the path" do
      {
        %q(location.href=decodeURIComponent(window.location.pathname.slice(1));),
        %q(location.href=u||location.pathname.slice(4);),
        %q(location.href=ok?location.pathname.slice(4):"/";),
        %q(location.href=(location.pathname.substring(3));),
        %q(fetch(location.pathname.slice(1)).then(r=>r.text()).then(t=>el.innerHTML=t);),
      }.each { |code| js.call(code).map(&.[1]).should eq([medium]), code }
      js.call(%q(location.href="/app/"+location.pathname.slice(4);)).should be_empty
    end

    it "lowers a source that only the page itself writes" do
      js.call("el.innerHTML=document.cookie").should eq([{"document.cookie → innerHTML", low}])
      js.call(%q(location.href=sessionStorage.getItem("returnTo")||"/")).should eq([{"web storage → location assignment", low}])
      js.call("el.innerHTML=history.state.html").should eq([{"history.state → innerHTML", low}])
      js.call("el.innerHTML=window.name").should eq([{"window.name → innerHTML", medium}])
    end

    it "does not report a navigation to the page's own origin" do
      {
        %q(window.location.href=window.location.origin+"/search?q="+new URLSearchParams(location.search).get("q");),
        %q(location.replace(location.origin+"/#/"+location.hash.slice(1));),
        %q(location.href=location.protocol+"//"+location.host+"/a?q="+location.hash.slice(1);),
        %q(location.href="//"+location.host+"/a?q="+location.hash.slice(1);),
        %q(location.href=`${location.origin}/a?q=${location.hash.slice(1)}`;),
        %q(location.href="".concat(location.origin,"/a?q=").concat(location.hash.slice(1));),
      }.each { |code| js.call(code).should be_empty, code }
      {
        %q(location.href=location.origin+location.hash.slice(1);),
        %q(location.href="/"+location.hash.slice(1);),
        %q(location.href="//"+location.hash.slice(1);),
        %q(location.href="https://"+location.hash.slice(1);),
      }.each { |code| js.call(code).should eq([{"location.hash → location assignment", medium}]), code }
    end

    it "does not take a page that rewrites its own URL for a redirect" do
      {
        %q(location.href="https"+location.href.slice(4);),
        %q(location.href="https://"+window.location.href.substring(7);),
        %q(location.href="https://"+location.href.split("//")[1];),
        %q(location.href="https:"+location.href.split(":")[1];),
        %q(location.replace(`https:${location.href.split("http:")[1]}`);),
        %q(location.href="/"+location.pathname.split("/")[1]+"/login";),
        %q(location.href=`/${location.pathname.split("/")[1]}/login`;),
        %q(location.href="/"+lang+location.pathname.substring(3)+location.search;),
        %q(location.href=location.pathname.split("/").slice(0,-1).join("/");),
      }.each { |code| js.call(code).should be_empty, code }
      {
        %q(location.href=location.href.split("next=")[1];),
        %q(location.href=location.href.substring(location.href.indexOf("u=")+2);),
        %q(location.href=location.pathname.split("/out/")[1];),
        %q(location.href=location.pathname.slice(4);),
        %q(location.href="/"+location.href.split("#/")[1];),
        %q(location.href="/"+location.pathname.split("/go")[1]+"/x";),
        %q(location.href="https://"+location.href.split("#")[1];),
      }.each { |code| js.call(code).should eq([{"location.href → location assignment", medium}]), code }
    end

    it "does not take a function bound to a value for a string of code" do
      {
        "setTimeout(this.go.bind(this,location.hash),100);",
        "setTimeout($.proxy(this.go,this,location.hash),100);",
        "setTimeout(_.partial(go,location.hash),100);",
      }.each { |code| js.call(code).should be_empty, code }
      js.call(%q(setTimeout("go('"+location.hash.slice(1)+"')",0);)).size.should eq(1)
      js.call("setTimeout(location.hash.slice(1),0);").size.should eq(1)
    end

    it "does not carry a source into a sink that takes a constant" do
      {
        %q(h=location.hash,h&&go(h),el.innerHTML="Step 2";),
        %q(s.page=location.href,ga("send",s),el.innerHTML="";),
      }.each { |code| js.call(code).should be_empty, code }
      {
        %q(h=location.hash,el.innerHTML="<b>"+h+"</b>";),
        %q(h=location.hash,el.innerHTML=`<b>${h}</b>`;),
        %q((e=>el.innerHTML=e)(location.hash);),
      }.each { |code| js.call(code).size.should eq(1), code }
    end
  end

  describe "what a source is used for" do
    it "follows no value out of a search for it" do
      with_store do |store|
        {
          %q(location.href=(location.href+"").replace(location.hash,"");),
          %q(location.href=location.href.substr(0,location.href.indexOf("#"));),
          %q(el.innerHTML=tpl.split(location.hash)[0];),
        }.each { |code| dom(store, body: html_script(code)).should be_empty, code }
        {
          %q(el.innerHTML=tpl.replace("%s",location.hash);),
          %q(el.innerHTML=location.hash.replace("#","");),
          %q(el.innerHTML=decodeURIComponent(location.hash.split("=")[1]);),
        }.each { |code| dom(store, body: html_script(code)).size.should eq(1), code }
      end
    end

    it "knows a `.data` that is no message's by where its name comes from" do
      with_store do |store|
        listen = %q(window.addEventListener("message",e=>{});)
        dom(store, body: html_script(%q(function go(t){var e=t.retJson,n=e.ret;location.href=e.data.url}) + listen)).should be_empty
        dom(store, body: html_script(%q(function go(t){var e=t.originalEvent;location.href=e.data.url}) + listen)).size.should eq(1)
        dom(store, body: html_script(%q(function go(t){{var e=t.retJson;}location.href=e.data.url}) + listen)).size.should eq(1)
      end
    end

    it "reads the indirect and the optional call of eval" do
      with_store do |store|
        [%q((0,eval)(location.hash.slice(1));), %q(eval?.(location.hash.slice(1));)].each do |code|
          dom(store, body: html_script(code)).size.should eq(1), code
        end
        dom(store, body: html_script(%q((0,medieval)(location.hash.slice(1));))).should be_empty
      end
    end

    it "reads the event of an inner handler whose name an outer value has too" do
      with_store do |store|
        {
          %q(const e=window.parent;window.addEventListener("message",(e=>{box.innerHTML=e.data.html}));),
          %q(function n(t){var e=t.options;window.addEventListener("message",function(e){box.innerHTML=e.data})}),
          # A name its author chose for what it holds.
          %q(window.addEventListener("message",t=>{var n=JSON.parse(t.data);var msg=n.params;box.innerHTML=msg.data});),
        }.each { |code| dom(store, body: html_script(code)).size.should eq(1), code }
      end
    end

    it "tells a library's replace and split from a string's own" do
      with_store do |store|
        {
          %q(box.innerHTML=_.replace(location.hash,"#","");), %q(document.write(_.split(location.search,"q=")[1]);),
          %q(box.innerHTML=S.replace(location.hash,"#","");), %q(box.innerHTML=a.default.split(location.hash,"#")[1];),
          %q(box.innerHTML=tpl.replace(/[^[]+/,location.hash);),
        }.each { |code| dom(store, body: html_script(code)).size.should eq(1), code }
        dom(store, body: html_script(%q(box.innerHTML=tpl.replace(location.hash,"");))).should be_empty
      end
    end

    it "knows an escaper that a bundler calls indirectly, or that is written out by hand" do
      with_store do |store|
        {
          "box.innerHTML=(0,r.sanitize)(location.hash.slice(1))", "box.innerHTML=(0, util_1.escapeHtml)(location.hash.slice(1))",
          "box.innerHTML=Handlebars.Utils.escapeExpression(location.hash)", "box.append(document.createTextNode(location.hash))",
          %q(box.innerHTML=new URLSearchParams(location.search).get("q").replace(/&/g,"&amp;").replace(/</g,"&lt;").replace(/>/g,"&gt;")),
          %q(box.innerHTML="<b>"+(p.get(location.hash)||"").replace(/[&<>"']/g,esc)+"</b>"), %q(box.innerHTML=location.hash.replace(/[^\w-]/g,"")),
          %q(box.innerHTML="<a title='"+location.hash.replace(/[<>"']/g,"")+"'>"), %q(box.innerHTML=location.hash.replaceAll("<","&lt;")),
          %q(box.innerHTML='<a href="/search?q='+location.hash.replace(/[<>"']/g,"")+'">'), %q(box.innerHTML='<p data-src="'+location.hash.replace(/[<>"']/g,"")+'">'),
          %q(box.innerHTML=`<a href="/search?q=${location.hash.replace(/[<>"']/g,"")}">`), %q(box.innerHTML="<p>"+location.hash.replace(/</g,"&lt;")+"</p>"+atob(T)),
        }.each { |code| dom(store, body: html_script(code)).should be_empty, code }
        {
          "box.innerHTML=(0,i.default)(location.hash.slice(1))", "box.innerHTML=(1,r.sanitize)(location.hash.slice(1))",
          %q(box.innerHTML=location.hash.replace(/</,"&lt;")), %q(box.innerHTML=location.hash.replace(/<script>/g,"")),
          %q(box.innerHTML=location.hash.replace(/<[^>]+>/g,"")), %q(box.innerHTML=location.hash.replace(/[^<\w]/g,"")),
          %q(box.innerHTML="<a title='"+location.hash.replace(/</g,"&lt;")+"'>"), %q(box.innerHTML=location.hash.replace(/&/g,"&amp;")),
          %q(box.innerHTML=decodeURIComponent(location.hash.replace(/</g,"&lt;"))),
          # Only the first of them goes, or the value needs none where it stands.
          %q(box.innerHTML=location.hash.slice(1).replace("<","&lt;").replace(">","&gt;")),
          %q(document.write('<iframe src="'+location.search.replace(/[<>"']/g,"")+'">')), %q(box.innerHTML="<input value="+location.hash.replace(/[<>"']/g,"")+">"),
          %q(box.innerHTML='<a onclick="go('+location.hash.replace(/[<>"']/g,"")+')">'), %q(box.innerHTML="<input value=".concat(location.hash.replace(/[<>"']/g,""),">")),
          %q(document.write('<script>var a='+location.search.replace(/[<>"']/g,"")+'<\/script>')), %q(box.innerHTML="<"+location.hash.replace(/[<>"']/g,"")+">"),
          # A quote leaves the attribute that a name takes the value to, and the `>` in front is code.
          %q(q=location.hash.slice(1).replace(/</g,"&lt;"),box.innerHTML='<a title="'+q+'">'),
          %q(box.innerHTML='<a title="'+(a>b?location.hash.replace(/</g,"&lt;"):"")+'">'),
          # Decoded behind it.
          %q(box.innerHTML=location.search.replace(/</g,"").split("&").map(decodeURIComponent)[0]), %q(box.innerHTML=atob(location.hash.slice(1).replace(/</g,""))),
          %q(box.innerHTML=location.hash.replace(/</g,"&lt;").replace(/&lt;/g,"<")),
        }.each { |code| dom(store, body: html_script(code)).size.should eq(1), code }
      end
    end

    it "takes a value behind a unary plus for a number" do
      with_store do |store|
        {
          "box.innerHTML=`Page ${+new URLSearchParams(location.search).get('page')}`", "box.innerHTML='a'+ +location.hash.slice(1)",
          "var n=+(location.hash.slice(1));box.innerHTML=n", "box.innerHTML=f(+location.hash.slice(1))",
        }.each { |code| dom(store, body: html_script(code)).should be_empty, code }
        {"box.innerHTML='a'+location.hash.slice(1)", "box.innerHTML=f()+location.hash", "box.innerHTML=x++ +location.hash"}.each do |code|
          dom(store, body: html_script(code)).size.should eq(1), code
        end
      end
    end

    it "takes an awaited request for the page itself for a refresh" do
      with_store do |store|
        {
          "box.innerHTML=await(await fetch(location.href)).text()", "$.get(location.href,t=>{box.innerHTML=t})",
          "box.innerHTML=(await (0,r.get)(location.href,{headers:h})).data",
          %q($.get(updateParam(location.href,"page",n),d=>$("#list").html(d))), %q($.post(location.href,"refresh",d=>$("#list").html(d))),
          %q($.get(location.href,d=>($("#n").off("click","a",go),$("#list").html(d)))),
        }.each do |code|
          dom(store, body: html_script(code)).should be_empty, code
        end
        {
          "box.innerHTML=await(await fetch(location.hash.slice(1))).text()",
          "box.innerHTML=await(await fetch(new URL(location.href).searchParams.get('u'))).text()",
          # The script's own `get`, which takes a value out of the URL.
          %q($("#a").html(get(location.href,"msg"))), %q(location.href=get(location.href,"next")), %q(box.innerHTML=(0,r.get)(location.href,"msg")),
          %q(box.innerHTML=get(location.href,k)), %q(box.innerHTML=_.get(url.parse(location.href,true),"query.name")),
        }.each { |code| dom(store, body: html_script(code)).size.should eq(1), code }
      end
    end

    it "takes a path or a query behind a base the app keeps under a name for the app's own" do
      with_store do |store|
        {
          %q(location.href=e+"?utm_source="+new URLSearchParams(location.search).get("utm_source")), %q(location.href=ctx+"/order/detail.do?no="+location.hash.slice(1)),
          %q(location.href=`${n.apiUrl}/signup?ref=${location.hash.slice(1)}`), %q(location.href="".concat(n.apiUrl,"/oauth?state=").concat(location.hash.slice(1))),
          %q(window.open(e+"?sid="+location.hash.slice(1))), %q(location.href=`${i}/users/${location.hash.slice(1)}`),
          %q(window.location.href="".concat(window.location.pathname,"?tab=").concat(location.hash.slice(1))),
        }.each { |code| dom(store, body: html_script(code)).should be_empty, code }
        {
          "location.href=e+location.hash.slice(1)", %q(location.href=e+"/"+location.hash.slice(1)), %q(location.href=(a?b:c)+location.hash.slice(1)),
          %q(t=location.hash.slice(1),location.href=t+"?a="+t), %q(location.href=location.hash.slice(1)+"?a="+e), %q(location.href=`${location.hash.slice(1)}?a=${e}`),
          %q(location.href=e+"//"+location.hash.slice(1)), %q(location.href="".concat(location.pathname,location.hash.slice(1))),
          %q(location.href=f(e+"?a=",location.hash.slice(1))), %q(location.href=e+"?a"==="b"?location.hash.slice(1):"/"),
        }.each { |code| dom(store, body: html_script(code)).size.should eq(1), code }
      end
    end

    it "follows a name into a location only where the location reads it" do
      with_store do |store|
        {
          # A widely embedded ad tag, which takes its own flag off the URL.
          %q(document&&window.location.hash&&(a=je.exec(window.location.hash))&&4===a.length&&(r="enable"===a[1],a=Number(a[3]),window.location.href=window.location.href.substr(0,window.location.href.indexOf("#")));),
          %q(a=location.hash.slice(1),window.location.href=window.location.origin+"/x";),
        }.each { |code| dom(store, body: html_script(code)).should be_empty, code }
        {
          "location.hash&&(a=location.hash.slice(1))&&(r=1,window.location.href=a);", "a=location.hash.slice(1),b=[a],c=b.join(''),location.href=c;",
          "o.push(location.hash.slice(1)),location=o[0];", "this.a=location.hash.slice(1),location.href=this.a;",
          "window.next=location.hash.slice(1),location.href=window.next;", "self.next=location.hash.slice(1),k=1,document.location=self.next;",
        }.each { |code| dom(store, body: html_script(code)).size.should eq(1), code }
      end
    end

    it "tells a helper that changes the page's URL from one that reads it" do
      with_store do |store|
        {
          %q(location=$.param.querystring(location.href,"lang=en")), %q(location.href=URL_add_parameter(location.href,"sort","asc")),
          %q(location.href=getUrlWithParam(location.href,"a","b")), %q(location.href=getUrlWithoutParam(location.href,"a")),
        }.each { |code| dom(store, body: html_script(code)).should be_empty, code }
        {
          %q(location.href=getParam(location.href,"next")), %q(location.href=$.url(location.href).param("next")), %q(location.href=getParamWithDefault(location.href,"next")),
          %q(location.href=$.param.querystring(location.href)),
          %q(location.href=getUrlSettingsParam(location.href,"next")), %q(location.href=getParamFromUrlAddress(location.href,"next")),
          %q(location.href=querystring("returnUrl",location.href)),
        }.each { |code| dom(store, body: html_script(code)).size.should eq(1), code }
      end
    end
  end

  it "tells the event of a message from another object with data" do
    with_store do |store|
      {
        # A socket and a worker have one peer, and the options of a request are given their data.
        %q(ws.addEventListener("message",e=>{x.innerHTML=e.data});), %q(var w=new Worker("a.js");w.onmessage=function(e){x.innerHTML=e.data};),
        %q(this.c=new BroadcastChannel("a");this.go();this.c.onmessage=(e)=>{x.innerHTML=e.data};),
        %q(function send(e){e.data=e.data||{};x.innerHTML=e.data}), %q(fn=function(){var e=this;x.innerHTML=e.data}),
      }.each { |code| {code, dom(store, body: html_script(code)).size}.should eq({code, 0}) }
      {
        %q(window.onmessage=function(e){x.innerHTML=e.data};), %q(frame.contentWindow.addEventListener("message",e=>{x.innerHTML=e.data});),
        %q(ws.onmessage=function(e){log(e)};window.addEventListener("message",function(e){x.innerHTML=e.data});),
        # Any other name may be the window's.
        %q(var n="undefined"!=typeof window?window:this;n.addEventListener("message",e=>{x.innerHTML=e.data});),
        %q(window.addEventListener("message",e=>{p=e.ports[0];p.onmessage=e=>{x.innerHTML=e.data}});),
        %q($(window).on("message",function(e){e.data=e.originalEvent.data;x.innerHTML=e.data});),
        %q(window.onmessage=e=>{e.data=JSON.parse(e.data);x.innerHTML=e.data};),
      }.each { |code| {code, dom(store, body: html_script(code)).size}.should eq({code, 1}) }
    end
  end

  it "knows more ways to run or write markup" do
    with_store do |store|
      {
        %q(Function(location.hash.slice(1))()), %q($.globalEval(location.hash.slice(1))), %q(s.bypassSecurityTrustHtml(location.hash.slice(1))),
        %q($("#a").replaceWith("<b>"+decodeURIComponent(location.hash)+"</b>")), %q(h("div",{innerHTML:decodeURIComponent(location.hash)})),
      }.each { |code| {code, dom(store, body: html_script(code)).size}.should eq({code, 1}) }
      [%q(Function("return this")()), %q(isFunction(location.hash)), %q($("#a").replaceWith(node)), %q(h("div",{innerHTML:"<b>x</b>"}))]
        .each { |code| {code, dom(store, body: html_script(code)).size}.should eq({code, 0}) }
    end
  end

  it "reads the message of a handler that assigns to it" do
    with_store do |store|
      ["function h(e){e.data=decode(e.data);box.innerHTML=e.data}window.addEventListener(\"message\",h);",
       "onmessage=function(e){e.data=decode(e.data);box.innerHTML=e.data};"].each do |code|
        {code, probe_codes_of(dom(store, body: html_script(code))).includes?("dom_xss")}.should eq({code, true})
      end
    end
  end

  it "reads no member of a parameter object that something else went into" do
    with_store do |store|
      found = ->(code : String) { probe_codes_of(dom(store, body: html_script(code))).includes?("dom_xss") }
      all = "const p=qs.parse(location.search);"
      {"p.page=parseInt(p.page,10)||1;el.innerHTML=`Page ${p.page}`" => false, "p.q=escapeHtml(p.q);el.innerHTML=p.q" => false, "p.next=\"/home\";location.href=p.next" => false,
       "for(const k in p){p[k]=escapeHtml(p[k])}el.innerHTML=p.name" => false, "if(!isValidParams(p))return;location.href=p.next" => false,
       "p.page=parseInt(p.page)||1;el.innerHTML=p.name" => true, "if(!p.next)p.next=\"/home\";location.href=p.next" => true, "p.next=p.next||\"/home\";location.href=p.next" => true, "if(p)location.href=p.next" => true}
        .each { |code, is| {code, found.call(all + code)}.should eq({code, is}) }
    end
  end

  it "knows the parsers of parameters from others" do
    with_store do |store|
      found = ->(code : String) { probe_codes_of(dom(store, body: html_script(code))).includes?("dom_xss") }
      {"const v=semver.parse(new URLSearchParams(location.search).get(\"v\"));el.innerHTML=v.major" => false, "const r=UrlPattern.parse(location.hash);el.innerHTML=r.view" => false,
       "const ids=JSON.parse(decodeURIComponent(location.hash.slice(1)));el.innerHTML=ids.length+\" items\"" => false, "const v=n.parse(new URLSearchParams(location.search).get(\"v\"));el.innerHTML=v.major" => false,
       "const s=JSON.parse(decodeURIComponent(location.hash.slice(1)));el.innerHTML=s.name" => true, "var t=r.parse(window.location.search);el.innerHTML=t.name" => true,
       "const t=n.default.parse(location.search.slice(1));el.innerHTML=t.name" => true, "const t=queryString.parse(location.hash);el.innerHTML=t.name" => true}
        .each { |code, is| {code, found.call(code)}.should eq({code, is}) }
      # Many names taken apart leave the rest of the page its share.
      taken = (0...8).join { |i| "function f#{i}(){const{page:a,size:b,sort:c,q:d,from:e,to:t,tab:n,lang:r}=qs.parse(location.search);return a+b+c+d+e+t+n+r}" }
      found.call("#{taken}function g(){const z=new URLSearchParams(location.search).get(\"next\");if(z)location.href=z}").should be_true
    end
  end

  it "follows a name through a statement to the value the sink takes" do
    with_store do |store|
      {
        # Real ones: a hotkey script, a shop's campaign tag and a console maker's page switch.
        %q(r=new URL(location.href).searchParams.get("p"),r=Number(r),location.href=make({page:r-1})),
        %q(e=location.hash.slice(1),t=a+1,log(e),location.href=t+"/index.html"),
        %q(q=location.search.slice(1),q=q+"&x=1",location.replace(base+q)),
        %q(q=new URLSearchParams(location.search).get("q"),location.href=cfg.url+"?q="+q),
        %q(q=location.hash.slice(1),window.open(base+"/"+c+q)),
        %q(e=location.hash.slice(1),"a"===e?location.href=c+"/a.html":"b"===e&&(location.href=c+"/b.html")),
        %q(e=location.hash.slice(1),log(e),e=cfg.title,el.innerHTML=e),
        %q(e=location.hash.slice(1),log(e),list.map(x=>el.innerHTML=x)),
      }.each { |code| dom(store, body: html_script(code)).should be_empty, code }
      {
        %q(r=new URL(location.href).searchParams.get("p"),k=1,location.href=r),
        %q(q=location.hash.slice(1),k=q||"/",location.assign(k)),
        %q(q=location.hash.slice(1),location.href="https://"+q),
        %q(q=location.hash.slice(1),window.open(q+"?x="+c)),
        %q(e=location.hash.slice(1),t=e.trim(),el.innerHTML="<b>"+t),
        %q(e=location.hash.slice(1),log(e),e=e.trim(),el.innerHTML=e),
        %q(e=location.hash.slice(1),c&&(e=cfg.title),el.innerHTML=e),
        %q(e=location.hash.slice(1),e.split("&").map(x=>el.innerHTML=x)),
        %q(e=location.hash.slice(1),[e].forEach((x,i)=>c=x),el.innerHTML=c),
        %q(e=location.hash.slice(1),$.each(e.split("&"),(i,x)=>c=x),el.innerHTML=c),
        %q(c?el.innerHTML=location.hash.slice(1):log(c)),
      }.each { |code| dom(store, body: html_script(code)).size.should eq(1), code }
    end
  end

  it "takes an attribute in double quotes that is built from pieces for one" do
    with_store do |store|
      {
        %q($("#q").html('<img src="'+base+"qr?url="+encodeURIComponent(window.location.href)+'" alt="">')),
      }.each { |code| dom(store, body: html_script(code)).should be_empty, code }
      {
        %q($("#q").html('<img src="'+base+"qr?url="+decodeURIComponent(location.hash.slice(1))+'" alt="">')),
        %q($("#q").html("<img src='"+base+"qr?url="+encodeURIComponent(window.location.href)+"' alt=''>")),
        %q($("#q").html('<img src="'+base+'">'+decodeURIComponent(location.hash.slice(1)))),
        %q(el.innerHTML = '<a href="' + "javascript:go(" + encodeURIComponent(location.hash.slice(1)) + ')">';),
        %q(el.innerHTML='<a href="'+'javascript:go('+encodeURIComponent(location.hash.slice(1))+')">'),
      }.each { |code| dom(store, body: html_script(code)).size.should eq(1), code }
    end
  end

  it "knows jQuery's html() by its one argument" do
    with_store do |store|
      {
        %q(t=location.hash.slice(1);t=e.clean.html(t,e.opts.tags,e.opts.attrs)),
      }.each { |code| dom(store, body: html_script(code)).should be_empty, code }
      {
        %q($("#a").html(location.hash.slice(1))),
        %q($("#a").html(f(location.hash.slice(1),c))),
        %q($("#a").html(location.hash.slice(1),!0)),
        # As a formatter writes it.
        "$(\"#a\").html(\n  \"Results for \" + new URLSearchParams(location.search).get(\"q\"),\n);",
        "$(\"#a\").html(\n  `<b>${decodeURIComponent(location.hash.slice(1))}</b>, sorted by date`,\n);",
      }.each { |code| dom(store, body: html_script(code)).size.should eq(1), code }
    end
  end

  it "knows a match of the front of the page's own address" do
    with_store do |store|
      {
        %q(var t=document.location.href.match(/(^[^#]*)/);$("base").attr("href",t[1])),
        %q(var t=location.href.match(/^https?:\/\/[^\/]+/);location.href=t[0]+"/x"),
      }.each { |code| dom(store, body: html_script(code)).should be_empty, code }
      {
        %q(var t=location.href.match(/next=([^&]*)/);location.href=t[1]),
        %q(var t=location.href.match(/^[^#]*#(.*)$/);location.href=t[1]),
        # The hash is in those as well, or the second choice finds it.
        %q(var m = location.href.match(/^[^#]*#.*/); el.innerHTML = decodeURIComponent(m[0]);),
        %q(var m=decodeURIComponent(location.href).match(/(^.*$)/);el.innerHTML=m[1]),
        %q(var t=location.href.match(/^.*next=|[^=]+$/);location.href=t[0]),
      }.each { |code| dom(store, body: html_script(code)).size.should eq(1), code }
    end
  end

  it "tells a function that adds to the query from one that reads it" do
    with_store do |store|
      {
        %q(location.href=(0,c.f)(location.search,!1,o.Y2,"badge")),
        %q(location.href=addParam(location.search,"a","b")),
      }.each { |code| dom(store, body: html_script(code)).should be_empty, code }
      {
        %q(location.href=(0,c.f)(location.search,"next")),
        %q(location.href=(0,c.f)(location.search)),
        %q(location.href=getNext(location.search)),
        # What is read off the result was in the query, and a hash without its sign is an address.
        %q(window.location = createSearchParams(window.location.search).get("redirect") || "/";),
        %q(location.href = qs.parse(location.search, { ignoreQueryPrefix: true }).next;),
        %q(location.href=(0,c.p)(location.search,{ignoreQueryPrefix:!0}).next),
        %q(location.href=n.p(location.search,!0).next),
        %q(window.location.href = stripHash(window.location.hash);),
        %q(location.href=removeLeadingHash(location.hash)),
        %q(location.href=createRedirectUrl(location.search,c)),
        %q(location.href=buildNextUrl(location.search)),
      }.each { |code| dom(store, body: html_script(code)).size.should eq(1), code }
    end
  end

  it "takes no ':' of a regex literal for that of a choice" do
    with_store do |store|
      {
        %q(window.location.href = /^javascript:/i.test(next()) ? "/" : new URLSearchParams(location.search).get("next");),
        "var u = /^#redirect:/.test(location.hash) ? location.hash.slice(10) : \"/\";\nwindow.location.href = u;",
        %q(u=/^#redirect:/.test(location.hash)?location.hash.slice(10):"/",location.href=u),
        %q(location.href=/^#redirect:(.+)$/.exec(location.hash)[1]),
        %q(var t=/^[/:]html:(.*)$/.exec(location.hash);el.innerHTML=t[1]),
        %q(t=c?/^[a-z]+:/.exec(location.hash):0,el.innerHTML=t),
        # `?.5` is no `?.`.
        %q(e=a?.5:new URLSearchParams(location.search).get("next"),location.href=e),
      }.each { |code| dom(store, body: html_script(code)).size.should eq(1), code }
      dom(store, body: html_script(%q(addEventListener("message",e=>{t=/^html:(.*)$/.exec(e.data),el.innerHTML=t[1]})))).size.should eq(1)
      {
        %q(c?a=1:b=location.hash,el.innerHTML=a),
        %q(c?a=x/2:b=location.hash,el.innerHTML=a),
        %q(c?el.innerHTML=x/2:y/b(location.hash)),
      }.each { |code| dom(store, body: html_script(code)).should be_empty, code }
    end
  end

  it "reads a script that ends within a choice" do
    with_store do |store|
      code = "a.innerHTML=location.hash.slice(1);\nfunction z(){b.innerHTML=location.search.slice(1)+a?"
      {code, "#{code}.", "#{code}?", "#{code}c:"}.each do |text|
        dom(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: application/javascript\r\n\r\n", target: "/a.js", content_type: "application/javascript",
          body: text).size.should eq(2), text
      end
    end
  end

  it "keeps a name that the other branch sets" do
    with_store do |store|
      {
        %q(var t, e; a ? (t = 1, e = location.hash.slice(1)) : (t = 0, e = "/"), el.innerHTML = e;),
        %q(a?(t=1,e=new URLSearchParams(location.search).get("next")):(t=0,e="/"),location.href=e),
        %q(a?(e=location.hash.slice(1),g()):(g(),e="y"),el.innerHTML=e),
        %q(a&&(e=location.hash.slice(1),g()),b&&(g(),e=""),el.innerHTML=e),
      }.each { |code| dom(store, body: html_script(code)).size.should eq(1), code }
      {
        %q(a&&(e=location.hash.slice(1),g(e)),e="",el.innerHTML=e),
        %q(e=location.hash.slice(1),g(e),e="",el.innerHTML=e),
      }.each { |code| dom(store, body: html_script(code)).should be_empty, code }
    end
  end

  it "leaves a name in a URL its say until a path or a host has ended in front of it" do
    with_store do |store|
      value = %q(t=new URLSearchParams(location.search).get("next"),)
      {
        %q(n=(0,a.decode)(t),location.href=n), %q(location.href=u()(t)), %q(location.href=Object(r.a)(t)), %q(location.href=r[0](t)),
        %q(window.location.href = location.protocol + "//" + t), %q(location.href=(s?"https://":"http://")+t), %q(location.href="http"+(s?"s":"")+"://"+t),
        %q(window.location.href = window.location.origin + t), %q(location.href="https://www.example.com"+t), "location.href=`${location.origin}${t}`",
        %q(location.href=go("login",t)), %q(location.href=await resolve(t)), %q(location.href="".concat(location.origin).concat(t)), %q(location.href=(c,t)),
        %q(location.href=cfg.base+t), %q(s.set("u",t),location.href=s.get("u")), %q(l.splice(0,0,t),location.href=l[0]),
      }.each { |code| dom(store, body: html_script(value + code)).size.should eq(1), code }
      {
        %q(window.location.href = location.origin + "/x" + t), %q(location.href=c?"https://www.example.com/"+t:"/"), "location.href=c?`${base}/x?u=${t}`:c",
        %q(location.href=base+"/x/"+(a?t:b)), %q(location.href=f("/list","page",t)), %q(location.href=f(location.href,"page",t)),
        %q(location.href=c?"/x?u=%s".replace("%s",t):"/"), %q(location.href=c?"".concat(base,"/x?u=").concat(t):"/"), %q(location.href=c?"page-"+t:"/"),
        %q(location.href=c?["/x",t].join("/"):"/"), %q(n=base+"?u="+t,location.href=n),
        %q(s.set("u",t),location.href="/x?"+s), %q(u.searchParams.set("u",t),location.href=u.href),
      }.each { |code| dom(store, body: html_script(value + code)).should be_empty, code }
    end
  end

  it "takes a choice in front of a name for settled only when each half of it is" do
    with_store do |store|
      value = %q(t=new URLSearchParams(location.search).get("next"),)
      {
        %q(location.href=(t.startsWith("http")?"":"/app/")+t), %q(location.href=(0===t.indexOf("http")?"":"https://www.example.com/")+t),
        %q(window.location.href = (/^https?:/.test(t) ? "" : "/app/") + t), "location.href=`${t.includes(\"://\")?\"\":\"/app/\"}${t}`",
        %q(location.href="".concat(c?"":"/app/").concat(t)), %q(location.href="".concat(c?"":"/app/",t)), %q(n=(c?"":"/app/")+t,location.href=n),
        %q(location.href=(s?"https://":"/x/")+t), %q(location.replace((c?"//":"/app/")+t)), %q(window.open((a?b:"/app/")+t)), %q(location.href=(a||"/app/")+t),
        %q(location.href=(a&&"/app/")+t), %q(location.href=(a?"/app/":"")+t), %q(location.href=(c?"":"https://")+"example.com"+t),
        %q(location.href=(a?"":b?"/x/":"/y/")+t), %q(location.href="{next}?ok=1".replace("{next}",t)), %q(location.href=["/home",t][i]), %q(location.href=["/home",t].pop()),
      }.each { |code| dom(store, body: html_script(value + code)).size.should eq(1), code }
      {
        %q(location.href=(c?"/a/":"/b/")+t), %q(location.href="/x/"+(c?"a":"b")+t), "location.href=`/x/${c?\"a\":\"b\"}${t}`", %q(location.href="/x?u=".concat(c?"a":"b").concat(t)),
        %q(location.href=u+(u.includes("?")?"&":"?")+"u="+t), %q(location.href=(s?"https://":"http://")+"example.com/"+t), %q(location.href="/r?u=%s".replace("%s",t)),
      }.each { |code| dom(store, body: html_script(value + code)).should be_empty, code }
      # A piece of the query is no query, which has its `?` in front of it.
      [%q(.slice(5)), %q(.replace("?url=","")), %q(.substring(location.search.indexOf("url=")+4)), %q(.substr(1).split("&")[0])]
        .each { |cut| dom(store, body: html_script("t=location.search#{cut},location.href=pre+t")).size.should eq(1), cut }
      {"", ".slice(1)", %q(.replace("?",""))}.each { |cut| dom(store, body: html_script("t=location.search#{cut},location.href=pre+t")).should be_empty, cut }
    end
  end

  it "follows a name into what makes markup of it and what keeps it" do
    with_store do |store|
      value = %q(q=location.hash.slice(1),)
      {
        %q(el.innerHTML = interpolate("No results for %s", [q])), %q(el.innerHTML=Mustache.render("<b>{{{q}}}</b>",q)), %q(el.innerHTML=await marked.parse(q)),
        %q(el.innerHTML=(0,r.t)("title",q)), %q(m.set("x",q),el.innerHTML=m.get("x")), %q(m.add(q),m.forEach(x=>el.innerHTML+=x)),
        %q(a.splice(0,0,q),el.innerHTML=a.join("")), %q(Object.assign(s,q),el.innerHTML=s.html), %q(Promise.resolve(q).then(t=>el.innerHTML=t)),
      }.each { |code| dom(store, body: html_script(value + code)).size.should eq(1), code }
      {
        %q(el.innerHTML=await api.find(q)), %q(el.innerHTML=await api.search(q)), %q(client.users.list(q).then(t=>el.innerHTML=t)), %q(m.set("x",q),el.innerHTML=n.get("x")),
      }.each { |code| dom(store, body: html_script(value + code)).should be_empty, code }
    end
  end

  it "walks a long run of assignments in one statement" do
    with_store do |store|
      dom(store, body: html_script("e=location.hash.slice(1),#{"a=" * 60}e,el.innerHTML=a")).size.should eq(1)
      dom(store, body: html_script("e=location.hash.slice(1),#{"a=" * 60}b,el.innerHTML=a")).should be_empty
      dom(store, body: html_script("e=location.hash.slice(1),e=\"\",#{"a=" * 60}e,el.innerHTML=a")).should be_empty
    end
  end

  it "compares the whole path of a member that keeps a source" do
    with_store do |store|
      {
        %q(e.url=location.hash.slice(1),location.href=cfg.url),
        %q(e.title = location.hash.slice(1), el.innerHTML = t.title),
        %q(this.state.tab=location.hash.slice(1),el.innerHTML=tpl.tab),
      }.each { |code| dom(store, body: html_script(code)).should be_empty, code }
      {
        %q(e.url=location.hash.slice(1),location.href=e.url),
        %q(this.state.tab = location.hash.slice(1), el.innerHTML = this.state.tab),
        %q(window.next=location.hash.slice(1),location.href=next),
        %q(e.url=location.hash.slice(1),location.href=e?.url),
        %q(d["html"]=location.hash.slice(1),el.innerHTML=d["html"]),
      }.each { |code| dom(store, body: html_script(code)).size.should eq(1), code }
    end
  end
end
