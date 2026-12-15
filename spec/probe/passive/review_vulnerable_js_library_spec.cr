require "../../spec_helper"
require "../../support/probe_harness"

# Adversarial review of `VulnerableJsLibrary` at 232d4421e. Every example here FAILS on that
# commit. Version boundaries and banner texts are from memory (no network during the review);
# the report says how sure each one is.

private def review_page(store, src : String) : Array(String?)
  html = %(<html><head><script src="#{src}"></script></head><body>hi</body></html>)
  detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n", body: html)
  probe_check(Gori::Probe::Passive::VulnerableJsLibrary.new, detail).map(&.evidence)
end

private def review_script(store, target : String, body : String) : Array(String?)
  ct = "application/javascript"
  detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: #{ct}\r\n\r\n",
    target: target, content_type: ct, body: body, req_headers: "Sec-Fetch-Site: same-origin\r\n")
  probe_check(Gori::Probe::Passive::VulnerableJsLibrary.new, detail).map(&.evidence)
end

private def names(evidence : Array(String?)) : Array(String)
  evidence.compact.map { |e| e.split(':', 2)[0] }
end

describe "Gori::Probe::Passive::VulnerableJsLibrary (review)" do
  # CVE-2024-47875 (nesting-based mXSS) is fixed in 2.5.0 and 3.1.3, CVE-2024-45801 in 2.5.4 and
  # 3.1.3, CVE-2025-26791 in 3.2.4. The table stops at 2.0.17 (CVE-2020-26870).
  it "FN: fires on DOMPurify 2.x and 3.x releases with later sanitizer bypasses" do
    with_store do |store|
      names(review_page(store, "https://cdn.jsdelivr.net/npm/dompurify@2.4.0/dist/purify.min.js")).should eq(["DOMPurify 2.4.0"])
      names(review_page(store, "https://cdnjs.cloudflare.com/ajax/libs/dompurify/3.0.5/purify.min.js")).should eq(["DOMPurify 3.0.5"])
    end
  end

  it "FN: fires on the minified banner jQuery 1.7 and 1.8 ship" do
    with_store do |store|
      body = "/*! jQuery v1.8.3 jquery.com | jquery.org/license */\n(function(e,t){})(window);"
      names(review_script(store, "/js/jquery.min.js", body)).should eq(["jQuery 1.8.3"])
    end
  end

  it "FN: fires on the banner of a jQuery slim build, which lists the excluded modules" do
    with_store do |store|
      body = "/*! jQuery v3.4.1 -ajax,-ajax/jsonp,-ajax/load,-ajax/parseXML,-ajax/script,-ajax/var/location," \
             "-ajax/var/nonce,-ajax/var/rquery,-ajax/xhr,-manipulation/_evalUrl,-event/ajax,-effects," \
             "-effects/Tween,-effects/animatedSelector | (c) JS Foundation and other contributors | jquery.org/license */\n!function(e,t){}"
      names(review_script(store, "/js/jquery.slim.min.js", body)).should eq(["jQuery 3.4.1"])
    end
  end

  it "FN: fires on a content-hashed file name (Django ManifestStaticFilesStorage, Sprockets)" do
    with_store do |store|
      names(review_page(store, "/static/js/jquery-3.4.1.min.55e7cbb9ba48.js")).should eq(["jQuery 3.4.1"])
      names(review_page(store, "/assets/jquery-3.4.1.min-0f3e8d5c7a9b1c2d3e4f5a6b7c8d9e0f1a2b3c4d5e6f7a8b9c0d1e2f3a4b5c6d.js")).should eq(["jQuery 3.4.1"])
    end
  end

  it "FN: fires on a dot between the name and the version (jquery.1.12.4.min.js)" do
    with_store do |store|
      names(review_page(store, "/js/jquery.1.12.4.min.js")).should eq(["jQuery 1.12.4"])
    end
  end

  # WordPress 5.2-5.5 serve `1.12.4-wp`: 1.12.4 plus the 3.4.0 `jQuery.extend` fix
  # (CVE-2019-11358). The htmlPrefilter fix (CVE-2020-11022) is not in it.
  it "FN: fires on WordPress's 1.12.4-wp, which backports another fix than the one reported" do
    with_store do |store|
      review_page(store, "/wp-includes/js/jquery/jquery.js?ver=1.12.4-wp").size.should eq(1)
    end
  end

  it "FN: fires on a script WP Rocket has deferred (data-rocket-src)" do
    with_store do |store|
      html = %(<script type="rocketlazyloadscript" data-rocket-src="/wp-includes/js/jquery/jquery.js?ver=1.12.4"></script>)
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n", body: html)
      names(probe_check(Gori::Probe::Passive::VulnerableJsLibrary.new, detail).map(&.evidence)).should eq(["jQuery 1.12.4"])
    end
  end

  # The class comment refuses `handlebars.runtime.js` (no compiler, so no CVE-2021-23369), but
  # only the URL reader checks the file name; the runtime build carries the same banner.
  it "FP: refuses the banner of handlebars.runtime.js, a build without the compiler" do
    with_store do |store|
      body = "/**!\n\n @license\n handlebars v4.7.6\n\nCopyright (C) 2011-2019 by Yehuda Katz\n*/\n!function(a,b){}"
      review_script(store, "/js/handlebars.runtime.min.js", body).should be_empty
    end
  end
end
