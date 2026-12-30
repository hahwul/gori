require "../../spec_helper"
require "../../support/probe_harness"

private alias Src = Gori::Probe::Passive::SourceCodeDisclosed

private PHP     = "<?php\nrequire_once __DIR__ . '/lib/db.php';\n$pdo = new PDO($dsn, $user, $pass);\n"
private JSP     = "<%@ page language=\"java\" contentType=\"text/html; charset=UTF-8\" pageEncoding=\"UTF-8\"%>\n<%@ taglib prefix=\"c\" uri=\"http://java.sun.com/jsp/jstl/core\" %>\n<html>"
private ASPX    = "<%@ Page Language=\"C#\" AutoEventWireup=\"true\" CodeBehind=\"Default.aspx.cs\" Inherits=\"Shop._Default\" %>\n<!DOCTYPE html>"
private CLASSIC = "<%@LANGUAGE=\"VBSCRIPT\" CODEPAGE=\"65001\"%>\n<% Option Explicit %>\n"
private SANDBOX = "Content-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; sandbox\r\n"

private def html(inner : String) : String
  "<!doctype html><html><head><title>Shop</title></head><body>#{inner}</body></html>"
end

# {row, Content-Type, body, status, extra response header lines, expected evidence or nil}
private ROWS = [
  {"PHP served as text/plain", "text/plain", PHP, 200, "", "PHP source at body start"},
  {"PHP under the handler's type with no handler", "application/x-httpd-php", PHP, 200, "", "PHP source at body start"},
  {"PHP after a BOM and blank lines, as octet-stream", "application/octet-stream", "﻿\r\n\n" + PHP, 200, "", "PHP source at body start"},
  {"PHP with no Content-Type", nil, PHP, 200, "", "PHP source at body start"},
  {"PHP in a bucket that was given no type", "binary/octet-stream", PHP, 200, "", "PHP source at body start"},
  {"an upper-case open tag", "text/plain", PHP.sub("<?php", "<?PHP"), 200, "", "PHP source at body start"},
  {"PHP served as text/html", "text/html", PHP, 200, "", "PHP source at body start"},
  {"PHP carrying a non-UTF-8 byte", "text/plain", String.new("<?php\n$s = \"\xff\";\n".to_slice), 200, "", "PHP source at body start"},
  {"JSP page directive", "text/html", JSP, 200, "", "JSP source at body start"},
  {"JSP taglib after a license comment", "text/plain", "<%-- Copyright Acme --%>\n<%@ taglib prefix=\"c\" uri=\"x\" %>", 200, "", "JSP source at body start"},
  {"ASP.NET Page directive", "text/html", ASPX, 200, "", "ASP.NET source at body start"},
  {"ASP.NET directive spelled in lower case", "text/html", ASPX.sub("Page Language", "page language"), 200, "", "ASP.NET source at body start"},
  {"ASP.NET generic handler", "application/octet-stream", "<%@ WebHandler Language=\"C#\" Class=\"Upload\" %>\nusing System;", 200, "", "ASP.NET source at body start"},
  {"ASP.NET user control", "text/plain", "<%@ Control Language=\"VB\" ClassName=\"Nav\" %>", 200, "", "ASP.NET source at body start"},
  {"classic ASP language directive", "text/plain", CLASSIC, 200, "", "classic ASP source at body start"},
  {"a raw PHP tag in an HTML heading", "text/html", html("<h1><?php echo $title; ?></h1>"), 200, "", "PHP open tag in HTML"},
  {"a raw PHP tag after a closed script holding one", "text/html", html("<script>var a = \"<?php \";</script><p><?php echo 1 ?></p>"), 200, "", "PHP open tag in HTML"},
  {"a raw PHP tag inside <pre>", "text/html", html("<pre><?php echo 1; ?></pre>"), 200, "", "PHP open tag in HTML"},
  {"a raw PHP tag after a quoted '>' in an attribute", "text/html", html("<a title=\"a > b\">x</a><?php echo 1 ?>"), 200, "", "PHP open tag in HTML"},
  {"a raw PHP tag after an apostrophe in an unquoted attribute", "text/html", html("<input value=it's><?php echo 1 ?>"), 200, "", "PHP open tag in HTML"},
  {"a .bak file under Debian's x-trash type", "application/x-trash", PHP, 200, "", "PHP source at body start"},
  {"a raw PHP tag after an end tag with attributes", "text/html", html("<p>x</p class=\"a\"><?php echo 1 ?>"), 200, "", "PHP open tag in HTML"},
  {"known FP: a code host raw view with no download header", "text/plain; charset=utf-8", PHP, 200, "", "PHP source at body start"},

  {"a JSON body carrying code as a string", "application/json", %({"snippet":"<?php echo 1; ?>"}), 200, "", nil},
  {"a JSON-typed body that opens with the tag", "application/json", PHP, 200, "", nil},
  {"a JS bundle containing the literal", "application/javascript", "var t='<?php echo 1 ?>';", 200, "", nil},
  {"a JS-typed body that opens with the tag", "text/javascript", PHP, 200, "", nil},
  {"an XML document", "application/xml", PHP, 200, "", nil},
  {"a download", "text/plain", PHP, 200, "Content-Disposition: attachment; filename=\"index.php\"\r\n", nil},
  {"a code host raw view under a sandbox CSP", "text/plain; charset=utf-8", PHP, 200, SANDBOX, nil},
  {"an XML declaration", "text/plain", "<?xml version=\"1.0\"?>\n<a/>", 200, "", nil},
  {"an xml-stylesheet instruction in HTML", "text/html", "<?xml-stylesheet href=\"a.xsl\"?>" + html("x"), 200, "", nil},
  {"the short echo tag", "text/plain", "<?= $x ?>", 200, "", nil},
  {"the short open tag", "text/plain", "<? echo 1; ?>", 200, "", nil},
  {"<?php without whitespace", "text/plain", "<?phpinfo();", 200, "", nil},
  {"<?php at the very end of the body", "text/plain", "<?php", 200, "", nil},
  {"an ASP code block", "text/plain", "<% Response.Write(\"x\") %>", 200, "", nil},
  {"an EJS template", "text/html", "<%= title %>\n<% items.forEach(function (i) { %>", 200, "", nil},
  {"an EJS comment", "text/html", "<%# note %>", 200, "", nil},
  {"an unknown directive", "text/plain", "<%@ foo bar %>", 200, "", nil},
  {"a page directive never closed", "text/plain", "<%@ page import=\"java.util.*\"\nint x;", 200, "", nil},
  {"a directive closed only past 1 KiB", "text/plain", "<%@ page #{"a" * 1100} %>", 200, "", nil},
  {"a JSP comment that never closes", "text/plain", "<%-- license\n<%@ page %>", 200, "", nil},
  {"a script template string", "text/html", html("<script type=\"text/template\"><?php echo 1 ?></script>"), 200, "", nil},
  {"an HTML comment", "text/html", html("<!-- <?php echo 1 ?> -->"), 200, "", nil},
  {"an HTML comment holding a '>' before the tag", "text/html", html("<!-- a > b <?php echo 1 ?> -->"), 200, "", nil},
  {"a textarea", "text/html", html("<textarea><?php echo 1 ?></textarea>"), 200, "", nil},
  {"a title", "text/html", "<html><head><title>Learn <?php in a day</title></head><body></body></html>", 200, "", nil},
  {"a style element", "text/html", html("<style>/* <?php echo 1 ?> */</style>"), 200, "", nil},
  {"a noscript element", "text/html", html("<noscript><?php echo 1 ?></noscript>"), 200, "", nil},
  {"an xmp element in upper case", "text/html", html("<XMP><?php echo 1 ?></XMP>"), 200, "", nil},
  {"a plaintext element", "text/html", html("<plaintext><?php echo 1 ?>"), 200, "", nil},
  {"a CDATA section", "text/html", html("<svg><![CDATA[ <?php echo 1 ?> ]]></svg>"), 200, "", nil},
  {"a CDATA section holding a '>' before the tag", "text/html", html("<svg><![CDATA[ a > b <?php echo 1 ?> ]]></svg>"), 200, "", nil},
  {"an attribute value", "text/html", html("<button data-clipboard-text=\"<?php echo 1; ?>\">Copy</button>"), 200, "", nil},
  {"an attribute value holding a '>' before the tag", "text/html", html("<a title=\"a > <?php echo 1 ?>\">x</a>"), 200, "", nil},
  {"an unquoted attribute value", "text/html", html("<input value=<?php echo 1 ?>>"), 200, "", nil},
  {"highlighted source", "text/html", html("<code>&lt;?php echo 1; ?&gt;</code>"), 200, "", nil},
  {"an unclosed comment before the tag", "text/html", html("<!-- x <?php echo 1 ?>"), 200, "", nil},
  {"an unclosed script before the tag", "text/html", html("<script>var x; <?php echo 1 ?>"), 200, "", nil},
  {"an unclosed textarea before the tag", "text/html", html("<textarea><?php echo 1 ?>"), 200, "", nil},
  {"a script whose end tag only looks like one", "text/html", html("<script>a = '</scripts>'; <?php echo 1 ?></script>"), 200, "", nil},
  {"a tag inside a plain-text XML file", "text/plain", "<?xml version=\"1.0\"?>\n<a><?php echo 1 ?></a>\n", 200, "", nil},
  {"a JSON object PHP served under its default text/html", "text/html; charset=UTF-8", %({"success":true,"data":{"help":"Add <?php echo do_shortcode('[gallery]'); ?> to your theme."}}), 200, "", nil},
  {"a JSON array under text/html", "text/html; charset=UTF-8", %([{"id":1,"code":"<?php the_content(); ?>"}]), 200, "", nil},
  {"a JSONP body under text/html", "text/html; charset=UTF-8", %(cb({"html":"<?php echo 1 ?>"})), 200, "", nil},
  {"a script holding <!-- and a nested end tag", "text/html", html("<script><!--\ndocument.write('<script src=\"a.js\"></script>');\nvar sample = '<?php echo 1 ?>';\n//--></script>"), 200, "", nil},
  {"the rest of a page after a script holding <!--", "text/html", html("<script><!-- x //--></script><p><?php echo 1 ?></p>"), 200, "", nil},
  {"a bogus comment", "text/html", html("<!ELEMENT x <?php echo 1 ?>>"), 200, "", nil},
  {"an end tag's attribute", "text/html", html("<p>x</p title=\"<?php echo 1 ?>\">"), 200, "", nil},
  {"a quoted value after a quote inside an unquoted value", "text/html", html("<a b=c=\"x d=\"y><?php echo 1 ?>\">l</a>"), 200, "", nil},
  {"a raw view with an inline Content-Disposition", "text/plain; charset=utf-8", PHP, 200, "Content-Disposition: inline\r\n", nil},
  {"a raw view naming its file inline", "text/plain; charset=utf-8", PHP, 200, "Content-Disposition: inline; filename=\"index.php\"\r\n", nil},
  {"a tag in the middle of a text file", "text/plain", "Example:\n<?php echo 1; ?>\n", 200, "", nil},
  {"a 404 page echoing the path", "text/html", html("Not found: <?php echo 1 ?>"), 404, "", nil},
  {"a 500", "text/plain", PHP, 500, "", nil},
  {"a GIF polyglot", "image/gif", String.new("GIF89a<?php system($_GET['c']); ?>".to_slice + Bytes[0xff, 0xfe]), 200, "", nil},
]

