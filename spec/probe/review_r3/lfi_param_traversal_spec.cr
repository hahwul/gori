require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

# Round-3 adversarial review of `lfi_param_traversal` after its comparator moved from byte
# equality to `Fuzz::Shape` equality. Every example states the behaviour the rule SHOULD have;
# the ones marked FAILS are the findings. Each server is a function of the request, driven
# through `Active.analyze`, so the rule's own plan is what reaches it.

private R3_FOOTER = "<footer>Acme Ltd</footer></body></html>"

# A layout head of ~50 KB of inline CSS (WordPress global styles, inlined critical CSS and
# inline SVG sprites reach this size). It is under the 64 KiB the rule decodes, so the old byte
# compare read past it, and over the 16,384 units `Fuzz::Shape` reads, so the new one does not.
private R3_BIG_HEAD = String.build do |io|
  io << "<!doctype html><html><head><title>Acme</title><style>\n"
  700.times { |i| io << ".c" << i << "-primary{color:#fff;background-color:#0d6efd;border-color:#0d6efd}\n" }
  io << "</style></head><body><nav><a href=\"/\">Home</a></nav>\n"
end

private R3_SMALL_HEAD = "<!doctype html><html><head><title>Acme</title></head><body><nav><a href=\"/\">Home</a></nav>\n"

private R3_HTML = "Content-Type: text/html\r\n"

private def r3_target(req : String) : String
  req.split(' ', 3)[1]
end

private def r3_query(req : String, name : String) : String
  URI::Params.parse(r3_target(req).partition('?')[2])[name]? || ""
end

private def r3_capture(store, target : String, body : String) : Gori::Store::FlowDetail
  probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n", target: target, body: body)
end

private def r3_lfi(detail : Gori::Store::FlowDetail, origin : ProbeSimOrigin) : Array(String)
  probe_run_only("lfi_param_traversal", detail, origin).map(&.code)
end

# The textbook vulnerable app: `include 'header.php'; include 'pages/'.$_GET['page']; include
# 'footer.php';`. The path is resolved with `..` folded and nothing confines it. A failed
# include is a warning, not a fatal: with display_errors off the page is header + footer, 200.
# `layout` receives the raw request target, for layouts that print their own URL.
private def r3_include_app(pages : Hash(String, String), &layout : String -> String) : ProbeSimOrigin
  ProbeSimOrigin.new(->(req : String) {
    inner = pages[Path.posix(r3_query(req, "page")).normalize.to_s]? || ""
    {"200 OK", R3_HTML, layout.call(r3_target(req)) + inner + R3_FOOTER}
  })
end

