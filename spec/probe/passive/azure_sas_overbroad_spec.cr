require "../../spec_helper"
require "../../support/probe_harness"

private SIG = "sig=#{PROBE_KEY_TAIL}9zAbCdE%3D"

private def sas(store, body : String, *, target = "/", ct = "text/html", status = 200) : Array({Gori::Store::Severity, String?})
  detail = probe_capture_flow(store, "HTTP/1.1 #{status} OK\r\nContent-Type: #{ct}\r\n\r\n", status: status, content_type: ct, body: body, target: target)
  probe_check(Gori::Probe::Passive::AzureSasOverbroad.new, detail).map { |d| {d.severity, d.evidence} }
end

private def url(fields : String) : String
  "https://acme.blob.core.windows.net/files?#{fields}&#{SIG}"
end

describe Gori::Probe::Passive::AzureSasOverbroad do
  it "flags a container token that can write, delete and list" do
    with_store do |store|
      sas(store, %(<script>var u="#{url("sv=2022-11-02&sr=c&sp=racwdl&se=2049-12-31T00:00:00Z")}"</script>))
        .should eq([{Gori::Store::Severity::High, "container token: read+add+create+write+delete+list until 2049-12-31"}])
      sas(store, %({"u":"#{url("sv=2022-11-02&ss=b&srt=sco&sp=rw").gsub("&", "\\u0026")}"}), ct: "application/json")
        .should eq([{Gori::Store::Severity::High, "account token: read+write"}])
    end
  end

  it "is Medium for list or write alone, in any field order and with escaped ampersands" do
    with_store do |store|
      sas(store, %(<a href="#{url("sp=rl&sr=c&sv=2022-11-02").gsub("&", "&amp;")}">x</a>))
        .should eq([{Gori::Store::Severity::Medium, "container token: read+list"}])
      sas(store, %("https://a.file.core.windows.net/s/d?#{SIG}&sv=2022-11-02&sr=d&sdd=1&sp=cw"))
        .should eq([{Gori::Store::Severity::Medium, "directory token: create+write"}])
    end
  end

  it "reads the request's own URL" do
    with_store do |store|
      sas(store, "", target: "/files?restype=container&comp=list&sv=2022-11-02&sr=c&sp=rl&#{SIG}")
        .should eq([{Gori::Store::Severity::Medium, "container token: read+list"}])
    end
  end

  it "leaves a token for one blob, a read-only one, an expired one and one with a stored policy" do
    with_store do |store|
      {"sv=2022-11-02&sr=b&sp=racwd", "sv=2022-11-02&sr=c&sp=r", "sv=2022-11-02&sr=c&sp=rwdl&se=1969-12-31T00:00:00Z",
       "sv=2022-11-02&sr=c&sp=rwdl&se=1969-12-31", "sv=2022-11-02&sr=c&si=policy", "sr=c&sp=rwdl", "sv=1&sr=c&sp=rwdl"}.each do |fields|
        sas(store, url(fields)).should be_empty, fields
      end
    end
  end

  it "reads the token of a connection string" do
    with_store do |store|
      text = %(const cs="BlobEndpoint=https://acme.blob.core.windows.net/;SharedAccessSignature=sv=2022-11-02&ss=bfqt&srt=sco&sp=rwdlacup&se=2049-12-31T00:00:00Z&#{SIG}";)
      sas(store, text, ct: "application/javascript").map(&.[0]).should eq([Gori::Store::Severity::High])
    end
  end

  it "reports one token once, and never its signature" do
    with_store do |store|
      token = url("sv=2022-11-02&sr=c&sp=rl")
      found = sas(store, "#{token} #{token}")
      found.size.should eq(1)
      found[0][1].to_s.should_not contain(PROBE_KEY_TAIL)
    end
  end

  it "leaves the token of a URL that was refused" do
    with_store do |store|
      target = "/files/a?sv=2022-11-02&sr=c&sp=rwdl&#{SIG}"
      sas(store, "<x/>", target: target).size.should eq(1)
      sas(store, "<x/>", target: target, status: 403).should be_empty
    end
  end

  it "goes by the date of the answer where the flow has none of its own" do
    with_store do |store|
      {"2020-06-01T00:00:00Z" => 0, "2030-06-01T00:00:00Z" => 1}.each do |ends, count|
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nDate: Wed, 30 Dec 2026 10:00:00 GMT\r\n\r\n", body: url("sv=2022-11-02&sr=c&sp=rwdl&se=#{ends}"))
        probe_check(Gori::Probe::Passive::AzureSasOverbroad.new, detail).size.should eq(count), ends
      end
    end
  end
end
