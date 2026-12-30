require "../../spec_helper"
require "../../support/probe_harness"

private SECRET = "Winter2027x"

private def sent(store, target = "/api/x", *, body : String? = nil, type = "application/json", status = 200, host = "acme.test", headers = "")
  detail = probe_capture_flow(store, "HTTP/1.1 #{status} OK\r\nContent-Type: application/json\r\n\r\n", status: status, host: host,
    content_type: "application/json", body: "{}", target: target, method: body ? "POST" : "GET", req_body: body,
    req_headers: "#{"Content-Type: #{type}\r\n" if body}#{headers}")
  probe_check(Gori::Probe::Passive::InternalAddressInParam.new, detail).map(&.evidence)
end

describe Gori::Probe::Passive::InternalAddressInParam do
  it "reads a request to a host that is not UTF-8" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", host: "\xff.test", target: "/x?src=http://media.svc/a")
      probe_check(Gori::Probe::Passive::InternalAddressInParam.new, detail).size.should eq(1)
    end
  end

  it "flags an internal host, in whatever scheme it is written" do
    with_store do |store|
      {
        "/api/image?src=http://media.prod.svc.cluster.local:8080/a.png"            => "src (query): http://media.prod.svc.cluster.local:8080/a.png",
        "/api/image?src=http%3A%2F%2Fminio%3A9000%2Fbucket%2Fa.png%3Fsig%3D1"      => "src (query): http://minio:9000/bucket/a.png",
        "/api/image?src=https://10.20.3.44/a.png"                                  => "src (query): https://10.20.3.44/a.png",
        "/api/run?dsn=redis%3A%2F%2Fapp%3AWinter2027x%40cache.internal%3A6379%2F0" => "dsn (query): redis://cache.internal:6379/0",
        "/api/run?db=jdbc:postgresql://db01.corp:5432/app"                         => "db (query): postgresql://db01.corp:5432/app",
        "/api/run?backendHost=10.20.3.44:8443"                                     => "backendHost (query): 10.20.3.44:8443",
      }.each { |target, evidence| sent(store, target).should eq([evidence]), target }
      sent(store, body: %({"job":{"source":"http:\\/\\/reports.corp\\/7"}})).should eq(["source (JSON): http://reports.corp/7"])
    end
  end

  it "flags a path on the server and a bucket" do
    with_store do |store|
      {
        "/download?file=/var/www/app/storage/reports/2026-12.pdf" => "file (query): /var/www/app/storage/reports/2026-12.pdf",
        "/download?file=%2Fopt%2Facme%2Fexport%2F7.csv"           => "file (query): /opt/acme/export/7.csv",
        "/download?file=C%3A%5Cinetpub%5Cwwwroot%5Ca.pdf"         => %q(file (query): C:\inetpub\wwwroot\a.pdf),
        "/download?file=%5C%5Cfs01%5Cshare%5Ca.pdf"               => %q(file (query): \\fs01\share\a.pdf),
        "/download?key=s3://acme-prod/reports/7.pdf"              => "key (query): s3://acme-prod/reports/7.pdf",
      }.each { |target, evidence| sent(store, target).should eq([evidence]), target }
      form = %(--x\r\nContent-Disposition: form-data; name="dest"\r\n\r\n/srv/acme/uploads\r\n--x--\r\n)
      sent(store, body: form, type: "multipart/form-data; boundary=x").should eq(["dest (multipart): /srv/acme/uploads"])
    end
  end

  it "leaves out what testers and their tools send" do
    with_store do |store|
      {"http://127.0.0.1/", "http://localhost:8080/admin", "http://169.254.169.254/latest/meta-data/", "http://192.168.0.1/", "http://10.0.0.1/", "http://[::1]/",
       "file:///etc/passwd", "/etc/passwd", "/var/www/../../etc/shadow", "/var/www/html/..%2f..%2fconfig", "gopher://10.0.0.5:6379/_INFO|x"}.each do |value|
        sent(store, "/api/image?src=#{URI.encode_www_form(value)}").should be_empty, value
      end
      own = "/api/image?src=http://media.svc.cluster.local/a.png"
      {"Sec-Fetch-Site: none\r\n", "User-Agent: sqlmap/1.8\r\n"}.each { |headers| sent(store, own, headers: headers).should be_empty, headers }
      sent(store, own, status: 403).should be_empty
    end
  end

  it "leaves out routes, public addresses, the visitor's own files and an application's own scheme" do
    with_store do |store|
      {"/home/feed", "/home/users/profile", "/app/settings/team", "/opt/in", "/data/set", "https://cdn.acme.test/a.png", "http://api.internal-tools.acme.test/x",
       "C:\\fakepath\\photo.jpg", "C:\\Users\\ann\\photo.jpg", "acme://callback", "com.acme.app://oauth", "chrome-extension://abcdefgh/x.js", "http://undefined/x", "https://acme-ads",
       "2026-12-30T10:20:30Z", "tel://5551234"}.each do |value|
        sent(store, "/api/x?v=#{URI.encode_www_form(value)}").should be_empty, value
      end
    end
  end

  it "says nothing on an internal target, or in a report to analytics" do
    with_store do |store|
      target = "/api/image?src=http://media.corp/a.png"
      sent(store, target, host: "portal.corp").should be_empty
      sent(store, target, host: "10.20.0.9").should be_empty
      sent(store, target, headers: "Origin: http://portal.corp\r\n").should be_empty
      sent(store, target, host: "www.google-analytics.com").should be_empty
      sent(store, "/collect?dl=http://media.corp/a").should be_empty
      sent(store, "/consent?href=http://media.corp/a").should be_empty
      sent(store, body: %({"event":"view","url":"http://media.corp/a"})).should be_empty
    end
  end

  it "flags the home of a deployed application, and a drive as a browser writes it" do
    with_store do |store|
      {"/home/forge/acme.test/storage/7.pdf", "/home/site/wwwroot/uploads/7.pdf", "/www/wwwroot/acme.test/7.pdf", "/root/app/7.pdf", "D:/upload/2026/7.xlsx"}.each do |path|
        sent(store, "/download?file=#{URI.encode_www_form(path)}").should eq(["file (query): #{path}"]), path
      end
    end
  end

  it "reads JSON inside a value, and the calls of a phone app's page" do
    with_store do |store|
      packed = %(action=import&data=#{URI.encode_www_form(%({"src":"http://media.internal/a.png"}))})
      sent(store, body: packed, type: "application/x-www-form-urlencoded").should eq(["src (form): http://media.internal/a.png"])
      {"https://localhost", "capacitor://localhost", "http://localhost:3000"}.each do |origin|
        sent(store, "/api/image?src=http://minio:9000/b/a.png", headers: "Origin: #{origin}\r\n").size.should eq(1), origin
      end
    end
  end

  it "does not take an event of a calendar for a report" do
    with_store do |store|
      sent(store, "/api/events?image=http://minio:9000/b/a.png").size.should eq(1)
      sent(store, "/api/calendar", body: %({"event":{"title":"Party","cover":"http://minio:9000/b/a.png"}})).size.should eq(1)
      sent(store, "/api/events", body: %({"src":"http://minio:9000/b/a.png"})).should be_empty
    end
  end

  it "leaves out pages of the site, the visitor's machine and where the browser goes next" do
    with_store do |store|
      {"file=/app/assets/img/logo.png", "file=/app/reports/index.html", "path=C:\\Program Files\\Acme\\a.exe", "python=/usr/local/bin/python3", "node=/opt/homebrew/bin/node",
       "hostname=Anns-MacBook-Pro.local", "redirect_uri=https://jira.acme.corp/x", "returnUrl=http://wiki.corp/x", "to=exp://192.168.1.5:8081/--/auth",
       "deviceHost=192.168.0.23", "tag=/etc/tags/acme/news"}.each do |pair|
        name, _, value = pair.partition('=')
        sent(store, "/api/x?#{name}=#{URI.encode_www_form(value)}").should be_empty, pair
      end
    end
  end

  it "leaves out a sign-on page's target, a program's own machine and more routes" do
    with_store do |store|
      sent(store, "/cas/login?service=https%3A%2F%2Fportal.acme.corp%2Fx").should be_empty
      sent(store, "/adfs/ls?wreply=https%3A%2F%2Fportal.acme.corp%2Fx").should be_empty
      sent(store, "/login?file=/var/www/app/7.pdf").size.should eq(1)
      sent(store, body: %({"os":"linux","home":"/opt/Acme/acme"})).should be_empty
      {"/usr/lib/jvm/java-17/bin", "/mnt/c/Users/ann/a.txt", "file:///mnt/sdcard/DCIM/a.jpg", "/app/order/list.do", "/app/locales/en/common.json",
       "http://metadata.google.internal/computeMetadata/v1/"}.each do |value|
        sent(store, "/api/x?v=#{URI.encode_www_form(value)}").should be_empty, value
      end
      sent(store, "/api/ingest", body: %({"url":"http://docs.acme.corp/x"})).size.should eq(1)
    end
  end

  it "reads a long name over many values without harm" do
    with_store do |store|
      body = %({"src":"http://media.internal/a.png","#{"reset" * 102}":[#{(["1"] * 1900).join(",")}]})
      took = Time.measure { sent(store, body: body).should eq(["src (JSON): http://media.internal/a.png"]) }
      # A few ms in a release build, and seconds if a pattern is run over each name again.
      took.should be < 2.seconds
    end
  end

  it "keeps a password and a login out of the evidence" do
    with_store do |store|
      {
        "jdbc:sqlserver://db01.corp:1433;user=sa;password=#{SECRET}" => ["dsn (JSON): sqlserver://db01.corp:1433"],
        "postgres://app:#{SECRET}@db.internal:5432/app"              => ["dsn (JSON): postgres://db.internal:5432/app"],
        "postgres://app:a@#{SECRET}@db.internal:5432/app?x=1"        => ["dsn (JSON): postgres://db.internal:5432/app"],
        "postgres://app:Win/#{SECRET}@db.internal:5432/app"          => [] of String,
        "postgres://app:20/#{SECRET}@db.internal:5432/app"           => [] of String,
        "http://media.internal/u/@bob/a.png"                         => ["dsn (JSON): http://media.internal"],
        "http://media.internal:8080/a.png;v=1#x"                     => ["dsn (JSON): http://media.internal:8080/a.png"],
        "mongodb://app:#{SECRET}@m1.internal:27017,m2.internal/app"  => ["dsn (JSON): mongodb://m1.internal:27017"],
      }.each do |value, evidence|
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", method: "POST", target: "/api/sources",
          req_headers: "Content-Type: application/json\r\n", req_body: {dsn: value}.to_json)
        probe_check(Gori::Probe::Passive::InternalAddressInParam.new, detail).map(&.evidence).should eq(evidence), value
      end
    end
  end

  it "does not read the host of a plain HTTP request as its path" do
    with_store do |store|
      {"login.acme.test", "my-analytics.acme.test"}.each do |host|
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\n\r\n", scheme: "http", host: host,
          target: "http://#{host}/api/image?src=http%3A%2F%2Fmedia.internal%2Fa.png")
        probe_check(Gori::Probe::Passive::InternalAddressInParam.new, detail).size.should eq(1), host
      end
    end
  end

  it "knows an internal zone in the middle of a company's name" do
    with_store do |store|
      {"jenkins.corp.acme.example", "wiki.internal.acme.example"}
        .each { |host| sent(store, "/api/image?src=https://#{host}/a.png", host: "shop.test").should eq(["src (query): https://#{host}/a.png"]), host }
      {"corp.acme.example", "cdn.incorp.acme.example", "wiki.internal-tools.example"}
        .each { |host| sent(store, "/api/image?src=https://#{host}/a.png", host: "shop.test").should be_empty, host }
    end
  end
end