describe "review r3: lfi_param_traversal (Fuzz::Shape comparator)" do
  pages = {"about.html" => "<main><h1>About</h1><p>We sell anvils.</p></main>",
           "home.html"  => "<main><h1>Welcome</h1><p>Pick a product to begin.</p></main>"}

  # Baseline for the two window examples: the same vulnerable app under a small layout fires.
  it "fires on the include app under a small layout (passes: the control case)" do
    with_store do |store|
      origin = r3_include_app(pages) { R3_SMALL_HEAD }
      detail = r3_capture(store, "/index.php?page=about.html", R3_SMALL_HEAD + pages["about.html"] + R3_FOOTER)
      r3_lfi(detail, origin).should eq(["lfi_param_traversal"])
      origin.wire.size.should eq(3)
    end
  end

  # FN, a regression against the byte compare. The control (failed include) renders the same
  # layout, and the shape stops reading inside the layout, so control and baseline are "the
  # same content" and the rule suppresses itself as if this were a catch-all. The byte compare
  # saw the missing <main> at byte ~50,000 and fired.
  it "FAILS (FN): fires when the failed-include control shares a layout longer than the shape window" do
    with_store do |store|
      origin = r3_include_app(pages) { R3_BIG_HEAD }
      detail = r3_capture(store, "/index.php?page=about.html", R3_BIG_HEAD + pages["about.html"] + R3_FOOTER)
      r3_lfi(detail, origin).should eq(["lfi_param_traversal"])
    end
  end

  # FP, a regression against the byte compare. No traversal here: a value holding `..` is
  # refused by rendering the landing page, an unknown file is the framework's bare 404. The fold
  # therefore returns a DIFFERENT document (home, not about) that shares the layout, and the
  # shape calls it the same content. "One changed word is a different page" holds only for the
  # first 16,384 units. (Server shape: a guess at a hand-rolled `..` check, not a framework.)
  it "FAILS (FP): refuses a fold that returned a different page behind a long shared layout" do
    with_store do |store|
      origin = ProbeSimOrigin.new(->(req : String) {
        v = r3_query(req, "page")
        v = "home.html" if v.includes?("..")
        if inner = pages[v]?
          {"200 OK", R3_HTML, R3_BIG_HEAD + inner + R3_FOOTER}
        else
          {"404 Not Found", R3_HTML, "<h1>Not Found</h1>"}
        end
      })
      detail = r3_capture(store, "/view?page=about.html", R3_BIG_HEAD + pages["about.html"] + R3_FOOTER)
      r3_lfi(detail, origin).should be_empty
    end
  end

  # FN, present before this change too, and cheap to close with the comparator the rule now
  # uses. The vulnerable include app prints its own URL (a canonical link here; a form action or
  # a pagination link does the same), so the fold's page carries `x/../about.html` where the
  # capture carries `about.html` and no whole-page equality can hold. These are the dynamic
  # pages the shape was adopted for. `Fuzz::Shape.compute` takes needles for exactly this.
  it "FAILS (FN): fires when the vulnerable page prints its own URL" do
    with_store do |store|
      layout = ->(target : String) {
        R3_SMALL_HEAD + %(<link rel="canonical" href="https://acme.test#{HTML.escape(target)}">\n)
      }
      origin = r3_include_app(pages) { |target| layout.call(target) }
      detail = r3_capture(store, "/index.php?page=about.html",
        layout.call("/index.php?page=about.html") + pages["about.html"] + R3_FOOTER)
      r3_lfi(detail, origin).should eq(["lfi_param_traversal"])
    end
  end

  # The direction for the example above, shown on the same three pages: mask the value each
  # request carried and the fold matches again while the failed include still differs. A
  # catch-all that echoes the value stays suppressed, since its control is masked the same way.
  it "direction: masking the sent value as a shape needle closes the self-URL miss (passes)" do
    shape = ->(body : String, sent : String) {
      Gori::Fuzz::Shape.compute(200, nil, nil, false, false, Bytes.empty, body.to_slice, [sent.to_slice])
    }
    page = ->(value : String, inner : String) {
      R3_SMALL_HEAD + %(<link rel="canonical" href="https://acme.test/index.php?page=#{value}">\n) + inner + R3_FOOTER
    }
    base = shape.call(page.call("about.html", pages["about.html"]), "about.html")
    shape.call(page.call("x/../about.html", pages["about.html"]), "x/../about.html").should eq(base)
    shape.call(page.call("x/zzznope/about.html", ""), "x/zzznope/about.html").should_not eq(base)
    # an echoing catch-all: control equals baseline, so the rule would still suppress
    shape.call(page.call("x/zzznope/about.html", pages["about.html"]), "x/zzznope/about.html").should eq(base)
  end

  # FP, present before this change: the rule proves that `..` is folded, not that the read
  # escapes anything. werkzeug's `safe_join` (behind Flask's `send_from_directory`) normalises
  # the name with `posixpath.normpath` and refuses only a result that is absolute or starts with
  # `../`; Go's `http.Dir.Open` cleans the same way. Both are the documented SAFE way to serve a
  # user-named file, and both answer `x/../doc.pdf` with doc.pdf and `x/zzznope/doc.pdf` with 404.
  it "FAILS (FP): refuses a jailed normaliser (werkzeug safe_join) that cannot be escaped" do
    with_store do |store|
      files = {"doc.pdf" => "%PDF-1.7 acme price list"}
      origin = ProbeSimOrigin.new(->(req : String) {
        name = Path.posix(r3_query(req, "file")).normalize.to_s
        data = files[name]? unless name.starts_with?('/') || name == ".." || name.starts_with?("../")
        data ? {"200 OK", "Content-Type: application/pdf\r\n", data} : {"404 Not Found", R3_HTML, "<h1>Not Found</h1>"}
      })
      detail = r3_capture(store, "/download?file=doc.pdf", files["doc.pdf"])
      r3_lfi(detail, origin).should be_empty
      # the jail holds: nothing above the directory is served through this handler
      origin.wire.size.should eq(3)
    end
  end

  # FN, a regression against the byte compare, built to the integrator's question (b). A
  # vulnerable stat endpoint answers a missing file with zeros; digit runs fold to one marker,
  # so the control and the baseline have one shape. (Server shape: a guess.)
  it "FAILS (FN): fires when the control differs from the baseline only in numbers" do
    with_store do |store|
      origin = ProbeSimOrigin.new(->(req : String) {
        found = Path.posix(r3_query(req, "file")).normalize.to_s == "doc.pdf"
        {"200 OK", "Content-Type: application/json\r\n",
         found ? %({"exists":1,"size":48213,"mtime":1734300000}) : %({"exists":0,"size":0,"mtime":0})}
      })
      detail = r3_capture(store, "/api/stat?file=doc.pdf", %({"exists":1,"size":48213,"mtime":1734300000}))
      r3_lfi(detail, origin).should eq(["lfi_param_traversal"])
    end
  end

  # FP, a regression against the byte compare, built to the integrator's question (a): a fold
  # that returns a different document whose only differences are numbers. No traversal: `..` is
  # refused by serving the default report. (Server shape: a guess; it needs a server that treats
  # `..` differently from an unknown directory, and I found no FP construction without one.)
  it "FAILS (FP): refuses a fold that returned a different report differing only in numbers" do
    with_store do |store|
      reports = {"2023.csv" => "month,orders,revenue\n1,118,20450.10\n2,131,22871.55\n",
                 "2024.csv" => "month,orders,revenue\n1,164,31022.40\n2,170,32990.05\n"}
      origin = ProbeSimOrigin.new(->(req : String) {
        v = r3_query(req, "file")
        v = "2024.csv" if v.includes?("..")
        data = reports[v]?
        data ? {"200 OK", "Content-Type: text/csv\r\n", data} : {"404 Not Found", R3_HTML, "<h1>Not Found</h1>"}
      })
      detail = r3_capture(store, "/export?file=2023.csv", reports["2023.csv"])
      r3_lfi(detail, origin).should be_empty
    end
  end
end
