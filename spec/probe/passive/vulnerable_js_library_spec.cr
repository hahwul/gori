require "../../spec_helper"
require "../../support/probe_harness"

private def page_hits(store, html : String) : Array(String?)
  detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n", body: html)
  probe_check(Gori::Probe::Passive::VulnerableJsLibrary.new, detail).map(&.evidence)
end

private def script_hits(store, target : String, body : String, *, ct = "application/javascript", status = 200,
                        fetch = "Sec-Fetch-Site: same-origin\r\n") : Array(String?)
  detail = probe_capture_flow(store, "HTTP/1.1 #{status} OK\r\nContent-Type: #{ct}\r\n\r\n",
    target: target, content_type: ct, body: body, status: status, req_headers: fetch)
  probe_check(Gori::Probe::Passive::VulnerableJsLibrary.new, detail).map(&.evidence)
end

private def tag(src : String) : String
  %(<html><head><script src="#{src}"></script></head><body>hi</body></html>)
end

private JQ    = "jQuery 1.12.4: XSS in htmlPrefilter (CVE-2020-11022) fixed in 3.5.0"
private JQ341 = "jQuery 3.4.1: XSS in htmlPrefilter (CVE-2020-11022) fixed in 3.5.0"
private JQUI  = "jQuery UI 1.12.1: XSS in widget options and labels (CVE-2021-41184/CVE-2022-31160) fixed by 1.13.2"
private PDF   = "PDF.js 2.16.105: script execution from a crafted PDF (CVE-2024-4367) fixed in 4.2.67"
private NG    = "AngularJS 1.8.2: end of life since 2022 with known sandbox escapes and XSS"
private BS3   = "Bootstrap 3.3.7: XSS in tooltip data-template (CVE-2019-8331) fixed in 3.4.1"
private BS4   = "Bootstrap 4.1.3: XSS in tooltip data-template (CVE-2019-8331) fixed in 4.3.1"
private LD    = "lodash 4.17.15: prototype pollution (CVE-2020-8203) and template command injection (CVE-2021-23337) fixed by 4.17.21"
private DP    = "DOMPurify 2.0.12: mutation XSS sanitizer bypass (CVE-2024-45801/CVE-2024-47875) fixed in 2.5.4"
private DP3   = "DOMPurify 3.0.5: mutation XSS sanitizer bypass (CVE-2024-45801/CVE-2024-47875) fixed in 3.1.3"

