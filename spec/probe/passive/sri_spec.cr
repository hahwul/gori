require "../../spec_helper"
require "../../support/probe_harness"

# --- file-local harness (mirrors spec/probe_spec.cr's private with_store/capture_flow) ---

# `port` is the port the page itself was served on. Left nil the fixture keeps its original
# port-less Host line, so the examples written before this parameter existed are untouched;
# `scheme` then picks the port a page of that scheme is served on by default.
private def capture_flow(store, *, host = "acme.test", port : Int32? = nil,
                         scheme = "https", body : String) : Gori::Store::FlowDetail
  authority = port ? "#{host}:#{port}" : host
  head = "GET / HTTP/1.1\r\nHost: #{authority}\r\n\r\n"
  req = Gori::Store::CapturedRequest.new(
    created_at: 1_000_i64, scheme: scheme, host: host, port: port || (scheme == "https" ? 443 : 80),
    method: "GET", target: "/", http_version: "HTTP/1.1", head: head.to_slice, body: nil, source: Gori::FlowSource::Kind::Proxy)
  id = store.insert_flow(req)
  store.update_response(Gori::Store::CapturedResponse.new(
    flow_id: id, status: 200, head: "HTTP/1.1 200 OK\r\n\r\n".to_slice, body: body.to_slice,
    reason: "OK", content_type: "text/html", duration_us: 1_i64))
  store.get_flow(id).not_nil!
end

# Only the SRI rule's detections (the same body also trips mixed-content/tech rules).
private def sri(store, body : String, host = "acme.test", port : Int32? = nil,
                scheme = "https") : Array(Gori::Probe::Detection)
  Gori::Probe::Passive.analyze(capture_flow(store, host: host, port: port, scheme: scheme, body: body))
    .select { |d| d.code == "missing_sri" }
end

