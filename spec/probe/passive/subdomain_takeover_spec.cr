require "../../spec_helper"
require "../../support/probe_harness"

# --- file-local harness (mirrors spec/probe_spec.cr's private with_store/capture_flow) ---

private def capture_flow(store, *, host = "assets.acme.test", status = 404,
                         content_type : String? = "text/html", body : String = "", asked : String = host,
                         resp_headers : String = "") : Gori::Store::FlowDetail
  head = "GET / HTTP/1.1\r\nHost: #{asked}\r\n\r\n"
  req = Gori::Store::CapturedRequest.new(
    created_at: 1_000_i64, scheme: "https", host: host, port: 443,
    method: "GET", target: "/", http_version: "HTTP/1.1", head: head.to_slice, body: nil,
    source: Gori::FlowSource::Kind::Proxy)
  id = store.insert_flow(req)
  store.update_response(Gori::Store::CapturedResponse.new(
    flow_id: id, status: status, head: "HTTP/1.1 #{status} Not Found\r\nContent-Type: #{content_type}\r\n#{resp_headers}\r\n".to_slice,
    body: body.to_slice, reason: "Not Found", content_type: content_type, duration_us: 1_i64))
  store.get_flow(id).not_nil!
end

private def takeovers(store, **kw) : Array(Gori::Probe::Detection)
  Gori::Probe::Passive.analyze(capture_flow(store, **kw)).select { |d| d.code == "subdomain_takeover" }
end