# {row, `<script src>` of an HTML page, expected evidence or nil for a refusal}
private PAGE_ROWS = [
  {"jQuery UI in the file name", "/js/jquery-ui-1.12.1.min.js", JQUI},
  {"jQuery UI on cdnjs", "/ajax/libs/jqueryui/1.12.1/jquery-ui.min.js", JQUI},
  {"jQuery UI on code.jquery.com", "https://code.jquery.com/ui/1.12.1/jquery-ui.js", JQUI},
  {"PDF.js on an npm CDN", "https://unpkg.com/pdfjs-dist@2.16.105/build/pdf.min.js", PDF},
  {"PDF.js on cdnjs", "https://cdnjs.cloudflare.com/ajax/libs/pdf.js/2.16.105/pdf.min.js", PDF},
  {"version in the file name", "https://code.jquery.com/jquery-1.12.4.min.js", JQ},
  {"version in a cdnjs path", "https://cdnjs.cloudflare.com/ajax/libs/jquery/3.4.1/jquery.min.js", JQ341},
  {"version after @ in an npm CDN path", "https://cdn.jsdelivr.net/npm/jquery@3.4.1/dist/jquery.min.js", JQ341},
  {"WordPress core ?ver=", "/wp-includes/js/jquery/jquery.js?ver=1.12.4", JQ},
  {"slim build", "/js/jquery-1.12.4.slim.min.js", JQ},
  {"relative URL in upper case", "/JS/JQUERY-1.12.4.MIN.JS", JQ},
  {"scheme-relative URL", "//ajax.googleapis.com/ajax/libs/jquery/1.12.4/jquery.min.js", JQ},
  {"AngularJS on cdnjs", "https://cdnjs.cloudflare.com/ajax/libs/angular.js/1.8.2/angular.min.js", NG},
  {"AngularJS on Google's CDN", "https://ajax.googleapis.com/ajax/libs/angularjs/1.8.2/angular.min.js", NG},
  {"Bootstrap 3 under twitter-bootstrap", "https://cdnjs.cloudflare.com/ajax/libs/twitter-bootstrap/3.3.7/js/bootstrap.min.js", BS3},
  {"Bootstrap 4 bundle", "https://cdn.jsdelivr.net/npm/bootstrap@4.1.3/dist/js/bootstrap.bundle.min.js", BS4},
  {"lodash on an npm CDN", "https://unpkg.com/lodash@4.17.15/lodash.min.js", LD},
  {"DOMPurify 2.x", "https://cdn.jsdelivr.net/npm/dompurify@2.0.12/dist/purify.min.js", DP},
  {"DOMPurify 2.4.0", "https://cdn.jsdelivr.net/npm/dompurify@2.4.0/dist/purify.min.js",
   "DOMPurify 2.4.0: mutation XSS sanitizer bypass (CVE-2024-45801/CVE-2024-47875) fixed in 2.5.4"},
  {"DOMPurify 3.0.5 on cdnjs", "https://cdnjs.cloudflare.com/ajax/libs/dompurify/3.0.5/purify.min.js", DP3},
  {"a dot between name and version", "/js/jquery.1.12.4.min.js", JQ},
  {"a Django content hash", "/static/js/jquery-1.12.4.min.55e7cbb9ba48.js", JQ},
  {"a Sprockets content hash", "/assets/jquery-1.12.4.min-0f3e8d5c7a9b1c2d3e4f5a6b7c8d9e0f1a2b3c4d5e6f7a8b9c0d1e2f3a4b5c6d.js", JQ},
  {"a content hash straight after the version", "/static/js/jquery-1.12.4.55e7cbb9ba48.js", JQ},
  {"a custom jQuery UI build", "/js/jquery-ui-1.12.1.custom.min.js", JQUI},
  {"jQuery UI on Microsoft's CDN", "https://ajax.aspnetcdn.com/ajax/jquery.ui/1.12.1/jquery-ui.min.js", JQUI},
  {"the folder of Bootstrap's release archive", "/lib/bootstrap-3.3.7-dist/js/bootstrap.min.js", BS3},
  {"AngularJS on its own host", "https://code.angularjs.org/1.8.2/angular.min.js", NG},
  {"a version folder of any other host", "https://cdn.example/1.8.2/angular.min.js", nil},
  {"a jQuery UI component's file", "/js/jquery.ui.1.8.24.min.js", nil},
  {"a patched build", "/js/jquery-1.12.4-wp.min.js", nil},
  {"a folder that only starts with -dist", "/lib/bootstrap-3.3.7-distro/js/bootstrap.min.js", nil},
  {"jQuery 3.5.0, the fixed version", "https://code.jquery.com/jquery-3.5.0.min.js", nil},
  {"jQuery 3.7.1", "https://code.jquery.com/jquery-3.7.1.min.js", nil},
  {"Bootstrap 3.4.1", "/ajax/libs/twitter-bootstrap/3.4.1/js/bootstrap.min.js", nil},
  {"Bootstrap 4.3.1", "/npm/bootstrap@4.3.1/dist/js/bootstrap.min.js", nil},
  {"Bootstrap 5.3.0", "/npm/bootstrap@5.3.0/dist/js/bootstrap.bundle.min.js", nil},
  {"lodash 4.17.21", "/npm/lodash@4.17.21/lodash.min.js", nil},
  {"DOMPurify 2.5.4", "/npm/dompurify@2.5.4/dist/purify.min.js", nil},
  {"DOMPurify 3.1.3", "/npm/dompurify@3.1.3/dist/purify.min.js", nil},
  {"DOMPurify 3.2.0 (the config-dependent 3.2.4 fix is not listed)", "/npm/dompurify@3.2.0/dist/purify.min.js", nil},
  {"Handlebars, not listed", "/js/handlebars-v4.0.5.js", nil},
  {"moment, not listed", "/ajax/libs/moment.js/2.29.1/moment.min.js", nil},
  {"jquery.ui", "/js/jquery.ui.1.8.24.min.js", nil},
  {"jquery.mobile", "/js/jquery.mobile-1.4.5.min.js", nil},
  {"a plugin named with the dot form", "/js/jquery.1.2.3.plugin.js", nil},
  {"a fourth version part", "/js/jquery-1.12.4.1.min.js", nil},
  {"WordPress's 1.12.4-wp backport", "/wp-includes/js/jquery/jquery.js?ver=1.12.4-wp", nil},
  {"pre-release of the fixed version", "/js/jquery-3.5.0-rc1.min.js", nil},
  {"a build-metadata suffix", "/npm/jquery@1.12.4+patched/dist/jquery.min.js", nil},
  {"jQuery UI 1.13.2", "/js/jquery-ui-1.13.2.min.js", nil},
  {"a package that is only called ui", "/npm/ui@1.0.0", nil},
  {"PDF.js 4.2.67", "/npm/pdfjs-dist@4.2.67/build/pdf.min.mjs", nil},
  {"jquery-migrate", "https://code.jquery.com/jquery-migrate-1.4.1.min.js", nil},
  {"jquery.validate", "/ajax/libs/jquery-validate/1.19.1/jquery.validate.min.js", nil},
  {"moment-timezone", "https://cdn.jsdelivr.net/npm/moment-timezone@0.5.31/builds/moment-timezone-with-data.min.js", nil},
  {"a lodash per-method package", "https://cdn.jsdelivr.net/npm/lodash.merge@4.6.2/index.js", nil},
  {"angular-route beside AngularJS", "/ajax/libs/angular.js/1.8.2/angular-route.min.js", nil},
  {"Angular 2+ core", "https://unpkg.com/@angular/core@12.0.0/bundles/core.umd.js", nil},
  {"library name inside a longer name", "/js/myjquery-1.2.3.js", nil},
  {"a plugin named after the library", "/js/jquery-1.2.3-plugin.js", nil},
  {"an unrelated number in the path", "/static/1.2.3/jquery.min.js", nil},
  {"an app version in the path", "/assets/v2.1/jquery.min.js", nil},
  {"a ?v= cache-buster", "/js/jquery.min.js?v=1.2", nil},
  {"?ver= under wp-content, WordPress's own version", "/wp-content/plugins/x/js/lodash.min.js?ver=4.9.8", nil},
  {"?ver= outside WordPress, an app release", "/assets/js/jquery.min.js?ver=2.0", nil},
  {"lodash core build", "/npm/lodash@4.17.15/lodash.core.min.js", nil},
  {"no version anywhere", "/js/jquery.min.js", nil},
  {"a major version only", "/ajax/libs/jquery/1/jquery.min.js", nil},
]

