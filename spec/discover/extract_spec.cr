require "../spec_helper"

private alias E = Gori::Discover::Extract

# `from_html` returns `Extract::Found` (url + how the document yielded it) because it is the one
# extractor that runs BOTH the attribute passes and the endpoint pass. Most cases here are about
# WHICH urls come out, not how, so they go through this; the `declared` bit has its own cases at
# the bottom of the file.
private def html_hrefs(body : Bytes) : Array(String)
  E.from_html(body).map(&.href)
end

describe Gori::Discover::Extract do
  it "extracts href / src / action links from html" do
    body = %(<a href="/a">x</a> <img src='/b.png'> <form action="/submit"> <link href=/style.css>).to_slice
    links = html_hrefs(body)
    links.should contain("/a")
    links.should contain("/b.png")
    links.should contain("/submit")
    links.should contain("/style.css")
  end

  it "extracts a meta-refresh url" do
    body = %(<meta http-equiv="refresh" content="0; url=/next-page">).to_slice
    html_hrefs(body).should contain("/next-page")
  end

  # #1182: attribute order is not significant, and a browser follows a quoted relative URL. The
  # old single regex required `http-equiv` first and stopped its URL class at either quote.
  it "extracts a meta refresh whatever the attribute order, and a quoted relative url (#1182)" do
    html_hrefs(%(<meta content="0;url=/meta-order" http-equiv="refresh">).to_slice).should eq(["/meta-order"])
    html_hrefs(%(<meta http-equiv="refresh" content="0; url='meta-quoted'">).to_slice).should eq(["meta-quoted"])
    html_hrefs(%(<META Content='5; URL="a b"' HTTP-EQUIV=Refresh>).to_slice).should eq(["a b"])
    html_hrefs(%(<meta content="0; url=/x?a=1&amp;b=2" http-equiv="&#x72;efresh">).to_slice).should eq(["/x?a=1&b=2"])
  end

  it "reads a meta refresh only from a refresh tag's own attributes (#1182)" do
    html_hrefs(%(<meta name="x" content="0;url=/not-refresh">).to_slice).should be_empty
    html_hrefs(%(<meta http-equiv="refresh" data-x='content="0;url=/inner"'>).to_slice).should be_empty
    html_hrefs(%(<meta http-equiv="refresh" content="5">).to_slice).should be_empty
    # the FIRST of a repeated attribute is the one HTML keeps
    html_hrefs(%(<meta http-equiv="refresh" content="0;url=/first" content="0;url=/second">).to_slice)
      .should eq(["/first"])
  end

  it "reads a hostile meta tag with a long name and an unclosed quote in bounded time" do
    evil = ("<meta http-equiv=refresh " + ("n" * 200_000) + "=\"" + ("v" * 200_000)).to_slice
    html_hrefs(evil).should be_empty
  end

  it "extracts robots Disallow / Allow paths (skipping a bare slash)" do
    body = "User-agent: *\nDisallow: /admin\nAllow: /public\nDisallow: /\n# comment\n".to_slice
    links = E.from_robots(body)
    links.should contain("/admin")
    links.should contain("/public")
    links.should_not contain("/")
  end

  it "extracts sitemap <loc> urls" do
    body = "<urlset><url><loc>http://h/page1</loc></url><url><loc> http://h/page2 </loc></url></urlset>".to_slice
    links = E.from_sitemap(body)
    links.should contain("http://h/page1")
    links.should contain("http://h/page2")
  end

  it "sniffs sitemap bodies (urlset / sitemapindex / loc) apart from html and robots" do
    E.sitemap_body?(%(<?xml version="1.0"?><urlset><url><loc>http://h/p</loc></url></urlset>).to_slice).should be_true
    E.sitemap_body?(%(<sitemapindex><sitemap><loc>http://h/sm2.xml</loc></sitemap></sitemapindex>).to_slice).should be_true
    E.sitemap_body?(%(<html><body><a href="/loc">not a sitemap</a></body></html>).to_slice).should be_false
    E.sitemap_body?("User-agent: *\nDisallow: /admin\n".to_slice).should be_false
  end

  # (1) MAX_SCAN boundary: only hrefs within the first MAX_SCAN bytes are scanned; a hostile
  # page can't push work past the cap. Placed at the exact boundary so the guard is sharp.
  it "extracts hrefs before the MAX_SCAN cap but not after it" do
    before = %(<a href="/before">)
    after = %(<a href="/after">)
    pad = " " * (E::MAX_SCAN - before.bytesize) # before + pad == exactly MAX_SCAN bytes
    body = (before + pad + after).to_slice
    body.size.should be > E::MAX_SCAN # the /after token lives beyond the cap
    links = html_hrefs(body)
    links.should contain("/before")
    links.should_not contain("/after")
  end

  # (2)(3)(4) from_robots: the Sitemap: branch, the glob/comment trim (up to whitespace or '*'),
  # and skipping of lines with no colon / an empty value. Whole-array assert (order preserved).
  it "extracts robots Sitemap URLs, trims globs/comments, and skips junk lines" do
    body = <<-ROBOTS.to_slice
      Sitemap: http://h/sitemap.xml
      Disallow: /admin/* # comment
      NoColonLine here
      Disallow:
      Allow: /ok
      ROBOTS
    E.from_robots(body).should eq(["http://h/sitemap.xml", "/admin/", "/ok"])
  end

  it "trims a Disallow glob at the first '*' and a trailing comment at whitespace" do
    E.from_robots("Disallow: /admin/* # comment\n".to_slice).should eq(["/admin/"])
    E.from_robots("Disallow: /path # note\n".to_slice).should eq(["/path"])
    E.from_robots("Sitemap: http://h/sitemap.xml\n".to_slice).should eq(["http://h/sitemap.xml"])
  end

  it "skips robots lines with no colon or an empty value" do
    E.from_robots("this line has no colon\n".to_slice).should be_empty
    E.from_robots("Disallow:\n".to_slice).should be_empty     # empty value
    E.from_robots("Disallow:   \n".to_slice).should be_empty  # whitespace-only value
    E.from_robots("User-agent: *\n".to_slice).should be_empty # not a disallow/allow/sitemap key
  end

  # (5) from_html: an empty attribute value adds nothing (v && !v.empty?); a bare unquoted value
  # is captured via the third alternation group.
  it "skips an empty href but captures a bare unquoted src" do
    body = %(<a href="">empty</a> <script src=foo.js></script>).to_slice
    html_hrefs(body).should eq(["foo.js"])
  end

  it "captures bare unquoted href / action values (third regex group)" do
    html_hrefs(%(<a href=/plain.html>).to_slice).should eq(["/plain.html"])
    html_hrefs(%(<form action=submit.php>).to_slice).should eq(["submit.php"])
  end

  # (6) from_sitemap treats a <sitemapindex> child <loc> exactly like a <urlset> page <loc>.
  it "extracts sitemapindex child locs like urlset page locs" do
    index = %(<sitemapindex><sitemap><loc>http://h/child.xml</loc></sitemap></sitemapindex>).to_slice
    urlset = %(<urlset><url><loc>http://h/page.xml</loc></url></urlset>).to_slice
    E.from_sitemap(index).should eq(["http://h/child.xml"])
    E.from_sitemap(urlset).should eq(["http://h/page.xml"])
  end

  # (7) sitemap_body? sniffs only the first SNIFF_MAX bytes, and scrubs invalid UTF-8 (no raise).
  it "returns false when the sitemap root sits beyond SNIFF_MAX" do
    junk = "x" * E::SNIFF_MAX # non-matching leading junk exactly filling the sniff window
    body = (junk + %(<urlset><url><loc>http://h/p</loc></url></urlset>)).to_slice
    E.sitemap_body?(body).should be_false
    # sanity: with the root inside the window it is detected.
    E.sitemap_body?((junk[0, 10] + "<urlset>").to_slice).should be_true
  end

  it "scrubs invalid UTF-8 bytes before the root instead of raising" do
    io = IO::Memory.new
    io.write(Bytes[0xff, 0xfe, 0x80, 0xc0]) # invalid UTF-8 lead bytes
    io << %(<urlset><url><loc>http://h/p</loc></url></urlset>)
    E.sitemap_body?(io.to_slice).should be_true
  end

  # `sitemap_body?` runs a byte prefilter before it will build a String, so that the common
  # answer — "no", on every image, font and archive a spider follows — costs no allocation and
  # no PCRE2. The prefilter carries the LITERALS only; the `\b` stays with the regex, which
  # reads it with Unicode semantics (`<locé` is not a match, `<loc ` is). This pins the
  # two against each other: the shipped predicate must agree, body for body, with running
  # SITEMAP_ROOT over the sniff window directly.
  it "answers exactly what the sitemap regex answers, prefilter or not" do
    oracle = ->(body : Bytes) do
      slice = body.size > E::SNIFF_MAX ? body[0, E::SNIFF_MAX] : body
      String.new(slice).scrub.matches?(E::SITEMAP_ROOT)
    end

    bodies = [
      # the real shapes
      %(<?xml version="1.0"?><urlset><url><loc>http://h/p</loc></url></urlset>),
      %(<sitemapindex><sitemap><loc>http://h/s.xml</loc></sitemap></sitemapindex>),
      %(<URLSET><URL><LOC>http://h/p</LOC></URL></URLSET>), # the `i` flag
      %(<UrlSet >), %(<Loc\t>), %(<sitemapINDEX\n>),
      # literal present, boundary absent — the prefilter says maybe, the regex says no
      %(<location>a</location>), %(<locale lang="en">), %(<urlsets>), %(<sitemapindexes>),
      %(<locé>), %(<loc_id>), %(<loc0>),
      # literal absent — the prefilter alone decides
      %(<html><body><a href="/loc">not a sitemap</a></body></html>),
      %(<html><urlsetx</html>), %(no angle brackets at all: urlset loc sitemapindex),
      "User-agent: *\nDisallow: /admin\n", "", "<", "<l", "<lo", "<loc", "<urlse",
      # the literal split across the end of the sniff window
      ("y" * (E::SNIFF_MAX - 2)) + "<loc>", ("y" * (E::SNIFF_MAX - 5)) + "<loc>",
    ].map(&.to_slice)

    # …plus bodies that are not valid UTF-8, where the regex only ever sees the scrubbed form.
    binaries = [
      Bytes[0xff, 0xfe, 0x3c, 0x6c, 0x6f, 0x63, 0x3e],      # <loc> behind invalid lead bytes
      Bytes[0x3c, 0x6c, 0x6f, 0x63, 0xff, 0x3e],            # <loc followed by an invalid byte
      Bytes[0x3c, 0x4c, 0x4f, 0x43, 0xc0, 0x80],            # <LOC + an overlong sequence
      Bytes.new(2048) { |i| ((i * 7) % 251).to_u8 },        # an "image"
      Bytes.new(E::SNIFF_MAX + 64) { |i| (i % 256).to_u8 }, # larger than the sniff window
    ]

    (bodies + binaries).each do |body|
      E.sitemap_body?(body).should eq(oracle.call(body))
    end
  end

  # The scrub is only reached for a body that is ACTUALLY invalid: `String#scrub` walks the
  # whole string through a Char::Reader whether or not it finds anything (130µs on a valid
  # 40 KB page against 9µs for `valid_encoding?`), and EVERY crawled page and probe response
  # pays that, so `Extract.text` asks the cheap question first. This pins both branches — a
  # guard that skipped the scrub on an invalid body would raise `ArgumentError` from PCRE2.
  it "extracts links from a body with invalid UTF-8 in it, on every extractor" do
    bad = Bytes[0xff, 0xfe, 0x80, 0xc0]
    html = IO::Memory.new
    html.write(bad)
    html << %(<a href="/ok">x</a>)
    html_hrefs(html.to_slice).should eq(["/ok"])

    robots = IO::Memory.new
    robots.write(bad)
    robots << "\nDisallow: /admin\n"
    E.from_robots(robots.to_slice).should eq(["/admin"])

    sitemap = IO::Memory.new
    sitemap.write(bad)
    sitemap << %(<urlset><url><loc>http://h/p</loc></url></urlset>)
    E.from_sitemap(sitemap.to_slice).should eq(["http://h/p"])
  end

  # ── from_text: the endpoints no markup mentions ────────────────────────────────────────
  #
  # The branch that used to be `EMPTY_LINKS`. The spider fetches `<script src>` like any other
  # link; before this, it decoded and fingerprinted the bundle and then discarded every route
  # in it, so an API reachable only from JS was invisible to BOTH halves of the engine.
  it "extracts quoted root-relative paths and absolute URLs from a script bundle" do
    body = <<-JS.to_slice
      const API="/api/v2";
      fetch("/api/v2/cart",{method:"POST"});
      axios.get('/account/orders');
      import("https://cdn.acme.test/chunks/checkout.js");
      JS
    links = E.from_text(body)
    links.should contain("/api/v2")
    links.should contain("/api/v2/cart")
    links.should contain("/account/orders")
    links.should contain("https://cdn.acme.test/chunks/checkout.js")
  end

  # A `.well-known/` document's whole value is the URLs it lists, and every one of them is a
  # JSON string — the same shape from_text already looks for.
  it "extracts the endpoint URLs from an OIDC discovery document" do
    body = %({"issuer":"https://acme.test","token_endpoint":"https://acme.test/oauth2/token",\
"jwks_uri":"https://acme.test/oauth2/keys","registration_endpoint":"https://acme.test/connect/register"}).to_slice
    links = E.from_text(body)
    links.should contain("https://acme.test/oauth2/token")
    links.should contain("https://acme.test/oauth2/keys")
    links.should contain("https://acme.test/connect/register")
  end

  # An interpolated route has no closing quote and the class stops at `$`, which is why the
  # match does not require one: the DIRECTORY is exactly what the brute-forcer wants from it.
  it "yields the containing directory of an interpolated template-literal route" do
    E.from_text("fetch(`/api/users/${id}/roles`)".to_slice).should contain("/api/users/")
  end

  # The quote is the whole false-positive filter. Without it every division, regex literal and
  # date in a minified bundle would enter the frontier as a path.
  it "does not mistake regex literals, MIME types, dates or a bare slash for endpoints" do
    E.from_text(%(var re=/foo/g; var t="application/json"; var d="2026-07-19"; var s="/";).to_slice)
      .should be_empty
  end

  it "de-duplicates repeated endpoints within one body" do
    body = (%(fetch("/api/ping");) * 50).to_slice
    E.from_text(body).should eq(["/api/ping"])
  end

  # `consider_link` costs the ORCHESTRATOR fiber a resolve + parse + two keys per entry, so no
  # single response may hand it an unbounded list (see MAX_LINKS).
  it "caps one body at MAX_LINKS distinct endpoints" do
    body = (0..(E::MAX_LINKS + 500)).map { |i| %(f("/r#{i}");) }.join.to_slice
    E.from_text(body).size.should eq(E::MAX_LINKS)
  end

  # The cap is per BODY, so every pass `from_html` runs has to honour it — the meta-refresh
  # loop appends to the same accumulator the attribute loop filled.
  it "caps a body whose links arrive through more than one pass" do
    body = String.build do |s|
      (0..E::MAX_LINKS).each { |i| s << %(<a href="/a#{i}">x</a>) }
      (0..200).each { |i| s << %(<meta http-equiv="refresh" content="0;url=/m#{i}">) }
    end.to_slice
    html_hrefs(body).size.should eq(E::MAX_LINKS)
  end

  # An un-quoted `http://` in a minified bundle: the URL branch's class ends at whitespace and
  # quotes and at nothing else, so an unbounded `+` let one match run to the end of the scanned
  # body (up to MAX_SCAN, 2 MiB) and carried that whole string through resolve/parse/@seen.
  it "bounds a single URL match instead of letting it run to the end of the body" do
    body = ("http://t/a" + ("x" * 9000) + " end").to_slice
    urls = E.from_text(body)
    urls.size.should eq(1)
    # 2048 bounds the class AFTER the scheme, so the whole match is `http://` + 2048.
    urls.first.bytesize.should eq("http://".bytesize + 2048)
    urls.first.should start_with("http://t/a")
  end

  # ── from_html: inline script + the wider attribute set ─────────────────────────────────
  it "extracts endpoints out of an inline script as well as out of attributes" do
    body = %(<a href="/about">a</a><script>fetch("/api/v2/session");</script>).to_slice
    links = html_hrefs(body)
    links.should contain("/about")
    links.should contain("/api/v2/session")
  end

  it "de-duplicates an href the inline endpoint pass finds again" do
    body = %(<a href="/about">a</a><script>go("/about");</script>).to_slice
    html_hrefs(body).should eq(["/about"])
  end

  it "extracts poster and data-url attributes alongside href/src/action" do
    body = %(<video poster="/thumb.jpg"><div data-url="/api/lazy">).to_slice
    links = html_hrefs(body)
    links.should contain("/thumb.jpg")
    links.should contain("/api/lazy")
  end

  # `data-src` / `data-href` / `formaction` need no alternative of their own: the alternation
  # carries no word boundary, so they already match through `src` / `href` / `action`. Pinned
  # because a future "tighten the regex with \b" would silently drop three real sources.
  it "still captures data-src, data-href and formaction through the unanchored alternation" do
    links = html_hrefs(%(<img data-src="/lazy.png"><a data-href="/x"><button formaction="/submit">).to_slice)
    links.should contain("/lazy.png")
    links.should contain("/x")
    links.should contain("/submit")
  end

  # srcset's value is a `url 1x, url 2x` descriptor list, not one URL, so ATTR deliberately
  # does not match it — capturing it whole would hand `Url.resolve` a string it percent-encodes
  # into a URL nobody serves. The endpoint pass then picks the first entry out of it correctly,
  # because its character class ends at the descriptor's space. Pinned in that shape: what must
  # never appear is the joined `/a.png 1x, /b.png 2x`.
  it "takes a real URL out of a srcset rather than its whole descriptor list" do
    html_hrefs(%(<img srcset="/a.png 1x, /b.png 2x">).to_slice).should eq(["/a.png"])
  end

  # (8) Adversarial regex regression guard (spec/fuzz_spec.cr style): a long unclosed
  # <meta ... url= with a multi-KB attribute value must complete and RETURN (from_html does not
  # rescue Regex::Error, so a hang → harness timeout and a raise → spec failure). NOT a known-vuln claim.
  it "handles a long unclosed meta/attr body in bounded time (backtracking guard)" do
    evil = ("<meta http-equiv=\"refresh\" content=\"" + ("url= " * 100_000)).to_slice
    html_hrefs(evil).should be_a(Array(String)) # returned, did not hang or raise
    # a giant bare unquoted src value ([^\s"'>]+) is linear, not pathological
    big = ("<img src=" + ("a" * 500_000)).to_slice
    html_hrefs(big).should eq(["a" * 500_000])
  end

  # ── declared vs inferred ────────────────────────────────────────────────────────────────
  # The bit `Engine#consider_link` spends hundreds of requests on. A URL the markup NAMED as a
  # link is the target's own statement that something is there; a quoted string in a script that
  # happens to look like a path is a pattern match on text, and a locale key or an asset manifest
  # entry looks exactly the same.
  describe "Found#declared" do
    it "marks attribute and meta-refresh links declared, and script literals inferred" do
      body = %(<a href="/about">x</a>\
<meta http-equiv="refresh" content="0; url=/next">\
<script>fetch("/api/v2/cart")</script>).to_slice
      by_href = E.from_html(body).to_h { |f| {f.href, f.declared} }
      by_href["/about"].should be_true
      by_href["/next"].should be_true
      by_href["/api/v2/cart"].should be_false
    end

    # Precedence: the attribute passes run first and share `seen` with the endpoint pass, so a URL
    # that appears BOTH ways keeps the stronger classification instead of the later one winning.
    it "keeps a url declared when it is also present as a script literal" do
      body = %(<a href="/dash">x</a><script>go("/dash")</script>).to_slice
      found = E.from_html(body)
      found.count { |f| f.href == "/dash" }.should eq(1)
      found.find { |f| f.href == "/dash" }.not_nil!.declared.should be_true
    end

    # A body that is not markup declares nothing at all — the caller tags the whole list inferred,
    # which is why this returns bare strings.
    it "returns plain strings from from_text, which are inferred by construction" do
      E.from_text(%(fetch("/api/ping")).to_slice).should eq(["/api/ping"])
    end
  end

  # `base_href` is not one candidate link among many: `Engine#expand_links` resolves EVERY
  # relative href on the page against it, so a `<base>` read out of a comment or a script
  # relocates the entire crawl. A commented-out `<base href="/old/">` left in a template made
  # gori request `/old/`, `/old/page1` and `/old/?page=2` and never request the `/page1` that
  # actually answers 200.
  describe ".base_href" do
    it "reads a real document base out of the head" do
      E.base_href(%(<html><head><base href="/app/"></head><body><a href="x">x</a></body></html>).to_slice)
        .should eq("/app/")
      # Single quotes, bare values and a `<base target>` carrying no href all still work.
      E.base_href(%(<base target="_blank"><base href='/q/'>).to_slice).should eq("/q/")
      E.base_href(%(<base href=/bare/>).to_slice).should eq("/bare/")
    end

    # Every relative link on the page is resolved against it, and each result is kept.
    it "gives up on a base no page means, without taking a later one instead" do
      long = "/" + "a" * E::MAX_BASE + "/"
      E.base_href(%(<head><base href="#{long}"><base href="/app/"></head>).to_slice).should eq("")
      E.base_href(%(<head><base href="#{long[-E::MAX_BASE..]}"></head>).to_slice).should eq(long[-E::MAX_BASE..])
    end

    it "ignores a <base> inside an HTML comment" do
      body = %(<html><head>\n<!-- legacy: <base href="/old/"> -->\n</head>) +
             %(<body><a href="page1">page1</a></body></html>)
      E.base_href(body.to_slice).should be_nil
    end

    # The comment must not swallow the REAL base that follows it, either.
    it "still finds the real base after a commented-out one" do
      body = %(<head><!-- <base href="/old/"> --><base href="/new/"></head>)
      E.base_href(body.to_slice).should eq("/new/")
    end

    it "ignores a <base> inside script / style / textarea / title text" do
      E.base_href(%(<head><script>var t = '<base href="/js/">';</script></head>).to_slice).should be_nil
      E.base_href(%(<head><style>/* <base href="/css/"> */</style></head>).to_slice).should be_nil
      E.base_href(%(<head><title><base href="/t/"></title></head>).to_slice).should be_nil
      E.base_href(%(<body><textarea><base href="/ta/"></textarea></body>).to_slice).should be_nil
      # …and the element's own close must be the one that ends it.
      E.base_href(%(<head><script>x = "</style>"; y = '<base href="/js/">';</script></head>).to_slice)
        .should be_nil
    end

    # Offsets are BYTE offsets: `MatchData#begin` is a char index, which on a page with one
    # non-ASCII char re-walks the string from the start per token — 11.6s on 256 KB of
    # `<!---->`, remote-chosen, on the single scheduler thread (P6).
    it "stays linear on a non-ASCII head with many tokens" do
      body = "<html><head>é#{"<!--ü-->" * (64 * 1024 // 9)}<base href=\"/x/\"></head>"
      started = Time.instant
      E.base_href(body.to_slice).should eq("/x/")
      (Time.instant - started).should be < 1.second
      E.base_href("<head>é<!-- <base href=\"/no/\"> --><base href=\"/yes/\"></head>".to_slice).should eq("/yes/")
    end

    it "does not read a <base> that comes after the head" do
      E.base_href(%(<head></head><body><base href="/late/"></body>).to_slice).should be_nil
      E.base_href(%(<html><body><base href="/late/">).to_slice).should be_nil
    end

    # A `</head>` or `<body` written inside a comment is not markup, so it cannot end the head
    # early and hide the base that follows it.
    it "does not let a commented-out </head> cut the head short" do
      E.base_href(%(<head><!-- </head><body> --><base href="/real/"></head>).to_slice)
        .should eq("/real/")
    end

    # An unterminated comment masks the rest of the document, exactly as a browser's parser
    # does — the base inside it is never a base.
    it "treats an unclosed comment as running to the end" do
      E.base_href(%(<head><!-- oops <base href="/never/">).to_slice).should be_nil
    end

    # An ORPHAN closing tag is not the end of the head. `HEAD_TOKEN` matches `</script>`,
    # `</style>`, `</textarea>` and `</title>` whether or not the matching opener was ever
    # seen, and with no raw-text element open the walk had nothing left to do with one but
    # fall through to the `<body` / `</head` arm and cut the head there. Everything after the
    # orphan — the `<base href>` included — was then past `cut` and refused, so
    # `Engine#expand_links` resolved the whole page against the wrong base and the crawl
    # walked into a directory that answers nothing. That is the same whole-page false negative
    # the region walk was added to close, arriving from the opposite side.
    #
    # All four, separately, because each is a page shape that really occurs: a template engine
    # emitting a closing tag whose opener sat in a conditional branch that did not render, a
    # head partial included on its own so its `</title>` arrives before anything opened one,
    # a CMS field pasted into the head with a closer left in it.
    it "does not let an unpaired closing raw-text tag cut the head short" do
      E.base_href(%(<head></script><base href="/app/"></head>).to_slice).should eq("/app/")
      E.base_href(%(<head></style><base href="/app/"></head>).to_slice).should eq("/app/")
      E.base_href(%(<head></textarea><base href="/app/"></head>).to_slice).should eq("/app/")
      E.base_href(%(<head></title><base href="/app/"></head>).to_slice).should eq("/app/")
    end

    # The template-conditional shape as it actually ships, with real markup around it rather
    # than the orphan on its own: `{% if debug %}<script>…{% endif %}</script>` renders the
    # closer and not the opener, and everything downstream of it used to become unreachable.
    it "finds the base and the links after a template leaves a closer unpaired" do
      body = %(<html><head><meta charset="utf-8"></script>) +
             %(<base href="/app/"><script src="/real.js"></script></head>) +
             %(<body><a href="page1">p</a></body></html>)
      E.base_href(body.to_slice).should eq("/app/")
    end

    # A stray `-->` with no comment open is the same defect wearing the other token: HTML
    # treats it as text, and the walk treated it as the end of the head.
    it "does not let a stray comment close cut the head short" do
      E.base_href(%(<head>--><base href="/app/"></head>).to_slice).should eq("/app/")
    end

    # …and the fix must not have bought that by making orphans invisible to the state machine.
    # A PAIRED raw-text element still masks its contents, `<body` / `</head` still end the
    # head, and an unclosed one still runs to the end.
    it "still ignores a base inside a properly paired element after an orphan close" do
      E.base_href(%(<head></script><script><base href="/js/"></script></head>).to_slice).should be_nil
      E.base_href(%(<head></title><!-- <base href="/old/"> --></head>).to_slice).should be_nil
      E.base_href(%(<head></script></head><body><base href="/late/"></body>).to_slice).should be_nil
      E.base_href(%(<head></style><title><base href="/t/">).to_slice).should be_nil
    end

    # `<base href="">` is legal HTML meaning "the page URL", and it is still the FIRST base:
    # HTML 4.2.3 ignores every one after it, so a later one must not be picked up instead.
    it "keeps first-match-only semantics, empty value included" do
      E.base_href(%(<head><base href=""><base href="/second/"></head>).to_slice).should be_nil
      E.base_href(%(<head><base href="/first/"><base href="/second/"></head>).to_slice)
        .should eq("/first/")
    end

    it "answers nil for a body with no base at all" do
      E.base_href(%(<html><head><title>hi</title></head><body><a href="/a">a</a></body>).to_slice)
        .should be_nil
      E.base_href(Bytes.empty).should be_nil
    end

    # Same contract as every other extractor here: the scan runs over the scrubbed text.
    it "reads a base out of a body that is not valid UTF-8" do
      io = IO::Memory.new
      io.write(Bytes[0xff, 0xfe, 0x80])
      io << %(<head><base href="/ok/"></head>)
      E.base_href(io.to_slice).should eq("/ok/")
    end
  end

  # A character reference in a DECLARED url is the markup's escaping, not part of the url.
  # `&amp;` is how server-side templating spells `&` in an href, so this is the ordinary shape
  # of any linked url with two query parameters; reading it literally sends the origin a
  # parameter named `amp;sort`. The numeric forms are worse — `&#38;` puts a live `#` in front
  # of `Url.resolve`, which reads it as the fragment delimiter and drops the whole query tail.
  describe ".decode_refs" do
    it "resolves the five predefined names and both numeric forms" do
      E.decode_refs("/list?page=2&amp;sort=name").should eq("/list?page=2&sort=name")
      E.decode_refs("/list?page=2&#38;sort=name").should eq("/list?page=2&sort=name")
      E.decode_refs("/list?page=2&#x26;sort=name").should eq("/list?page=2&sort=name")
      E.decode_refs("/a?q=&lt;&gt;&quot;&apos;").should eq(%(/a?q=<>"'))
      E.decode_refs("/a?e=&#x1F600;").should eq("/a?e=\u{1F600}")
    end

    # HTML5 decodes a `;`-less named reference in TEXT but not in an attribute value followed
    # by `=` or an alphanumeric, and that rule exists so legacy query strings keep working.
    # `HTML.unescape` implements the text rule and rewrites both of these, which is why it is
    # not what this uses.
    it "leaves a reference without its semicolon alone" do
      E.decode_refs("/a?x=1&amp=2").should eq("/a?x=1&amp=2")
      E.decode_refs("/a?x=1&ampersand=y").should eq("/a?x=1&ampersand=y")
      E.decode_refs("/a?x=1&notit;y=2").should eq("/a?x=1&notit;y=2")
    end

    # Returned by identity, not rebuilt: `?a=1&b=2` carries an `&` that opens nothing, and it
    # is the commonest shape this runs over.
    it "leaves a url with no reference in it untouched" do
      plain = "/a?x=1&y=2"
      E.decode_refs(plain).should be(plain)
      E.decode_refs("/a/b/c").should eq("/a/b/c")
      E.decode_refs("/a?x=1&y=2").should eq("/a?x=1&y=2")
      E.decode_refs("/a?q=%26amp%3B").should eq("/a?q=%26amp%3B")
      E.decode_refs("").should eq("")
      E.decode_refs("&").should eq("&")
      E.decode_refs("&&&").should eq("&&&")
    end

    it "refuses a numeric reference that names no character" do
      E.decode_refs("/a?x=&#0;").should eq("/a?x=&#0;")
      E.decode_refs("/a?x=&#xD800;").should eq("/a?x=&#xD800;")
      E.decode_refs("/a?x=&#1114112;").should eq("/a?x=&#1114112;")
      E.decode_refs("/a?x=&#zz;").should eq("/a?x=&#zz;")
    end

    # `to_i?` takes a sign and whitespace; a browser leaves these literal.
    it "refuses a numeric reference with a sign or a space" do
      E.decode_refs("/a?x=&#x+41;").should eq("/a?x=&#x+41;")
      E.decode_refs("/a?x=&# 65;").should eq("/a?x=&# 65;")
      E.decode_refs("/a?x=&#-65;").should eq("/a?x=&#-65;")
    end

    # Each `&` used to search the rest of the value for a `;`, by char offset: quadratic on a
    # hostile href of `&&&…`, minutes at the 2 MiB scan cap, on the single scheduler.
    it "stays linear over a long run of ampersands, ASCII or not" do
      long = "é" + "&" * 300_000 + "&amp;"
      started = Time.instant
      E.decode_refs(long).should eq("é" + "&" * 300_000 + "&")
      (Time.instant - started).should be < 1.second
    end

    # Decoding cannot manufacture a request, only a refusal: a decoded CR/LF reaches
    # `Headers.safe_url?` and `Sender#fetch` exactly as a raw one does (#390).
    it "decodes a framing octet rather than hiding it from the gate" do
      E.decode_refs("/a?x=1&#13;&#10;X: 1").should eq("/a?x=1\r\nX: 1")
    end
  end

  describe "character references in declared values" do
    it "decodes them in href / src / action and in a meta refresh" do
      body = %(<a href="/list?page=2&amp;sort=name">x</a>) +
             %(<img src="/i?w=1&#38;h=2">) +
             %(<meta http-equiv="refresh" content="0; url=/next?a=1&amp;b=2">)
      links = html_hrefs(body.to_slice)
      links.should contain("/list?page=2&sort=name")
      links.should contain("/i?w=1&h=2")
      links.should contain("/next?a=1&b=2")
    end

    it "decodes them in a base href" do
      E.base_href(%(<head><base href="/app?v=1&amp;b=2"></head>).to_slice).should eq("/app?v=1&b=2")
    end

    # sitemaps.org REQUIRES the escape in a <loc>, giving `&amp;` as its own example, so an
    # escaped url is the only spelling a conforming sitemap can use.
    it "decodes them in a sitemap loc" do
      body = "<urlset><url><loc>http://h/p?a=1&amp;b=2</loc></url></urlset>".to_slice
      E.from_sitemap(body).should eq(["http://h/p?a=1&b=2"])
    end

    # The endpoint pass reads TEXT. Inside a <script> the five characters `&amp;` are exactly
    # what the script says, and robots.txt is not markup at all.
    it "leaves the text passes alone" do
      # The endpoint pass's own character classes stop at `?` (path branch) and at `;` (url
      # branch), so a text body yields a PREFIX here — what this pins is that nothing rewrote
      # the substring it did take.
      E.from_text(%(see http://h/p?a=1&amp b).to_slice).should eq(["http://h/p?a=1&amp"])
      E.from_robots("Disallow: /x?a=1&amp;b=2\n".to_slice).should eq(["/x?a=1&amp;b=2"])
    end
  end
  # `Engine#extract_links` asks for both on every html-like body; the combined entry point
  # exists so the body's text is scanned into a String once instead of once per question.
  # What it must not do is answer either question differently.
  describe "from_html_with_base" do
    it "agrees with the two calls it replaces" do
      body = %(<html><head><base href="/app/"><a href="x">1</a></head><body>) \
             %(<script>fetch("/api/v1/cart")</script><a href="/b">2</a></body></html>).to_slice
      found, base = E.from_html_with_base(body)
      found.should eq(E.from_html(body))
      base.should eq(E.base_href(body))
      base.should eq("/app/")
      found.map(&.href).should contain("/api/v1/cart")
    end

    it "answers a nil base for a document that declares none" do
      body = %(<a href="/a">x</a>).to_slice
      found, base = E.from_html_with_base(body)
      base.should be_nil
      found.map(&.href).should eq(["/a"])
    end
  end

  # Links a response declares in its HEAD. Pure String helpers — `Engine#header_links` walks
  # the HeaderList and calls these — so the cases are about the field grammars.
  describe "header link sources" do
    it "takes every bracketed target out of an RFC 8288 Link field" do
      v = %(</page/2>; rel="next", <https://api.h/v2/schema>; rel=describedby; type="application/json")
      E.from_link_header(v).should eq(["/page/2", "https://api.h/v2/schema"])
    end

    # The parameters are metadata: `rel`'s value is a relation type, and a `title` may name
    # anything at all. Only what is in angle brackets is a URL.
    it "ignores the parameters beside the target" do
      E.from_link_header(%(</a>; rel="/not-a-link"; title="/nor-this")).should eq(["/a"])
      E.from_link_header("rel=next").should be_empty
      E.from_link_header("<>").should be_empty
    end

    it "reads the url out of a Refresh field, quoted or not" do
      E.refresh_url("5; url=/next").should eq("/next")
      E.refresh_url(%(0;URL='/other')).should eq("/other")
      E.refresh_url("0; url=/a; junk").should eq("/a")
      E.refresh_url("5").should be_nil
    end

    # A cookie scoped to a subtree is the application saying where it is mounted. `Path=/` is
    # the default and says nothing, so it is not a candidate.
    it "takes a narrowing Set-Cookie path and refuses the default one" do
      E.cookie_path("sid=x; Path=/admin; HttpOnly").should eq("/admin")
      E.cookie_path("sid=x; path=/app/v2").should eq("/app/v2")
      E.cookie_path("sid=x; Path=/").should be_nil
      E.cookie_path("sid=x; HttpOnly").should be_nil
      # RFC 6265 5.2.4: a value not starting with '/' is the default path.
      E.cookie_path("sid=x; Path=admin").should be_nil
    end

    # RFC 6265 5.2.4 takes the LAST Path attribute of the field.
    it "takes the last Path when a field repeats it" do
      E.cookie_path("sid=x; Path=/a; Path=/b").should eq("/b")
    end
  end
end

# A header value reaches PCRE, which raises on invalid UTF-8; the raise used to cost the page.
describe "Gori::Discover::Extract header readers on invalid UTF-8" do
  it "reads a Latin-1 Link, Refresh or Set-Cookie value without raising" do
    latin = ->(s : String) { String.new(s.to_slice.map { |b| b == '~'.ord ? 0xe9_u8 : b }) }
    Gori::Discover::Extract.cookie_path(latin.call("sid=~t~; Path=/app")).should eq("/app")
    Gori::Discover::Extract.refresh_url(latin.call("0; url=/n~xt")).should_not be_nil
    Gori::Discover::Extract.from_link_header(latin.call("</a~>; rel=next")).size.should eq(1)
  end
end
