require "../support/unit"
require "../../src/gori/dom/csp"
require "../../src/gori/dom/head"
require "../../src/gori/dom/markup"
require "../../src/gori/dom/report"
require "../../src/gori/dom/script"

private HASH   = "'sha256-H='"
private REPORT = "app.test/__gori_dom/t"

private def allow(policy : String) : String
  Gori::Dom::Csp.allow(policy, HASH, REPORT)
end

private def inject(html : String, declared : Bool = true) : String
  String.new(Gori::Dom::Markup.inject(html.to_slice, "<S>", declared: declared) { |policy| allow(policy) })
end

private def parse(json : String) : Array(Gori::Dom::Entry)
  Gori::Dom::Report.parse(json.to_slice, "https://app.test").entries
end

describe Gori::Dom::Csp do
  it "adds the hash and the report path to the directives that restrict them" do
    allow("script-src 'self'; connect-src https://api.test").should eq(
      "script-src 'self' #{HASH}; connect-src https://api.test #{REPORT}")
    allow("script-src 'nonce-a' 'strict-dynamic'").should eq("script-src 'nonce-a' 'strict-dynamic' #{HASH}")
    allow("default-src 'none'; script-src 'none'").should eq(
      "default-src 'none'; script-src #{HASH}; connect-src #{REPORT}")
  end

  it "copies default-src when the policy has no directive of its own" do
    allow("default-src 'self' cdn.test;").should eq("default-src 'self' cdn.test; script-src 'self' cdn.test #{HASH}")
    allow("DEFAULT-SRC 'none'").should eq("DEFAULT-SRC 'none'; script-src #{HASH}; connect-src #{REPORT}")
  end

  it "edits script-src-elem ahead of script-src" do
    allow("script-src 'self'; script-src-elem cdn.test; connect-src *").should eq(
      "script-src 'self'; script-src-elem cdn.test #{HASH}; connect-src *")
  end

  # A hash would switch `'unsafe-inline'` off and stop every inline script the page has.
  it "leaves a policy that already runs inline scripts alone" do
    policy = "script-src 'self' 'unsafe-inline'; img-src *"
    allow(policy).should eq(policy)
    allow("script-src 'unsafe-inline' 'nonce-a'").should eq("script-src 'unsafe-inline' 'nonce-a' #{HASH}")
  end

  it "edits each comma-joined policy and leaves one that restricts nothing" do
    allow("img-src *, script-src 'self'").should eq("img-src *, script-src 'self' #{HASH}")
    allow("upgrade-insecure-requests").should eq("upgrade-insecure-requests")
    allow("").should eq("")
  end
end

describe Gori::Dom::Markup do
  it "puts the script first in the head, after what must come before it" do
    inject("<!doctype html><html lang=en><head><title>t</title>").should eq(
      "<!doctype html><html lang=en><head><S><title>t</title>")
    inject("<!-- a > b -->\n<!DOCTYPE html>\n<html>\n<!-- c --><HEAD data-a='>'>x").should eq(
      "<!-- a > b -->\n<!DOCTYPE html>\n<html>\n<!-- c --><HEAD data-a='>'><S>x")
    inject("<p>hi").should eq("<S><p>hi")
    inject("\n<header>x").should eq("<S>\n<header>x")
    inject("<!--><title>x").should eq("<!--><S><title>x")
    inject("").should eq("<S>")
  end

  it "keeps a byte order mark first" do
    body = Bytes[0xef, 0xbb, 0xbf] + "<html>".to_slice
    Gori::Dom::Markup.inject(body, "<S>", declared: false) { |p| p }.should eq(body + "<S>".to_slice)
  end

  it "changes no byte of a page that is not valid UTF-8" do
    body = "<html><p>".to_slice + Bytes[0xff, 0x80, 0xc3]
    Gori::Dom::Markup.inject(body, "<S>", declared: true) { |p| p }.should eq(
      "<html><S><p>".to_slice + Bytes[0xff, 0x80, 0xc3])
  end

  # The script is longer than the 1024 bytes a browser looks for the charset in.
  it "moves a charset declared in the page ahead of the script" do
    inject(%(<head><meta charset="euc-kr">), declared: false).should eq(
      %(<head><meta charset="euc-kr"><S><meta charset="euc-kr">))
    inject(%(<head><meta http-equiv=content-type content="text/html; charset=shift_jis">), declared: false)
      .should start_with(%(<head><meta charset="shift_jis"><S>))
    inject(%(<head><meta charset="x&quot;>">), declared: false).should start_with("<head><S>")
  end

  it "edits a policy the page declares in its own head, and not one inside a script" do
    inject(%(<head><meta http-equiv="Content-Security-Policy" content="connect-src 'none'"></head>)).should eq(
      %(<head><S><meta http-equiv="Content-Security-Policy" content="connect-src #{REPORT}"></head>))
    plain = %(<head><script>x='<meta http-equiv="Content-Security-Policy" content="connect-src a">'</script></head>)
    inject(plain).should eq(plain.sub("<head>", "<head><S>"))
    unquoted = %(<head><meta http-equiv=Content-Security-Policy content=default-src>)
    inject(unquoted).should eq(unquoted.sub("<head>", "<head><S>"))
  end

  # Quadratic, this took minutes and stopped every connection gori carries.
  it "reads a page of tags that never close once" do
    {"<a ", "<a x=\"", "<!--", "<script><", "</a "}.each do |piece|
      page = piece * 200_000
      started = Time.instant
      inject(page, declared: false).bytesize.should eq(page.bytesize + 3)
      (Time.instant - started).should be < 2.seconds
    end
  end