# {row, JavaScript response URL, its body, expected evidence or nil}
private SCRIPT_ROWS = [
  {"own URL", "/js/jquery-1.12.4.min.js", "!function(e,t){}", JQ},
  {"minified jQuery banner", "/static/vendor.js", "/*! jQuery v1.12.4 | (c) jQuery Foundation | jquery.org/license */\n!function(){}", JQ},
  {"jQuery dev banner", "/static/vendor.js", "/*!\n * jQuery JavaScript Library v3.4.1\n * https://jquery.com/\n */\n(function(){})", JQ341},
  {"banner after a BOM and CRLF", "/static/vendor.js", "﻿/*!\r\n * jQuery JavaScript Library v1.12.4\r\n */", JQ},
  {"AngularJS minified banner", "/static/a.js", "/*\n AngularJS v1.8.2\n (c) 2010-2020 Google LLC. http://angularjs.org\n License: MIT\n*/\n(function(){})", NG},
  {"AngularJS @license banner", "/static/a.js", "/**\n * @license AngularJS v1.8.2\n * (c) 2010-2020 Google LLC.\n */", NG},
  {"Bootstrap banner", "/static/b.js", "/*!\n * Bootstrap v3.3.7 (http://getbootstrap.com)\n * Copyright 2011-2016 Twitter, Inc.\n */", BS3},
  {"lodash 3 banner", "/static/l.js", "/**\n * @license\n * lodash 3.10.1 (Custom Build) <https://lodash.com/>\n */",
   "lodash 3.10.1: prototype pollution (CVE-2020-8203) and template command injection (CVE-2021-23337) fixed by 4.17.21"},
  {"jQuery 1.7/1.8 minified banner", "/js/jquery.min.js", "/*! jQuery v1.8.3 jquery.com | jquery.org/license */\n(function(e,t){})(window);",
   "jQuery 1.8.3: XSS in htmlPrefilter (CVE-2020-11022) fixed in 3.5.0"},
  {"slim banner listing excluded modules", "/js/jquery.slim.min.js",
   "/*! jQuery v3.4.1 -ajax,-ajax/jsonp,-ajax/load,-effects,-effects/Tween,-effects/animatedSelector | (c) JS Foundation and other contributors | jquery.org/license */\n!function(e,t){}", JQ341},
  {"a plugin header naming a jQuery requirement", "/js/plugin.js", "/*!\n * jQuery v1.7.0 (or newer) is required\n */", nil},
  {"a Handlebars runtime banner, not listed", "/js/handlebars.runtime.min.js", "/**!\n\n @license\n handlebars v4.7.6\n\nCopyright (C) 2011-2019 by Yehuda Katz\n*/\n!function(a,b){}", nil},
  {"a moment banner, not listed", "/static/m.js", "//! moment.js\n//! version : 2.29.1\n//! authors : Tim Wood\n", nil},
  {"DOMPurify banner", "/static/p.js", "/*! @license DOMPurify 2.0.12 | (c) Cure53 and other contributors | Released under the Apache license 2.0 */", DP},
  {"lodash 4 banner naming Underscore's version", "/static/l.js", "/** @license Lodash lodash.com/license | Underscore.js 1.8.3 underscorejs.org/LICENSE */", nil},
  {"Bootstrap datepicker banner", "/static/d.js", "/*!\n * Datepicker for Bootstrap v1.9.0 (https://github.com/uxsolutions/bootstrap-datepicker)\n */", nil},
  {"jQuery UI banner", "/static/u.js", "/*! jQuery UI - v1.12.1 - 2016-09-14\n* http://jqueryui.com */", JQUI},
  {"jQuery Migrate banner", "/static/u.js", "/*! jQuery Migrate v1.4.1 | (c) jQuery Foundation and other contributors | jquery.org/license */", nil},
  {"Angular 2+ banner", "/static/core.js", "/**\n * @license Angular v12.0.0\n * (c) 2010-2021 Google LLC. https://angular.io/\n */", nil},
  {"a comment mentioning an old version", "/static/app.js", "// jQuery v1.12.4 was replaced by 3.6.0 here\nvar x = 1;", nil},
  {"a banner past the leading comment", "/static/app.js", "var x = 1;\n/*! jQuery v1.12.4 | (c) jQuery Foundation */", nil},
  {"a pre-release banner", "/static/app.js", "/*! jQuery v3.5.0-rc1 | (c) JS Foundation */", nil},
  {"a fixed banner", "/static/app.js", "/*! jQuery v3.6.0 | (c) OpenJS Foundation and other contributors | jquery.org/license */", nil},
]