describe Gori::Probe::Passive::Sri do
  # PCRE gave up on the quotes, and the rule with it.
  it "reads the tags of a page that has a `<link ` and a lot of quoted text in a script" do
    with_store do |store|
      quoted = %("a":"b",) * 12_000
      sri(store, %(<script src="https://cdn.test/a.js"></script><script>s="<link ";d={#{quoted}};if(a>b)c()</script>)).size.should eq(1)
    end
  end

  it "reports empty and unsupported integrity metadata" do
    with_store do |store|
      ["", "   ", "md5-abc", "SHA384-abc", "sha999-abc sha1-def"].each do |metadata|
        sri(store, %(<script src="https://cdn.example/a.js" integrity="#{metadata}"></script>))
          .map(&.evidence).should eq(["cdn.example"])
      end
      sri(store, %(<script src="https://cdn.example/a.js" integrity></script>)).size.should eq(1)
    end
  end

  it "recognizes supported metadata among unknown algorithms without asserting a digest match" do
    with_store do |store|
      ["sha256-abc", "sha512-abc?option", "unknown-abc\tsha384-abc"].each do |metadata|
        sri(store, %(<script src="https://cdn.example/a.js" integrity="#{metadata}"></script>)).should be_empty
      end
    end
  end

  it "does not read attributes inside another attribute's quoted value" do
    with_store do |store|
      sri(store, %(<script title="src='https://fake.example/a.js'"></script>)).should be_empty
      sri(store, %(<script title="integrity='sha384-abc'" src="https://cdn.example/a.js"></script>))
        .map(&.evidence).should eq(["cdn.example"])
      sri(store, %(<link title="rel='stylesheet'" href="https://fake.example/a.css">)).should be_empty
    end
  end

  it "keeps quoted greater-than signs inside a tag" do
    with_store do |store|
      sri(store, %(<script title="a > b" src="https://cdn.example/a.js"></script>)).size.should eq(1)
      sri(store, %(<script src="https://cdn.example/a.js" title="a > b" integrity="sha384-abc"></script>))
        .should be_empty
    end
  end

  it "uses the first duplicate attribute, including boolean and empty integrity" do
    with_store do |store|
      sri(store, %(<script src="/local.js" src="https://fake.example/a.js"></script>)).should be_empty
      sri(store, %(<script src="https://cdn.example/a.js" integrity="" integrity="sha384-abc"></script>)).size.should eq(1)
      sri(store, %(<script src="https://cdn.example/a.js" integrity integrity="sha384-abc"></script>)).size.should eq(1)
      sri(store, %(<script src="https://cdn.example/a.js" integrity="sha384-abc" integrity=""></script>)).should be_empty
    end
  end

  it "reads stylesheet as an exact token anywhere in rel" do
    with_store do |store|
      ["alternate stylesheet", "STYLESHEET alternate", "alternate\tstylesheet"].each do |rel|
        sri(store, %(<link rel="#{rel}" href="https://cdn.example/a.css">)).size.should eq(1)
      end
      sri(store, %(<link rel="stylesheet-disabled" href="https://fake.example/a.css">)).should be_empty
      sri(store, %(<link rel="stylesheet,preload" href="https://fake.example/a.css">)).should be_empty
    end
  end

  it "distinguishes schemes even on an identical explicit port" do
    with_store do |store|
      sri(store, %(<script src="https://acme.test:8080/a.js"></script>), "acme.test", 8080, "http")
        .size.should eq(1)
    end
  end

  it "does not interpret custom elements as script or link tags" do
    with_store do |store|
      sri(store, %(<script-loader src="https://fake.example/a.js"></script-loader>)).should be_empty
      sri(store, %(<link-widget rel="stylesheet" href="https://fake.example/a.css">)).should be_empty
    end
  end

  it "handles Unicode labels, bare attributes and malformed equals without losing later tags" do
    with_store do |store|
      sri(store, %(<SCRIPT title='한글 > 🙂' SRC = https://cdn.example/a.js defer></SCRIPT>))
        .map(&.evidence).should eq(["cdn.example"])
      sri(store, %(<script = src='https://cdn.example/a.js'></script>)).size.should eq(1)
      sri(store, %(<script SRC=https://cdn.example/a.js INTEGRITY=sha384-abc></script>)).should be_empty
    end
  end

  it "takes a host that a script or a template puts together for no host" do
    with_store do |store|
      [%q(<script>document.write('<script src="https://'+cdn+'/a.js"><\/script>')</script>),
       %q(<script src="https://{{ cdn }}/a.js"></script>), %q(<script src="//${host}/a.js"></script>),
       %q(<script src="https://<%= cdn %>/a.js"></script>),
      ].each { |body| {body, sri(store, body).map(&.evidence)}.should eq({body, [] of String?}) }
    end
  end

  it "flags a cross-origin script with no integrity, naming the host" do
    with_store do |store|
      dets = sri(store, %(<script src="https://cdn.example.com/lib/v1.js"></script>))
      dets.size.should eq(1)
      dets[0].severity.should eq(Gori::Store::Severity::Low)
      dets[0].category.should eq(Gori::Probe::Category::HEADERS)
      dets[0].evidence.should eq("cdn.example.com")
    end
  end

  it "does not flag the same script once it carries an integrity attribute" do
    with_store do |store|
      sri(store, %(<script src="https://cdn.example.com/v1.js" integrity="sha384-abc" crossorigin="anonymous"></script>))
        .should be_empty
    end
  end

  it "does not flag same-origin or relative references" do
    with_store do |store|
      sri(store, %(<script src="/static/app.js"></script>)).should be_empty
      sri(store, %(<script src="app.js"></script>)).should be_empty
      sri(store, %(<script src="https://acme.test/app.js"></script>)).should be_empty
      sri(store, %(<script>var x = 1</script>)).should be_empty
    end
  end

  it "handles protocol-relative references and userinfo" do
    with_store do |store|
      sri(store, %(<script src="//cdn.example.com/v1.js"></script>)).first.evidence.should eq("cdn.example.com")
      sri(store, %(<script src="https://u:p@cdn.example.com/v1.js"></script>)).first.evidence.should eq("cdn.example.com")
    end
  end

  it "flags a cross-origin stylesheet but not a non-stylesheet link" do
    with_store do |store|
      sri(store, %(<link rel="stylesheet" href="https://fonts.example.com/a.css">))
        .first.evidence.should eq("fonts.example.com")
      sri(store, %(<link rel="preconnect" href="https://fonts.example.com">)).should be_empty
      sri(store, %(<link rel="icon" href="https://cdn.example.com/f.ico">)).should be_empty
    end
  end

  it "ignores data-src/data-href placeholders and inline URIs" do
    with_store do |store|
      sri(store, %(<script data-src="https://cdn.example.com/v1.js"></script>)).should be_empty
      sri(store, %(<script src="data:text/javascript,void%200"></script>)).should be_empty
    end
  end

  # `page_host` is `FlowRow#host`, which never carries a port — so a subresource authority
  # spelled `host:port` compared straight against it never matched, and a page served on an
  # explicit port reported its OWN scripts as un-hashed third parties.
  it "does not flag the page's own origin spelled with its port" do
    with_store do |store|
      # (a) non-default port
      sri(store, %(<script src="https://app.test:8443/main.js"></script>),
        "app.test", 8443).map(&.evidence).should eq([] of String)
      # (b) default port spelled out explicitly
      sri(store, %(<link rel="stylesheet" href="https://acme.test:443/a.css">),
        "acme.test", 443).map(&.evidence).should eq([] of String)
      # (c) protocol-relative spelling of the same origin
      sri(store, %(<script src="//app.test:8443/main.js"></script>),
        "app.test", 8443).map(&.evidence).should eq([] of String)
    end
  end

  # The other half of that compare, and why it takes the flow's PORT and not its host alone:
  # port is part of the origin tuple, so the page's own host on a DIFFERENT port serves
  # third-party code and its missing hash must still be reported. DROPPING the reference's
  # port before the compare (instead of comparing it) traded the false positive above for a
  # silent false negative here — the worse trade in a scanner.
  it "flags the page's own host on a different port" do
    with_store do |store|
      # (a) explicit non-default port, page on the scheme default
      sri(store, %(<script src="https://acme.test:8443/admin/app.js"></script>))
        .map(&.evidence).should eq(["acme.test:8443"])
      # (b) the reverse: page on a non-default port, reference on the scheme default
      sri(store, %(<link rel="stylesheet" href="https://app.test/a.css">), "app.test", 8443)
        .map(&.evidence).should eq(["app.test"])
      # (c) two explicit, differing ports
      sri(store, %(<script src="https://app.test:9443/x.js"></script>), "app.test", 8443)
        .map(&.evidence).should eq(["app.test:9443"])
    end
  end

  # A reference whose port the markup omits defaults from ITS OWN scheme, which is what keeps
  # the http/https split without the compare carrying the scheme dimension as well: an https
  # reference from a plaintext page is :443 against the page's :80, a different origin, and a
  # browser fetches it as one.
  it "flags an https reference to its own host from a plaintext page" do
    with_store do |store|
      sri(store, %(<script src="https://acme.test/app.js"></script>), "acme.test", nil, "http")
        .map(&.evidence).should eq(["acme.test"])
    end
  end

  it "still flags a genuine third party spelled with a port, keeping the port in evidence" do
    with_store do |store|
      dets = sri(store, %(<script src="https://cdn.example.com:8443/v1.js"></script>),
        "app.test", 8443)
      dets.map(&.evidence).should eq(["cdn.example.com:8443"])
    end
  end

  # Google Fonts negotiates its CSS on the User-Agent, so no single hash fits every browser and
  # an `integrity` would block the stylesheet somewhere. Nothing to remediate with SRI.
  it "does not report the Google Fonts stylesheet, which no single hash can pin" do
    with_store do |store|
      body = %(<link rel="stylesheet" href="https://fonts.googleapis.com/css2?family=Inter">) +
             %(<link rel=stylesheet href="//FONTS.googleapis.com/css?family=Roboto">)
      probe_check(Gori::Probe::Passive::Sri.new, capture_flow(store, body: body)).should be_empty
    end
  end

  it "keeps the exemption for the icon stylesheet endpoint" do
    with_store do |store|
      body = %(<link rel="stylesheet" href="https://fonts.googleapis.com/icon?family=Material+Icons">)
      probe_check(Gori::Probe::Passive::Sri.new, capture_flow(store, body: body)).should be_empty
    end
  end

  # The reason is a property of the stylesheet endpoints, not of the host.
  it "still reports a script loaded from the Google Fonts host" do
    with_store do |store|
      body = %(<script src="https://fonts.googleapis.com/loader.js"></script>)
      probe_check(Gori::Probe::Passive::Sri.new, capture_flow(store, body: body)).map(&.evidence)
        .should eq(["fonts.googleapis.com"])
    end
  end

  # A browser ends the authority at `\`, so these load from evil.test; the rule cannot be sure
  # which host it read, so it does not exempt them.
  it "still reports a Google Fonts reference whose authority carries a backslash or userinfo" do
    with_store do |store|
      [%(<script src="https://evil.test\\@fonts.googleapis.com/x.js"></script>),
       %(<link rel="stylesheet" href="https://evil.test\\@fonts.googleapis.com/css">),
       %(<link rel="stylesheet" href="https://evil.test\\fonts.googleapis.com/css">),
       %(<link rel="stylesheet" href="https://evil.test@fonts.googleapis.com/css">)].each do |body|
        probe_check(Gori::Probe::Passive::Sri.new, capture_flow(store, body: body)).should_not be_empty, body
      end
    end
  end

  it "still reports look-alikes of the Google Fonts host and other third parties" do
    with_store do |store|
      body = %(<link rel="stylesheet" href="https://fonts.googleapis.com.evil.test/css">) +
             %(<link rel="stylesheet" href="https://evilfonts.googleapis.com/css">) +
             %(<script src="https://fonts.gstatic.com/x.js"></script>) +
             %(<script src="https://www.googletagmanager.com/gtag/js?id=G-1"></script>) +
             %(<script src="https://js.stripe.com/v3/"></script>)
      probe_check(Gori::Probe::Passive::Sri.new, capture_flow(store, body: body)).map(&.evidence)
        .should eq(["fonts.googleapis.com.evil.test", "evilfonts.googleapis.com", "fonts.gstatic.com",
                    "www.googletagmanager.com", "js.stripe.com"])
    end
  end

  it "reports each distinct external host once" do
    with_store do |store|
      body = %(<script src="https://a.example.com/1.js"></script>) +
             %(<script src="https://a.example.com/2.js"></script>) +
             %(<script src="https://b.example.com/3.js"></script>)
      sri(store, body).map(&.evidence).should eq(["a.example.com", "b.example.com"])
    end
  end
  it "ignores a commented-out third-party <script src> (the browser never fetches it)" do
    with_store do |store|
      body = <<-HTML
        <html><head>
        <!-- disabled for now: <script src="https://old-analytics.example/t.js"></script> -->
        <script src="https://cdn.example/app.js"></script>
        </head><body>hi</body></html>
        HTML
      sri(store, body).map(&.evidence).should eq(["cdn.example"])
    end
  end

  it "still reports a tag that follows the comment's close" do
    with_store do |store|
      body = %(<html><head><!-- note --><script src="https://cdn.example/app.js"></script></head></html>)
      sri(store, body).map(&.evidence).should eq(["cdn.example"])
    end
  end

  it "leaves a development server's leftover script alone" do
    with_store do |store|
      body = %(<script src="http://localhost:35729/livereload.js"></script><script src="//127.0.0.1:8080/a.js"></script>) +
             %(<script src="http://[::1]:3000/b.js"></script><script src="https://localhost.cdn.example/c.js"></script>)
      sri(store, body).map(&.evidence).should eq(["localhost.cdn.example"])
    end
  end

  it "does not call another host of the page's own site a third party" do
    with_store do |store|
      own = %(<script src="https://static.acme.co.uk/a.js"></script><script src="https://acme.co.uk/b.js"></script>)
      sri(store, own, host: "www.acme.co.uk").should be_empty
      sri(store, %(<script src="https://static.other.co.uk/a.js"></script>), host: "www.acme.co.uk").size.should eq(1)
      sri(store, %(<script src="https://b.gob.mx/a.js"></script>), host: "a.gob.mx").size.should eq(1)
      # Under a hosting suffix the next name is somebody else's.
      {"github.io", "cloudfront.net", "herokuapp.com", "myshopify.com", "up.railway.app"}.each do |suffix|
        sri(store, %(<script src="https://other.#{suffix}/a.js"></script>), host: "mine.#{suffix}")
          .map(&.evidence).should eq(["other.#{suffix}"])
      end
      sri(store, %(<script src="https://10.0.0.5/a.js"></script>), host: "10.1.0.5").size.should eq(1)
    end
  end
end
