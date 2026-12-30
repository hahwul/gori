require "../../spec_helper"

# Context is the per-flow parse/decode cache every passive rule reads from. It needs no Store:
# a FlowDetail is a plain record, so these build one directly. What is pinned here is the two
# properties the rules depend on and that an optimisation of this file could silently break —
# the body text handed to PCRE is always valid UTF-8, and the two client-script views agree
# with the lexer whichever one a rule asks for first.

private alias Passive = Gori::Probe::Passive

private def ctx_for(body : Bytes?, content_type : String?, resp_head : String) : Passive::Context
  row = Gori::Store::FlowRow.new(
    1_i64, 1_i64, "https", "GET", "app.example", 443, "/",
    200, (body.try(&.size) || 0).to_i64, Gori::Store::FlowState::Complete,
    content_type: content_type)
  detail = Gori::Store::FlowDetail.new(
    row, "HTTP/1.1", "GET / HTTP/1.1\r\nHost: app.example\r\n\r\n".to_slice, nil,
    resp_head.to_slice, body)
  Passive::Context.new(detail)
end

private HTML_HEAD = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n"
private PNG_HEAD  = "HTTP/1.1 200 OK\r\nContent-Type: image/png\r\n\r\n"
private TEXT_HEAD = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n"

private DOC = <<-HTML
  <!doctype html><html><body><script>
  var s = "keep //me"; /* drop me */ el.innerHTML = location.hash; // drop me too
  </script></body></html>
  HTML

