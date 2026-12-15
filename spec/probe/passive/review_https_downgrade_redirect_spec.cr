require "../../spec_helper"
require "../../support/probe_harness"

# Adversarial review of `HttpsDowngradeRedirect` at 232d4421e. The two examples marked FP/FN
# FAIL on that commit; the guard passes and marks the edge a fix must keep.

private def review_redirect(store, sts : String?, location : String, *, host = "acme.test",
                            req_headers = "") : Array(String?)
  head = String.build do |io|
    io << "HTTP/1.1 301 Moved Permanently\r\n"
    io << "Strict-Transport-Security: " << sts << "\r\n" if sts
    io << "Location: " << location << "\r\nContent-Length: 0\r\n\r\n"
  end
  probe_check(Gori::Probe::Passive::HttpsDowngradeRedirect.new,
    probe_capture_flow(store, head, status: 301, host: host, content_type: nil, req_headers: req_headers)).map(&.evidence)
end

describe "Gori::Probe::Passive::HttpsDowngradeRedirect (review)" do
  # The class comment calls an `includeSubDomains` target a FP "one flow cannot show". This
  # flow shows it: RFC 6797 §8.1 has the browser note the policy of this very response before
  # it follows the redirect, and §8.2 then covers every subdomain of the request host.
  it "FP: refuses an apex-to-www redirect that the response's own includeSubDomains upgrades" do
    with_store do |store|
      review_redirect(store, "max-age=63072000; includeSubDomains; preload", "http://www.acme.test/").should be_empty
      review_redirect(store, "max-age=63072000; includeSubDomains", "http://a.b.acme.test/x").should be_empty
    end
  end

  it "guard: still fires when the subdomain is not covered" do
    with_store do |store|
      review_redirect(store, "max-age=63072000", "http://www.acme.test/").should eq(["to www.acme.test"])
      review_redirect(store, "max-age=63072000; includeSubDomains", "http://evilacme.test/").should eq(["to evilacme.test"])
      review_redirect(store, "max-age=63072000; includeSubDomains", "http://acme.test/", host: "www.acme.test").should eq(["to acme.test"])
    end
  end

  # OkHttp follows https-to-http redirects by default (`followSslRedirects`) and keeps no HSTS
  # state, so the header that excuses a browser excuses nothing here.
  it "FN: fires on a same-host downgrade sent to a mobile API client, whatever HSTS says" do
    with_store do |store|
      review_redirect(store, "max-age=31536000", "http://acme.test/v1/users/", req_headers: "User-Agent: okhttp/4.12.0\r\n")
        .should eq(["same host"])
    end
  end
end