end

describe Gori::Dom::Head do
  it "replaces a value, drops a line and leaves the rest byte for byte" do
    head = "GET / HTTP/1.1\r\nHost: a\r\nAccept-Encoding: gzip, br\r\nIf-None-Match: \"x\"\r\nX:  y \r\n\r\n".to_slice
    edited = Gori::Dom::Head.edit(head) do |name, value|
      case name
      when "accept-encoding" then "identity"
      when "if-none-match"   then nil
      else                        value
      end
    end
    String.new(edited).should eq("GET / HTTP/1.1\r\nHost: a\r\nAccept-Encoding: identity\r\nX:  y \r\n\r\n")
    Gori::Dom::Head.edit(head) { |_, value| value }.should eq(head)
    String.new(Gori::Dom::Head.add(edited, "A: b")).should end_with("X:  y \r\nA: b\r\n\r\n")
  end
end

describe Gori::Dom::Script do
  it "is one inline element whose hash matches its text" do
    script = Gori::Dom::Script.new("ab" * 16)
    script.tag.should_not contain('\n')
    script.tag.count('<').should eq(script.tag.scan(/<[^\/]|<\//).size)
    script.tag.scan("</script").size.should eq(1)
    code = script.tag[8..-10]
    digest = Base64.strict_encode(OpenSSL::Digest.new("SHA256").update(code).final)
    script.csp_hash.should eq("'sha256-#{digest}'")
  end

  it "knows a report path of any session, and nothing else" do
    Gori::Dom::Script.report_path?(Gori::Dom::Script.new.path).should be_true
    ["/__gori_dom/", "/__gori_dom/#{"a" * 31}", "/__gori_dom/#{"A" * 32}", "/__gori_dom/#{"a" * 32}?x", "/"].each do |path|
      Gori::Dom::Script.report_path?(path).should be_false
    end
  end
end

describe Gori::Dom::Report do
  it "reads a sink write with its place in the script" do
    stack = "    at render (https://app.test/app.js?v=9:4:58)\\n    at https://app.test/app.js?v=9:5:1"
    entry = parse(%({"e":[{"k":"innerHTML","f":"hash:name","v":"Hi <b>x</b>","z":11,"s":"#{stack}",) +
                  %("u":"https://evil.test/profile?a=1#name=x","n":3}]})).first
    entry.name.should eq("innerHTML")
    entry.source.should eq("hash:name")
    entry.location.should eq("https://app.test/app.js:4:58")
    entry.stack.should eq("render\thttps://app.test/app.js?v=9:4:58\n\thttps://app.test/app.js?v=9:5:1")
    # The host is the one the report was sent to, whatever the page claims.
    entry.page.should eq("https://app.test/profile")
    entry.page_url.should eq("https://app.test/profile?a=1#name=x")
    entry.hits.should eq(3)
  end

  it "reads the stack format of Firefox and Safari" do
    parse(%({"e":[{"k":"innerHTML","v":"x","s":"render@https://app.test/a.js:4:58\\n@https://app.test/:1:2"}]}))
      .first.location.should eq("https://app.test/a.js:4:58")
  end

  it "gives code behind the hook on its line the column the origin's page has" do
    at = ->(line : Int32, column : Int32) { "    at f (https://app.test/p:#{line}:#{column})" }
    writes = {at.call(1, 5120), at.call(1, 90), at.call(2, 5120)}.map { |s| %({"k":"innerHTML","v":"x","s":"#{s}"}) }
    body = %({"t":"#{at.call(1, 300)}","e":[#{writes.join(',')}]})
    Gori::Dom::Report.parse(body.to_slice, "https://app.test", 5000).entries.map(&.location)
      .should eq(["https://app.test/p:1:120", "https://app.test/p:1:90", "https://app.test/p:2:5120"])
  end

  it "reads a listener and what it does with the origin" do
    entry = parse(%({"l":[{"h":"function(e){ if(e.origin !== 'https://a.test') return; run(e.data) }","n":0}]})).first
    entry.kind.listener?.should be_true
    entry.name.should eq("origin !==")
    entry.hits.should eq(0)
  end

  it "keeps a value cut inside a surrogate pair" do
    parse(%({"e":[{"k":"innerHTML","v":"a\\ud83d"},{"k":"innerHTML","v":"\\ud83d\\ude00 \\\\ud83d"}]}))
      .map(&.value).should eq(["a\u{fffd}", "\u{1f600} \\ud83d"])
    parse(%({"e":[{"k":"innerHTML","v":"\\n\\\\\\ude00\\"\\u0041\\ud83d\\n\\uD83D\\uDE00\\ud83d\\ud83d\\ude00"}]}))
      .map(&.value).should eq(["\n\\\u{fffd}\"A\u{fffd}\n\u{1f600}\u{fffd}\u{1f600}"])
  end

  it "reads the addresses a page showed, whole or not at all" do
    long = "/#{"a" * Gori::Dom::Report::MAX_URL}"
    report = Gori::Dom::Report.parse(%({"d":"/app","r":["/app/users","/app#/orders",7,null,"#{long}"]}).to_slice, "https://app.test")
    report.routes.should eq(["/app/users", "/app#/orders"])
    report.document.should eq("/app")
    report.entries.should be_empty
    report.empty?.should be_false
    many = (0..Gori::Dom::Report::MAX_ROUTES).map { |i| %("/p#{i}") }.join(',')
    Gori::Dom::Report.parse(%({"r":[#{many}]}).to_slice, "https://app.test").routes.size.should eq(Gori::Dom::Report::MAX_ROUTES)
    [%({"r":"/x"}), %({"r":{"a":1}}), %({"d":[1]}), "{}"].each do |json|
      Gori::Dom::Report.parse(json.to_slice, "https://app.test").empty?.should be_true
    end
  end

  it "drops what is not a report and never raises" do
    ["", "[]", "null", "{", %({"e":1}), %({"e":[1,null,{"k":"<b>"},{}],"l":[{"h":""}]}), "[" * 5000].each do |json|
      parse(json).should be_empty
    end
    Gori::Dom::Report.parse(Bytes[0xff, 0xfe, 0x00], "https://app.test").should be_empty
    parse(%({"e":[{"k":"innerHTML","v":"x","n":99999999999999999999}]})).size.should be <= 1
  end
end

describe Gori::Dom::OriginCheck do
  it "names the check, loosest first" do
    {
      "e => run(e.data)"                                             => "none seen",
      "e => { /* e.origin === 'x' */ run(e.data) }"                  => "none seen",
      "e => { if (e.origin === o) run() }"                           => "origin ===",
      "e => { if (e.origin.indexOf('app.test') > -1) run() }"        => "origin.indexOf()",
      "e => { if (/app.test/.test(e.origin)) run() }"                => "regex on origin",
      "e => { if (allowed.includes(e.origin)) run() }"               => "origin in a list",
      "e => { if (e.source !== frame.contentWindow) return; run() }" => "source compared",
      "({origin, data}) => check(origin, data)"                      => "origin read",
      "function () { [native code] }"                                => "source hidden",
    }.each { |source, name| Gori::Dom::OriginCheck.classify(source).should eq(name) }
  end
end