private def src(store, ct : String?, body : String, status = 200, headers = "")
  head = "HTTP/1.1 #{status} X\r\n#{ct ? "Content-Type: #{ct}\r\n" : ""}#{headers}\r\n"
  probe_check(Src.new, probe_capture_flow(store, head, status: status, content_type: ct, body: body))
end

describe Src do
  ROWS.each do |(row, ct, body, status, headers, expected)|
    it(expected ? "fires: #{row}" : "refuses: #{row}") do
      with_store do |store|
        dets = src(store, ct, body, status, headers)
        if expected
          dets.map(&.evidence).should eq([expected])
          dets[0].code.should eq("source_code_disclosed")
          dets[0].category.should eq(Gori::Probe::Category::INFOLEAK)
          dets[0].severity.should eq(expected.ends_with?("in HTML") ? Gori::Store::Severity::Low : Gori::Store::Severity::Medium)
        else
          dets.should be_empty
        end
      end
    end
  end

  shell = "<?php system($_GET['c']); ?>"
  # {row, method, target, request headers, request body, Content-Type, response body}
  [
    {"an upload preview echoing the file", "POST", "/upload", "", "------b\r\nContent-Disposition: form-data; name=\"f\"; filename=\"a.php\"\r\n\r\n<?PHP echo 1; ?>\r\n------b--\r\n", "text/plain", PHP},
    {"a reflected query parameter, percent-encoded", "GET", "/preview?src=%3C%3Fphp%20echo%201", "", nil, "text/html", html("<p><?php echo 1</p>")},
    {"a reflected JSP directive", "POST", "/render", "", "tpl=<%@ page import=\"x\" %>", "text/html", JSP},
    {"a page reflecting a User-Agent payload", "GET", "/", "User-Agent: #{shell}\r\n", nil, "text/html", html("<p>Your browser: #{shell}</p>")},
    {"a page reflecting a Referer payload", "GET", "/", "Referer: https://acme.test/#{shell}\r\n", nil, "text/html", html("<p>Back to #{shell}</p>")},
    {"a text file echoing a User-Agent payload", "GET", "/", "User-Agent: #{shell}\r\n", nil, "text/plain", "#{shell}\n"},
  ].each do |(row, method, target, req_headers, req_body, ct, body)|
    it "refuses: #{row}" do
      with_store do |store|
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: #{ct}\r\n\r\n", method: method,
          target: target, req_headers: req_headers, req_body: req_body, content_type: ct, body: body)
        probe_check(Src.new, detail).should be_empty
      end
    end
  end

  it "keeps the code itself out of the evidence" do
    with_store do |store|
      src(store, "text/plain", "<?php\n$secret = 'hunter2';\n").first.evidence.not_nil!.should_not contain("hunter2")
      Gori::Store.accumulate_evidence?("source_code_disclosed").should be_true
    end
  end

  it "reports a served wp-config.php both as source and as exposed credentials" do
    with_store do |store|
      body = "<?php\ndefine( 'DB_NAME', 'wp' );\ndefine( 'DB_PASSWORD', 'not-a-real-one' );\n"
      codes = probe_codes_of(probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n",
        content_type: "text/plain", body: body))
      codes.should contain("source_code_disclosed")
      codes.should contain("exposed_config")
    end
  end

  it "walks hostile 64 KiB pages quickly" do
    with_store do |store|
      n = 64 * 1024
      tail = "<?php echo 1 ?>"
      # Each page is filled to just under the body cap, so its closing PHP tag is still read and
      # the walk runs to the end. A page cut short of that tag never starts the walk.
      fill = ->(head : String, unit : String) { head + unit * ((n - head.bytesize - tail.bytesize) // unit.bytesize) + tail }
      bodies = [
        "<script>" + "<?php " * (n // 6),
        fill.call("<p>", "<textarea>"),
        fill.call("<a ", "\""),
        fill.call("<a title=", "\""),
        fill.call("<p>", "</"),
        fill.call("<p>", "<"),
        fill.call("<p>", "<!--"),
        fill.call("<p>", "<![CDATA["),
        fill.call("<p><script>", "</scrip"),
        fill.call("<p>", "</a b=\""),
        fill.call("<p>", "<!x"),
        fill.call("<p><a b=", "c=\""),
        fill.call("<p>", "<script><!--</script>"),
        fill.call("<html>", "<script></script>"),
        fill.call("<p>", "<b>"),
        fill.call("<p>", "<style></style>"),
        fill.call("<p>", "<a href='x'>"),
        "<%@ page " + "a" * n,
        "<%--" * (n // 4),
        "<%-- --%>" * (n // 9) + "<%@ page %>",
      ]
      bodies.each do |body|
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n", content_type: "text/html", body: body)
        body.bytesize.should be <= n if body.ends_with?(tail)
        elapsed = Time.measure { probe_check(Src.new, detail) }
        elapsed.should be < 100.milliseconds, body[0, 40]
      end
    end
  end

  it "runs from the passive scan" do
    with_store do |store|
      probe_codes_of(probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n",
        content_type: "text/plain", body: PHP)).should contain("source_code_disclosed")
    end
  end

  it "leaves a public code host or paste site alone, and still reports a self-hosted forge" do
    with_store do |store|
      seen = ->(host : String) {
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n",
          host: host, content_type: "text/plain; charset=utf-8", body: PHP)
        probe_check(Src.new, detail).map(&.code)
      }
      seen.call("raw.githubusercontent.com").should be_empty
      seen.call("gist.github.com").should be_empty
      seen.call("gitlab.com").should be_empty
      seen.call("pastebin.com").should be_empty
      seen.call("git.acme.test").should eq(["source_code_disclosed"])
      seen.call("notgithub.com").should eq(["source_code_disclosed"])
      seen.call("github.com.evil.test").should eq(["source_code_disclosed"])
    end
  end

  it "reads PHP under a server's own name for its handler" do
    with_store do |store|
      {"application/x-httpd-php", "application/x-httpd-php74", "application/x-httpd-ea-php81"}.each do |type|
        probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: #{type}\r\n\r\n", content_type: type, target: "/a.php", body: "<?php echo 1; $x = $_GET['a']; ?>").count(&.code.==("source_code_disclosed")).should eq(1), type
      end
    end
  end
end