describe Gori::Probe::Passive::SubdomainTakeover do
  it "flags an unclaimed S3 bucket behind a customer subdomain" do
    with_store do |store|
      dets = takeovers(store, content_type: "application/xml",
        body: %(<?xml version="1.0"?><Error><Code>NoSuchBucket</Code><BucketName>acme-assets</BucketName></Error>))
      dets.size.should eq(1)
      dets[0].severity.should eq(Gori::Store::Severity::High)
      dets[0].category.should eq(Gori::Probe::Category::INFOLEAK)
      dets[0].evidence.should eq("unclaimed S3/GCS bucket")
    end
  end

  it "flags the GitHub Pages, Heroku, Pantheon and Vercel pages" do
    with_store do |store|
      takeovers(store, body: "<h1>404</h1><p>There isn't a GitHub Pages site here.</p>").size.should eq(1)
      takeovers(store, body: %(<a href="https://www.herokucdn.com/error-pages/no-such-app.html">)).size.should eq(1)
      takeovers(store, body: "The gods are wise, but do not know of the site which you seek.").size.should eq(1)
      takeovers(store, body: %({"error":{"code":"DEPLOYMENT_NOT_FOUND"}}), content_type: "application/json").size.should eq(1)
    end
  end

  it "accepts the typographic apostrophe the provider's markup actually ships" do
    with_store do |store|
      takeovers(store, body: "There isn\u{2019}t a GitHub Pages site here.").size.should eq(1)
    end
  end

  it "does not flag a 200 page that merely quotes the marker" do
    with_store do |store|
      # A docs page / write-up about the technique — the whole reason for the status gate.
      takeovers(store, status: 200,
        body: "<p>A dangling bucket answers with <code>NoSuchBucket</code>.</p>").should be_empty
    end
  end

  it "does not flag the provider's own domain" do
    with_store do |store|
      takeovers(store, host: "acme-assets.s3.amazonaws.com", content_type: "application/xml",
        body: "<Error><Code>NoSuchBucket</Code></Error>").should be_empty
      takeovers(store, host: "gone.herokuapp.com",
        body: %(<a href="https://www.herokucdn.com/error-pages/no-such-app.html">)).should be_empty
      takeovers(store, host: "someone.github.io",
        body: "There isn't a GitHub Pages site here.").should be_empty
    end
  end

  it "stays silent on an ordinary 404" do
    with_store do |store|
      takeovers(store, body: "<html><title>404 Not Found</title><body>Page not found</body></html>").should be_empty
    end
  end

  it "reports one provider per response" do
    with_store do |store|
      dets = takeovers(store, body: "NoSuchBucket ... There isn't a GitHub Pages site here.")
      dets.size.should eq(1)
    end
  end

  it "reads the HTML error the S3 website endpoint answers with" do
    with_store do |store|
      page = "<html><head><title>404 Not Found</title></head><body><ul>\n<li>Code: %s</li>\n</ul></body></html>"
      takeovers(store, body: page % "NoSuchBucket").size.should eq(1)
      takeovers(store, body: page % "NoSuchKey").should be_empty
    end
  end

  # MinIO, Ceph and the other S3-compatible stores answer for any bucket a client makes up.
  it "does not flag a storage server asked for a bucket it does not have" do
    with_store do |store|
      error = %(<Error><Code>NoSuchBucket</Code><BucketName>backups</BucketName></Error>)
      found = ->(host : String, target : String, server : String, body : String) do
        probe_codes_of(probe_analyze(store, resp_head: "HTTP/1.1 404 Not Found\r\nServer: #{server}\r\nContent-Type: application/xml\r\n\r\n",
          host: host, target: target, status: 404, content_type: "application/xml", body: body)).includes?("subdomain_takeover")
      end
      minio = error.sub("</Error>", "<HostId>#{"dd9025bab4ad464b" * 4}</HostId></Error>")
      aws = error.sub("</Error>", "<HostId>eftixk72aD6Ap51TnqcoF8eFidJG9Z/2mkiDFu8yU9AS1ed4OpIszj7UDNEHGran</HostId></Error>")
      found.call("s3.corp.test", "/backups/db.sql?x=1", "nginx", error).should be_false
      found.call("s3.corp.test", "/backups/db.sql?x=1", "MinIO", minio).should be_false
      found.call("acme.r2.cloudflarestorage.com", "/", "nginx", error).should be_false
      found.call("backups.nyc3.digitaloceanspaces.com", "/", "nginx", error).should be_false
      found.call("backups.acme.test", "/db.sql", "nginx", error).should be_true
      # A site that proxies `/backups/` to S3: the bucket is AWS's to give away.
      found.call("www.acme.test", "/backups/db.sql", "AmazonS3", error).should be_true
      found.call("www.acme.test", "/backups/db.sql", "nginx", aws).should be_true
    end
  end

  it "reads an absent bucket on the provider's own name as nothing to claim, whoever speaks S3" do
    with_store do |store|
      error = %(<?xml version="1.0"?><Error><Code>NoSuchBucket</Code><BucketName>acme</BucketName></Error>)
      ["acme.oss-cn-hangzhou.aliyuncs.com", "acme-1250000000.cos.ap-seoul.myqcloud.com", "acme.obs.cn-north-4.myhuaweicloud.com",
       "acme.s3.fr-par.scw.cloud", "acme.ewr1.vultrobjects.com", "storage.yandexcloud.net", "acme.s3.cn-north-1.amazonaws.com.cn"].each do |host|
        takeovers(store, host: host, content_type: "application/xml", body: error).should be_empty, host
      end
      takeovers(store, host: "static.acme.test", content_type: "application/xml", body: error).size.should eq(1)
    end
  end

  it "says nothing of a host that was asked for another name" do
    with_store do |store|
      page = "<title>Site not found · GitHub Pages</title><p>There isn't a GitHub Pages site here.</p>"
      takeovers(store, body: page).size.should eq(1)
      takeovers(store, body: page, asked: "assets.acme.test:443").size.should eq(1)
      takeovers(store, body: page, asked: "ASSETS.acme.test.").size.should eq(1)
      takeovers(store, body: page, asked: "nothing-here.example").should be_empty
      takeovers(store, body: page, host: "52.216.1.2", asked: "assets.acme.test").size.should eq(1)
    end
  end

  # Google gives a bucket named after a domain to whoever proved to own the domain.
  it "rates a missing bucket at Google Medium" do
    with_store do |store|
      body = "<?xml version='1.0' encoding='UTF-8'?><Error><Code>NoSuchBucket</Code><Message>The specified bucket does not exist.</Message></Error>"
      takeovers(store, content_type: "application/xml", body: body, resp_headers: "X-GUploader-UploadID: ABgVH8\r\n")
        .map(&.severity).should eq([Gori::Store::Severity::Medium])
    end
  end

  # What each provider answered in December 2026 to a host it does not know, cut to the marker.
  it "flags the unknown-host page of the smaller hosting services" do
    with_store do |store|
      {
        "<title>404 - Unknown site</title><p>The page could not be loaded properly.</p>"                                                  => "unclaimed Pantheon site",
        %(<h1>project not found</h1></div><ul><li>powered by <a href="https://surge.sh">surge.sh</a></li></ul>)                           => "unclaimed Surge project",
        "Not Found - Request ID: 01MAYAGN34WCY1N8XX1RPYTHN8"                                                                              => "unclaimed Netlify site",
        "<title>Domain error</title><h2>Failed to resolve DNS path for this host</h2>"                                                    => "unclaimed Ghost site",
        "<p>No settings were found for this company: {0}</p>"                                                                             => "unclaimed Help Scout docs site",
        "<div>There&#x27;s no Canny workspace at this address.<!-- --> Check the URL</div>"                                               => "unclaimed Canny workspace",
        %(<p class="subtitle">This domain is not configured for link redirection.<br>)                                                    => "domain not configured on Short.io",
        "<p>The application you're trying to access doesn't seem to exist.</p><title>clever cloud</title>"                                => "unclaimed Clever Cloud app",
        "<h2>Sorry, couldn&rsquo;t find the status page</h2>"                                                                             => "unclaimed Pingdom status page",
        "<p>The URL you've accessed does not provide a hub. Please check</p>"                                                             => "unclaimed Uberflip hub",
        "<title>404 Not Found | Launchrock</title>"                                                                                       => "unclaimed LaunchRock site",
        %(<link href="https://cargo.site/type/css?family=X"><div class="notfound">\n404 Not Found<br>)                                    => "unclaimed Cargo site",
        %(<div>App not found\n </div>\n<div>This app may not be published yet</div><button onclick="location.href = 'https://softr.io'">) => "unclaimed Softr app",
        %(This domain isn't connected to any <br>account on the <a href="https://flexbe.com/?utm_source=clients">Flexbe</a>)              => "domain not configured on Flexbe",
      }.each do |body, label|
        takeovers(store, body: body).map(&.evidence).should eq([label]), label
      end
    end
  end

  it "does not flag a Netlify name of Netlify's own, nor a site's own missing page" do
    with_store do |store|
      takeovers(store, host: "x.netlify.app", body: "Not Found - Request ID: 01MAYAGN34WCY1N8XX1RPYTHN8\n\nBuild and deploy").should be_empty
      takeovers(store, body: "<h1>Page not found</h1><p>project not found</p>").should be_empty
    end
  end
end