describe Gori::Probe::Passive::Context do
  describe "#html?" do
    it "recognizes exact HTML and XHTML media types, including parameters" do
      ctx_for("<html/>".to_slice, "text/html; charset=utf-8", HTML_HEAD).html?.should be_true
      ctx_for("<html/>".to_slice, "application/xhtml+xml; charset=utf-8",
        "HTTP/1.1 200 OK\r\nContent-Type: application/xhtml+xml; charset=utf-8\r\n\r\n").html?.should be_true
    end

    it "does not treat an unrelated media type containing an HTML substring as a document" do
      ctx_for("<html/>".to_slice, "application/example; note=text/html", HTML_HEAD).html?.should be_false
    end
  end

  describe "#body_text" do
    # The repair moved from a bare `String#scrub` to `Utf8.text`, which asks the cheap
    # `valid_encoding?` question first and only scrubs what actually needs it. Every rule then
    # hands this string to PCRE2, which RAISES on invalid UTF-8 rather than failing to match —
    # so "always valid" is a correctness property, not a nicety.
    it "repairs a body that is not valid UTF-8" do
      ctx = ctx_for(Bytes[0x41, 0xff, 0xfe, 0x42], "text/plain", TEXT_HEAD)
      text = ctx.body_text.not_nil!
      text.valid_encoding?.should be_true
      text.should eq(String.new(Bytes[0x41, 0xff, 0xfe, 0x42]).scrub)
    end

    it "hands back a valid body unchanged" do
      ctx = ctx_for("héllo = 1".to_slice, "text/plain", HTML_HEAD)
      ctx.body_text.should eq("héllo = 1")
    end

    it "is nil when there is no body" do
      ctx_for(nil, "text/html", HTML_HEAD).body_text.should be_nil
    end

    # Scrubbing a binary body turned each stray byte into a 3-byte U+FFFD that every body rule
    # then walked (~600µs per image) — see `bench/probe_passive_bench.cr`'s binary row.
    it "reads a declared-binary body that is not UTF-8 as no text" do
      png = Bytes[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0xff]
      ctx_for(png, "image/png", PNG_HEAD).body_text.should be_nil
      ctx_for(png, "font/woff2", PNG_HEAD).body_text.should be_nil
      ctx_for(png, "application/wasm", PNG_HEAD).body_text.should be_nil
    end

    # The skip needs BOTH halves: a text error page served under an image type is still read,
    # because what it carries (a stack trace, a key) is exactly what the body rules look for.
    it "still reads a text body mislabelled with a binary type" do
      ctx_for("Traceback (most recent call last):".to_slice, "image/png", PNG_HEAD)
        .body_text.should eq("Traceback (most recent call last):")
    end

    # The cap can split the last character of a mislabelled text body; that tail used to fail
    # the UTF-8 check, so a >64 KiB text page served as an image read as no text at all.
    it "still reads a mislabelled text body whose last character the cap splits" do
      cap = Passive::Context::BODY_CAP
      text = "Traceback (most recent call last):\n" + "x" * (cap - 37) + "한글 tail"
      ctx_for(text.to_slice, "image/png", PNG_HEAD).body_text.not_nil!.should start_with("Traceback")
    end

    # The skip is for the built-ins; an operator's custom rule may be hunting exactly what hides
    # in a declared-binary body (a GIF/PHP polyglot).
    it "hands custom rules the scrubbed text of a declared-binary body" do
      io = IO::Memory.new
      io.write Bytes[0x47, 0x49, 0x46, 0x38, 0x39, 0x61, 0xff, 0xfe, 0x00, 0x80]
      io << "<?php system($_GET['c']); ?>"
      ctx = ctx_for(io.to_slice, "image/gif", "HTTP/1.1 200 OK\r\nContent-Type: image/gif\r\n\r\n")
      ctx.body_text.should be_nil
      ctx.operator_body_text.not_nil!.should contain("<?php")
      ctx.operator_whole_text.not_nil!.should contain("image/gif")
      {"body", "whole"}.each do |region|
        r = Gori::Probe::CustomRule.new("1", "polyglot", "d", "response", region, "regex", "<\\?php",
          Gori::Store::Severity::High, "project", true)
        acc = [] of Gori::Probe::Detection
        r.check(ctx, acc)
        acc.map(&.code).should eq(["custom_p_1"])
      end
    end

    # SVG is XML text — and a script carrier — so it is never treated as binary; neither is
    # octet-stream, the sniffable type MimeConfusion reads.
    it "keeps repairing SVG and octet-stream bodies" do
      bad = Bytes[0x3c, 0x73, 0x76, 0x67, 0xff]
      ctx_for(bad, "image/svg+xml", PNG_HEAD).body_text.should eq(String.new(bad).scrub)
      ctx_for(bad, "application/octet-stream", PNG_HEAD).body_text.should eq(String.new(bad).scrub)
    end
  end

  describe "a binary body that no type says is one" do
    data = Bytes.new(40_000) { |i| i % 7 == 0 ? 0_u8 : (0x80 + i % 60).to_u8 }
    "MAPTILE\0".to_slice.copy_to(data)
    "<?php eval($_GET[1]);".to_slice.copy_to(data[30_000, 21])

    it "is read where it begins, and whole by an operator's rule" do
      {"application/octet-stream", "application/x-protobuf", %(application/octet-stream; name="report.html")}.each do |type|
        ctx = ctx_for(data, type, "HTTP/1.1 200 OK\r\n\r\n")
        ctx.body_text.should eq(String.new(data[0, Passive::Context::BINARY_CAP]).scrub)
        ctx.operator_body_text.should eq(String.new(data).scrub)
        ctx.operator_whole_text.not_nil!.should contain("<?php eval")
      end
    end

    it "is read whole where it is a database, or where the server gives it no type or calls it text" do
      base = data.dup.tap { |copy| "SQLite format 3\0".to_slice.copy_to(copy) }
      ctx_for(base, "application/octet-stream", "HTTP/1.1 200 OK\r\n\r\n").body_text.should eq(String.new(base).scrub)
      ctx_for(data, nil, "HTTP/1.1 200 OK\r\n\r\n").body_text.should eq(String.new(data).scrub)
      ctx_for(data, "application/vnd.openxmlformats-officedocument.wordprocessingml.document", "HTTP/1.1 200 OK\r\n\r\n").body_text.should be_nil
      {"text/plain", "application/json", "text/css", "text/xml"}.each { |type| ctx_for(data, type, TEXT_HEAD).body_text.should eq(String.new(data).scrub) }
      # A character that the 64 KB end in makes no text a binary one.
      text = "a\0" + "é" * 40_000
      ctx_for(text.to_slice, nil, "HTTP/1.1 200 OK\r\n\r\n").body_text.not_nil!.size.should be > 32_000
    end

    it "is read whole for a page, a script and a text in another charset" do
      ctx_for(data, "text/html", HTML_HEAD).body_text.should eq(String.new(data).scrub)
      ctx_for(data, "text/javascript", HTML_HEAD).body_text.should eq(String.new(data).scrub)
      latin = data.map { |byte| byte == 0 ? 0x20_u8 : byte }
      ctx_for(latin, "text/plain", TEXT_HEAD).body_text.should eq(String.new(latin).scrub)
    end
  end

  describe "#release" do
    it "leaves the buffer to the next scan, never to one that runs beside it" do
      gzip = ->(text : String) { IO::Memory.new.tap { |io| Compress::Gzip::Writer.open(io, &.print(text)) }.to_slice }
      head = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Encoding: gzip\r\n\r\n"
      one, two = ctx_for(gzip.call("one " * 900), "text/plain", head), ctx_for(gzip.call("two " * 900), "text/plain", head)
      one.body_start(4).should eq("one ".to_slice)
      two.body_start(4).should eq("two ".to_slice)
      one.body_text.should eq("one " * 900)
      kept = two.body_text
      one.release
      two.release
      three = ctx_for(gzip.call("three " * 900), "text/plain", head)
      three.body_text.should eq("three " * 900)
      kept.should eq("two " * 900)
      two.release # a second one gives nothing back
      three.body_start(6).should eq("three ".to_slice)
    end
  end

  # Both views come from ONE lex per fragment (JsScan.strip_both), filled by whichever getter is
  # asked first. A rule order that happens to ask for the comments-only view first must see the
  # same thing as one that asks for the stripped view first.
  describe "client script views" do
    it "matches the lexer when client_code is asked for first" do
      ctx = ctx_for(DOC.to_slice, "text/html", HTML_HEAD)
      ctx.client_code.should eq(ctx.client_scripts.map { |s| Passive::JsScan.strip(s) })
      ctx.client_scripts_nocomment.should eq(ctx.client_scripts.map { |s| Passive::JsScan.strip_comments(s) })
    end

    it "matches the lexer when client_scripts_nocomment is asked for first" do
      ctx = ctx_for(DOC.to_slice, "text/html", HTML_HEAD)
      ctx.client_scripts_nocomment.should eq(ctx.client_scripts.map { |s| Passive::JsScan.strip_comments(s) })
      ctx.client_code.should eq(ctx.client_scripts.map { |s| Passive::JsScan.strip(s) })
    end

    it "keeps the two views distinct — strings survive only in the comments-only one" do
      ctx = ctx_for(DOC.to_slice, "text/html", HTML_HEAD)
      ctx.client_code.first.includes?("keep //me").should be_false
      ctx.client_scripts_nocomment.first.includes?("keep //me").should be_true
      ctx.client_scripts_nocomment.first.includes?("drop me").should be_false
    end

    it "memoises both as empty for a response with no script" do
      ctx = ctx_for("image bytes".to_slice, "image/png", PNG_HEAD)
      ctx.client_code.should be_empty
      ctx.client_scripts_nocomment.should be_empty
    end
  end

  describe "#structured_body_text" do
    it "extends JSON only when a structured rule asks for it" do
      body = %({"openapi":"3.0.3","info":{"description":"#{"x" * 70_000}"},"paths":{}})
      ctx = ctx_for(body.to_slice, "application/json", "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n")
      ctx.body_text.not_nil!.bytesize.should eq(Passive::Context::BODY_CAP)
      ctx.structured_body_text.not_nil!.bytesize.should be > Passive::Context::BODY_CAP
      ctx.structured_body_text.should eq(ctx.structured_body_text)
    end

    it "does not decode non-JSON bodies through the structured path" do
      ctx_for("x".to_slice, "text/plain", TEXT_HEAD).structured_body_text.should be_nil
      pdf = "application/pdf; profile=application/json"
      ctx_for(%({"paths":{}}).to_slice, pdf,
        "HTTP/1.1 200 OK\r\nContent-Type: #{pdf}\r\n\r\n").structured_body_text.should be_nil
    end
  end

  it "reads a body behind its byte order mark, which an operator's rule still sees" do
    with_store do |store|
      flow = ->(body : String) { Gori::Probe::Passive::Context.new(probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n", content_type: "application/json", body: body)) }
      ctx = flow.call(%(\u{FEFF}{"a":1}))
      ctx.body_text.should eq(%({"a":1}))
      ctx.operator_body_text.should eq(%(\u{FEFF}{"a":1}))
      ctx.operator_whole_text.not_nil!.should end_with(%(\u{FEFF}{"a":1}))
      ctx.body_capped?.should be_false
      flow.call("\u{FEFF}" + "a" * Gori::Probe::Passive::Context::BODY_CAP).body_capped?.should be_true
      flow.call("\u{FEFF}").body_text.should be_nil
      plain = flow.call(%({"a":1}))
      plain.operator_body_text.should be(plain.body_text)
    end
  end
end
