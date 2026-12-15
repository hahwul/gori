require "../../spec_helper"
require "../../support/probe_harness"

private def downgrades(store, locations : Array(String), *, status = 302, scheme = "https")
  head = String.build do |io|
    io << "HTTP/1.1 " << status << " Redirect\r\n"
    locations.each { |l| io << "Location: " << l << "\r\n" }
    io << "Content-Length: 0\r\n\r\n"
  end
  probe_check(Gori::Probe::Passive::HttpsDowngradeRedirect.new,
    probe_capture_flow(store, head, status: status, scheme: scheme, content_type: nil))
end

# {row, Location headers, status, request scheme, expected evidence or nil for a refusal}
private ROWS = [
  {"301 to the same host", ["http://acme.test/"], 301, "https", "same host"},
  {"302 to the same host", ["http://acme.test/login"], 302, "https", "same host"},
  {"303 to the same host", ["http://acme.test/done"], 303, "https", "same host"},
  {"307 to the same host", ["http://acme.test/api"], 307, "https", "same host"},
  {"308 to the same host", ["http://acme.test/api"], 308, "https", "same host"},
  {"another host, path and query kept out", ["http://cdn.example.net/x?token=s3cr3t"], 302, "https", "to cdn.example.net"},
  {"scheme and host in mixed case", ["HtTp://ACME.test/"], 302, "https", "same host"},
  {"upper-case scheme to another host", ["HTTP://Other.Example/"], 301, "https", "to other.example"},
  {"same host on another port", ["http://acme.test:8080/"], 302, "https", "same host"},
  {"trailing-dot host", ["http://acme.test./"], 302, "https", "same host"},
  {"userinfo before the host", ["http://user:pw@evil.test/"], 302, "https", "to evil.test"},
  {"one slash, as a browser reads it from https", ["http:/evil.test/x"], 302, "https", "to evil.test"},
  {"backslashes, as a browser reads them from https", ["http:\\\\evil.test\\x"], 302, "https", "to evil.test"},
  {"the same Location twice", ["http://acme.test/", "http://acme.test/"], 302, "https", "same host"},
  {"relative Location", ["/login"], 302, "https", nil},
  {"scheme-relative Location", ["//acme.test/login"], 302, "https", nil},
  {"https Location carrying http:// in its query", ["https://acme.test/go?next=http://evil.test/"], 302, "https", nil},
  {"relative Location carrying http:// in its query", ["/go?u=http://evil.test/"], 302, "https", nil},
  {"https Location", ["https://acme.test/"], 301, "https", nil},
  {"request already over http", ["http://acme.test/"], 302, "http", nil},
  {"200 carrying a Location", ["http://acme.test/"], 200, "https", nil},
  {"201 carrying a Location", ["http://acme.test/item/1"], 201, "https", nil},
  {"304 carrying a Location", ["http://acme.test/"], 304, "https", nil},
  {"300 Multiple Choices", ["http://acme.test/"], 300, "https", nil},
  {"two different Location headers", ["http://acme.test/", "https://acme.test/"], 302, "https", nil},
  {"loopback IPv4 (an RFC 8252 OAuth callback)", ["http://127.0.0.1:8765/callback?code=abc"], 302, "https", nil},
  {"localhost", ["http://localhost:3000/cb"], 302, "https", nil},
  {"loopback IPv6", ["http://[::1]:9000/cb"], 302, "https", nil},
  {"a scheme with no host", ["http:///"], 302, "https", nil},
  {"ftp Location", ["ftp://acme.test/"], 302, "https", nil},
  {"https scheme in mixed case", ["HtTpS://acme.test/"], 302, "https", nil},
]

describe Gori::Probe::Passive::HttpsDowngradeRedirect do
  ROWS.each do |(row, locations, status, scheme, expected)|
    it(expected ? "fires: #{row}" : "refuses: #{row}") do
      with_store do |store|
        dets = downgrades(store, locations, status: status, scheme: scheme)
        if expected
          dets.size.should eq(1)
          dets[0].evidence.should eq(expected)
          dets[0].severity.should eq(Gori::Store::Severity::Low)
          dets[0].category.should eq(Gori::Probe::Category::HEADERS)
        else
          dets.should be_empty
        end
      end
    end
  end

  it "never raises on hostile Location bytes" do
    with_store do |store|
      bad = String.new(Bytes[0x68, 0x74, 0x74, 0x70, 0x3a, 0x2f, 0x2f, 0xff, 0xfe, 0x2e, 0x74, 0x2f])
      ["http://" + "a" * 200_000 + "/", bad, "http://[", "http://@", "http://[::1", "http:" + "/" * 50_000].each do |loc|
        detail = probe_capture_flow(store, "HTTP/1.1 302 Found\r\nLocation: #{loc}\r\n\r\n", status: 302, content_type: nil)
        acc = probe_check(Gori::Probe::Passive::HttpsDowngradeRedirect.new, detail)
        acc.each { |d| d.evidence.not_nil!.valid_encoding?.should be_true }
        acc.each(&.evidence.not_nil!.size.should(be <= 67))
      end
    end
  end

  it "refuses a same-host downgrade the response's own HSTS upgrades, and only that" do
    with_store do |store|
      hsts = ->(sts : String, location : String, host : String) do
        head = "HTTP/1.1 301 Moved\r\nStrict-Transport-Security: #{sts}\r\nLocation: #{location}\r\n\r\n"
        probe_check(Gori::Probe::Passive::HttpsDowngradeRedirect.new,
          probe_capture_flow(store, head, status: 301, host: host, content_type: nil)).map(&.evidence)
      end
      hsts.call("max-age=31536000", "http://acme.test/", "acme.test").should be_empty
      hsts.call("max-age=31536000; includeSubDomains", "http://acme.test/x", "acme.test").should be_empty
      hsts.call("max-age=0", "http://acme.test/", "acme.test").should eq(["same host"])
      hsts.call("max-age=junk", "http://acme.test/", "acme.test").should eq(["same host"])
      hsts.call("max-age=31536000", "http://other.test/", "acme.test").should eq(["to other.test"])
      hsts.call("max-age=31536000", "http://10.0.0.5/", "10.0.0.5").should eq(["same host"])
    end
  end

  it "runs from the passive scan" do
    with_store do |store|
      probe_codes_of(probe_analyze(store, resp_head: "HTTP/1.1 302 Found\r\nLocation: http://acme.test/\r\n\r\n",
        status: 302, content_type: nil)).should contain("https_downgrade_redirect")
    end
  end
end