describe Gori::Probe::Passive::VulnerableJsLibrary do
  PAGE_ROWS.each do |(row, src, expected)|
    it(expected ? "fires on a page: #{row}" : "refuses on a page: #{row}") do
      with_store do |store|
        page_hits(store, tag(src)).should eq(expected ? [expected] : [] of String?)
      end
    end
  end

  SCRIPT_ROWS.each do |(row, target, body, expected)|
    it(expected ? "fires on a script: #{row}" : "refuses on a script: #{row}") do
      with_store do |store|
        script_hits(store, target, body).should eq(expected ? [expected] : [] of String?)
      end
    end
  end

  it "reads a script WP Rocket deferred, but no other data- attribute" do
    with_store do |store|
      page_hits(store, %(<script type="rocketlazyloadscript" data-rocket-src="/wp-includes/js/jquery/jquery.js?ver=1.12.4"></script>))
        .should eq([JQ])
      page_hits(store, %(<script data-src="/js/jquery-1.12.4.min.js"></script>)).should be_empty
    end
  end

  it "reads single-quoted and unquoted src attributes" do
    with_store do |store|
      page_hits(store, %(<script type='text/javascript' src='/js/jquery-1.12.4.min.js'></script>)).should eq([JQ])
      page_hits(store, %(<SCRIPT defer src=/js/jquery-1.12.4.min.js></SCRIPT>)).should eq([JQ])
    end
  end

  it "reports each library and version once per page" do
    with_store do |store|
      html = tag("/js/jquery-1.12.4.min.js") + tag("https://code.jquery.com/jquery-1.12.4.min.js") +
             tag("/ajax/libs/twitter-bootstrap/3.3.7/js/bootstrap.min.js")
      page_hits(store, html).should eq([JQ, BS3])
    end
  end

  it "reads a script tag past the 64 KiB body prefix" do
    with_store do |store|
      page_hits(store, "<html><body>" + "<p>filler text</p>\n" * 5000 + tag("/js/jquery-1.12.4.min.js")).should eq([JQ])
    end
  end

  it "refuses a script tag inside an HTML comment" do
    with_store do |store|
      page_hits(store, %(<!-- <script src="/js/jquery-1.12.4.min.js"></script> -->)).should be_empty
      page_hits(store, %(<!-- old --><script src="/js/jquery-1.12.4.min.js"></script>)).should eq([JQ])
    end
  end

  it "refuses a version that is only page text" do
    with_store do |store|
      page_hits(store, "<p>Upgraded from jQuery v1.12.4 to 3.5.1.</p>").should be_empty
      page_hits(store, %(<pre>&lt;script src="/js/jquery-1.12.4.min.js"&gt;&lt;/script&gt;</pre>)).should be_empty
    end
  end

  it "refuses a stylesheet and a CSS banner" do
    with_store do |store|
      page_hits(store, %(<link rel="stylesheet" href="/ajax/libs/twitter-bootstrap/3.3.7/css/bootstrap.min.css">)).should be_empty
      script_hits(store, "/css/bootstrap.min.css", "/*!\n * Bootstrap v3.3.7 (http://getbootstrap.com)\n */", ct: "text/css").should be_empty
    end
  end

  it "reads a script response only when the site fetched it for itself" do
    with_store do |store|
      own = "/js/jquery-1.12.4.min.js"
      script_hits(store, own, "x", fetch: "Sec-Fetch-Site: same-site\r\n").should eq([JQ])
      script_hits(store, own, "x", fetch: "Referer: https://acme.test/app\r\n").should eq([JQ])
      script_hits(store, own, "x", fetch: "Referer: https://ACME.test./app\r\n").should eq([JQ])
      script_hits(store, own, "x", fetch: "Sec-Fetch-Site: cross-site\r\nReferer: https://acme.test/\r\n").should be_empty
      script_hits(store, own, "x", fetch: "Referer: https://shop.example/\r\n").should be_empty
      script_hits(store, own, "x", fetch: "Referer: not a url \xff\r\n").should be_empty
      script_hits(store, own, "x", fetch: "").should be_empty
    end
  end

  it "refuses a script that did not load" do
    with_store do |store|
      script_hits(store, "/js/jquery-1.12.4.min.js", "not found", status: 404).should be_empty
    end
  end

  it "never raises on hostile markup and URLs" do
    with_store do |store|
      bad = String.new(Bytes[0x2f, 0x6a, 0x71, 0x75, 0x65, 0x72, 0x79, 0x2d, 0x31, 0x2e, 0xff, 0x2e, 0x6a, 0x73])
      pages = [
        %(<script src="#{bad}"></script>),
        %(<script src="/js/#{"a" * 100_000}/jquery-1.12.4.min.js"></script>),
        "<script src=" * 20_000,
        tag("/js/jquery-1.12.4.min.js") * 300,
        tag("/ajax/libs/jquery/99999.99999.99999/jquery.min.js"),
      ]
      found = pages.map do |html|
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n", body: html)
        probe_check(Gori::Probe::Passive::VulnerableJsLibrary.new, detail).map(&.evidence)
      end
      found.should eq([[] of String?, [JQ], [] of String?, [JQ], [] of String?])
      js = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: application/javascript\r\n\r\n",
        target: bad, content_type: "application/javascript", body: "/*! jQuery v1.\xff */",
        req_headers: "Sec-Fetch-Site: same-origin\r\n")
      probe_check(Gori::Probe::Passive::VulnerableJsLibrary.new, js).should be_empty
    end
  end

  it "runs from the passive scan" do
    with_store do |store|
      probe_codes_of(probe_analyze_html(store, tag("/js/jquery-1.12.4.min.js"))).should contain("vulnerable_js_library")
    end
  end

  it "reads a package CDN URL that names no file" do
    with_store do |store|
      codes = ->(src : String) { probe_codes_of(probe_analyze_html(store, %(<script src="#{src}"></script>))) }
      codes.call("https://cdn.jsdelivr.net/npm/jquery@3.4.1").should contain("vulnerable_js_library")
      codes.call("https://unpkg.com/lodash@4.17.15").should contain("vulnerable_js_library")
      codes.call("https://cdn.jsdelivr.net/npm/jquery@3.7.1").should_not contain("vulnerable_js_library")
      codes.call("https://cdn.jsdelivr.net/npm/jquery-ui@1.12.1").should contain("vulnerable_js_library")
    end
  end

  it "reads /ui/<version>/ as jQuery UI's only on its own CDN" do
    with_store do |store|
      page_hits(store, tag("https://code.jquery.com/ui/1.12.1/jquery-ui.min.js")).should eq([JQUI])
      page_hits(store, tag("/ui/1.0.3/jquery-ui.min.js")).should be_empty
    end
  end

  it "names each build once, and a bounded number of them per page" do
    with_store do |store|
      page_hits(store, tag("/js/jquery-1.12.4.min.js") * 3).should eq([JQ])
      html = String.build { |io| 2_000.times { |i| io << tag("/js/jquery-1.#{i}.0.min.js") } }
      page_hits(store, html).size.should eq(32)
    end
  end

  it "takes a range on a package CDN for the newest version in it" do
    with_store do |store|
      page_hits(store, tag("https://cdn.jsdelivr.net/npm/bootstrap@4.3/dist/js/bootstrap.min.js")).should be_empty
      page_hits(store, tag("https://unpkg.com/lodash@4.17/lodash.min.js")).should be_empty
      page_hits(store, tag("https://cdn.jsdelivr.net/npm/bootstrap@4.2/dist/js/bootstrap.min.js")).size.should eq(1)
      page_hits(store, tag("/ajax/libs/twitter-bootstrap/4.3/js/bootstrap.min.js")).size.should eq(1)
    end
  end

  it "knows Swagger UI by its URL, from the version whose pages take a script from theirs" do
    with_store do |store|
      hit = "Swagger UI 3.25.0: DOM XSS through the page's url and configUrl parameters fixed in 3.38.0"
      page_hits(store, tag("https://unpkg.com/swagger-ui-dist@3.25.0/swagger-ui-bundle.js")).should eq([hit])
      page_hits(store, tag("https://unpkg.com/swagger-ui-dist@3.38.0/swagger-ui-bundle.js")).should be_empty
      page_hits(store, tag("https://unpkg.com/swagger-ui-dist@5/swagger-ui-bundle.js")).should be_empty
    end
  end

  it "reads the version a library keeps in its own code, when a bundler dropped the rest" do
    with_store do |store|
      {
        %q(!function(){var f="3.4.1",E=function(e,t){return new E.fn.init(e,t)};E.fn=E.prototype={jquery:f,constructor:E,length:0}}()) => JQ341,
        %q(a.fn=a.prototype={jquery:"1.12.4",constructor:a,length:0})                                                                  => JQ,
        %q(function t(){}return t.version="2.0.12",t.removed=[],t)                                                                     => DP,
        %q(send("GetDocRequest",{docId:n._docId,apiVersion:"2.16.105",data:r}))                                                        => PDF,
        %q(define(["x"],function(f){var f="3.4.1",E=1;E.fn=E.prototype={jquery:f,constructor:E,length:0}}))                            => JQ341,
        # Another `t` than the one the version comes in.
        %q(var t="1.8.0";n(t);!function(e,t){E.fn=E.prototype={jquery:t,constructor:E,length:0}}(w,v)) => nil,
        %q(var f="3.7.1";E.fn=E.prototype={jquery:f,constructor:E,})                                   => nil,
        %q(save({docId,apiVersion:"2.0"}))                                                             => nil,
        %q(getDocument({docId:n,apiVersion:"4.2.67",data:r}))                                          => nil,
        %q(var app={version:"1.12.4",jquery:!0,removed:[]})                                            => nil,
      }.each { |body, hit| {body, script_hits(store, "/static/app.3f2a.js", body)}.should eq({body, hit ? [hit] : [] of String?}) }
      far = "x();" * 60_000 + %q(a.fn=a.prototype={jquery:"1.12.4",constructor:a,length:0})
      script_hits(store, "/static/app.3f2a.js", far).should eq([JQ])
    end
  end

  it "reads lodash, AngularJS and Bootstrap out of a bundle" do
    with_store do |store|
      {
        %q(Zn.VERSION="4.17.20",lt(["bind","bindKey","curry"],function(n){}))               => "lodash 4.17.20",
        %q(var Fc={full:"1.5.8",major:1,minor:5,dot:8,codeName:"arbitrary-fallbacks"};)     => "AngularJS 1.5.8",
        %q(var c=function(b){this.x=b};c.VERSION="3.3.7",c.TRANSITION_DURATION=150,c.p={};) => "Bootstrap 3.3.7",
      }.each do |code, name|
        found = script_hits(store, "/js/app.3f2a.js", code)
        found.size.should eq(1), code
        found[0].not_nil!.should start_with(name)
      end
      script_hits(store, "/js/app.js", %q(Zn.VERSION="4.17.21",lt(["bind","bindKey","curry"],f))).should be_empty
      script_hits(store, "/js/app.js", %q(c.VERSION="3.3.7",c.DURATION=150;)).should be_empty
    end
  end

  it "reads a library's own source, and the backtick strings of a newer minifier" do
    with_store do |store|
      {
        "var a = 1;\nvar\n\tversion = \"3.4.1\",\n\n\tjQuery = function( s, c ) {};\n\njQuery.fn = jQuery.prototype = {\n\n" \
        "\t// The current version of jQuery being used\n\tjquery: version,\n\n\tconstructor: jQuery," => "jQuery 3.4.1",
        "jQuery.fn = jQuery.prototype = {\n\t// The version\n\tjquery: \"1.8.3\",\n\n\t// The default length is 0\n\tlength: 0,"                        => "jQuery 1.8.3",
        "  /** The semantic version number. */\n  var VERSION = '4.17.15';\n\n  /** The size to enable large arrays. */\n  var LARGE_ARRAY_SIZE = 200;" => "lodash 4.17.15",
        "ce.fn=ce.prototype={jquery:`3.4.1`,constructor:ce,length:0,"                                                                                   => "jQuery 3.4.1",
        "var f=`3.4.1`;E.fn=E.prototype={jquery:f,constructor:E,length:0}"                                                                              => "jQuery 3.4.1",
        "var Fc={full:`1.5.8`,major:1,minor:5,dot:8,codeName:`arbitrary`};"                                                                             => "AngularJS 1.5.8",
      }.each do |code, name|
        found = script_hits(store, "/js/app.3f2a.js", code)
        found.size.should eq(1), code
        found[0].not_nil!.should start_with(name)
      end
      ["var VERSION = '4.17.15';\nvar MAX = 200;", "jquery: version,\nconstructor: jQuery,"].each do |code|
        script_hits(store, "/js/app.js", code).should be_empty, code
      end
    end
  end

  it "reads the version of a jQuery UI widget that WordPress serves" do
    with_store do |store|
      page_hits(store, tag("/wp-includes/js/jquery/ui/datepicker.min.js?ver=1.12.1") + tag("/wp-includes/js/jquery/ui/core.min.js?ver=1.12.1"))
        .map(&.not_nil!.partition(':')[0]).should eq(["jQuery UI 1.12.1"])
      page_hits(store, tag("/wp-includes/js/jquery/ui/core.min.js?ver=1.13.3")).should be_empty
      page_hits(store, tag("/wp-content/plugins/x/jquery/ui/core.min.js?ver=1.12.1")).should be_empty
    end
  end

  it "does not take a plugin in the shape of Bootstrap's for Bootstrap" do
    with_store do |store|
      script_hits(store, "/js/app.js", %q(O.VERSION="1.2.0",O.TRANSITION_DURATION=150,O.p={};)).should be_empty
    end
  end

  it "reads the version of jQuery UI and lodash inside a bundle" do
    with_store do |store|
      name = ->(code : String) { script_hits(store, "/js/app.js", code).map(&.not_nil!.partition(':')[0]) }
      name.call(%q(t.ui=t.ui||{};var i=t.ui.version="1.12.1",s=0;t.widget("ui.menu",{}))).should eq(["jQuery UI 1.12.1"])
      name.call(%q(app.ui=app.ui||{};app.ui.version="1.4.2";)).should be_empty # another kit's
      name.call(%q(app.ui=app.ui||{};app.ui.version="1.4.2";) + " " * 30_000 + %q(t.ui.version="1.13.3";t.widget("ui.dialog",{}))).should be_empty
      # The factory of the widgets alone, as a file upload ships it, has none of them.
      name.call(%q(t.ui=t.ui||{},t.ui.version="1.12.1";t.widget=function(i,e,s){return e},t.Widget=function(){};)).should be_empty
      name.call(%q(a.ui=a.ui||{};a.ui.version||a.extend(a.ui,{version:"1.8.16",keyCode:{ALT:18}});)).should eq(["jQuery UI 1.8.16"])
      name.call(%q(X.VERSION="4.17.20",r("bind bindKey curry".split(" "),f);)).should eq(["lodash 4.17.20"])
      name.call(%q(t.ui=t.ui||{};var i=t.ui.version="1.13.3";)).should be_empty
      name.call(%q(app.ui.version="1.2.0";)).should be_empty
    end
  end
end
