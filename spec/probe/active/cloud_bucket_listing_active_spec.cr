require "../../spec_helper"
require "../../support/probe_harness"
require "../../support/probe_sim_origin"

private alias A = Gori::Probe::Active
private ID = "cloud_bucket_listing_active"

private LISTING = %(<?xml version="1.0" encoding="UTF-8"?><ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">) +
                  "<Name>acme-media</Name><KeyCount>1</KeyCount><Contents><Key>backup/users.sql</Key><Size>9</Size></Contents></ListBucketResult>"

private def object_flow(store, headers : String, target = "/img/logo.png", host = "media.acme.test")
  probe_capture_flow(store, "HTTP/1.1 200 OK\r\n#{headers}\r\n", target: target, host: host, content_type: "image/png",
    body: "x", req_headers: "Cookie: s=1\r\nAuthorization: Basic eDp5\r\n")
end

private def asked_path(rule, flow) : String?
  plan = rule.plan(flow)
  rule.dedup_key(flow).should eq(plan.try(&.dedup_key))
  plan.try { |found| String.new(found.request).lines.first.split(' ')[1] }
end

describe A::CloudBucketListingActive do
  rule = A::CloudBucketListingActive.new

  it "finds a bucket that lists its objects with one anonymous request" do
    with_store do |store|
      origin = ProbeSimOrigin.new(->(_req : String) { {"200 OK", "Content-Type: application/xml\r\n", LISTING} })
      dets = probe_run_only(ID, object_flow(store, "Server: AmazonS3\r\n"), origin)
      dets.map(&.code).should eq(["cloud_bucket_listing"])
      dets.first.severity.should eq(Gori::Store::Severity::Medium)
      origin.wire.size.should eq(1)
      origin.wire[0].should_not match(/Cookie|Authorization/)
    end
  end

  it "does not flag a refusal, an empty bucket or the site's index page" do
    with_store do |store|
      [{"403 Forbidden", "", "<Error><Code>AccessDenied</Code></Error>"}, {"403 Forbidden", "", LISTING},
       {"200 OK", "Content-Type: text/html\r\n", "<h1>Acme</h1>"},
       {"200 OK", "", LISTING.gsub(/<Contents>.*<\/Contents>/, "")}].each do |answer|
        probe_run_only(ID, object_flow(store, "Server: AmazonS3\r\n"), ProbeSimOrigin.new(->(_req : String) { answer })).should be_empty
      end
    end
  end

  it "asks as the provider spells it, and only where object storage answered" do
    A.forget_origins
    with_store do |store|
      s3 = "?list-type=2&max-keys=3"
      asked_path(rule, object_flow(store, "x-amz-id-2: abc\r\n")).should eq("/#{s3}")
      asked_path(rule, object_flow(store, "Server: AmazonS3\r\n", "/acme-media/a.png", "s3.ap-northeast-2.amazonaws.com")).should eq("/acme-media/#{s3}")
      asked_path(rule, object_flow(store, "x-goog-generation: 17\r\n", "/acme-media/a.png", "storage.googleapis.com")).should eq("/acme-media/#{s3}")
      asked_path(rule, object_flow(store, "Server: MinIO\r\n", "/acme-media/a.png")).should eq("/acme-media/#{s3}")
      asked_path(rule, object_flow(store, "Server: AliyunOSS\r\n")).should eq("/#{s3}")
      asked_path(rule, object_flow(store, "x-ms-blob-type: BlockBlob\r\n", "/files/a.png", "acme.blob.core.windows.net")).should eq("/files?restype=container&comp=list&maxresults=3")
      asked_path(rule, object_flow(store, "x-ms-blob-type: BlockBlob\r\n", "/a.png", "acme.blob.core.windows.net")).should be_nil
      asked_path(rule, object_flow(store, "", "/v0/b/acme.appspot.com/o/a.png?alt=media", "firebasestorage.googleapis.com")).should eq("/v0/b/acme.appspot.com/o?maxResults=3")
      asked_path(rule, object_flow(store, "Server: nginx\r\n")).should be_nil
      # An AWS service that is not S3 has a request id as well.
      asked_path(rule, object_flow(store, "x-amz-request-id: 1\r\nServer: Server\r\n")).should be_nil
      asked_path(rule, object_flow(store, "Server: MinIO/RELEASE.2021-04-22T15-44-28Z\r\n", "/acme-media/a.png")).should eq("/acme-media/#{s3}")
      asked_path(rule, object_flow(store, "x-amz-id-2: abc\r\n", "/acme-media/a.png", "s3.wasabisys.com")).should eq("/acme-media/#{s3}")
      asked_path(rule, object_flow(store, "x-goog-generation: 17\r\n", "/download/storage/v1/b/acme-media/o/a.png", "storage.googleapis.com")).should eq("/acme-media/#{s3}")
      key = ->(target : String, host : String) { rule.dedup_key(object_flow(store, "Server: AmazonS3\r\n", target, host)) }
      key.call("/a-b/1.png", "acme.s3.amazonaws.com").should eq(key.call("/c-d/2.png", "acme.s3.amazonaws.com"))
      asked = ->(target : String, host : String) { flow = object_flow(store, "x-amz-id-2: abc\r\n", target, host); plan = rule.plan(flow).not_nil!; [plan.request, *plan.followups].map { |request| String.new(request).lines.first.split(' ')[1] } }
      asked.call("/img/a.png", "\xFF.test").size.should eq(2)
      # A bucket whose name starts like an endpoint, and one behind a name of the site's own.
      asked.call("/img/a.png", "s3-acme-media.s3.amazonaws.com").should eq(["/#{s3}"])
      asked.call("/img/a.png", "s3.acme.com.s3.eu-west-1.amazonaws.com").should eq(["/#{s3}"])
      asked.call("/img/a.png", "s3-cdn.acme.test").should eq(["/#{s3}", "/img/#{s3}"])
      asked.call("/a.png", "s3.acme.test").should eq(["/#{s3}"])
      {"s3.acme.test/acme-prod-x7k2q", "s3.yandexcloud.net/files-2024-x1y", "s3.fr-par.scw.cloud/123456789"}.each do |place|
        host, _, bucket = place.partition('/')
        asked.call("/#{bucket}/a.png", host).should eq(["/#{s3}", "/#{bucket}/#{s3}"])
      end
      {"s3.amazonaws.com", "s3-us-west-2.amazonaws.com", "s3.dualstack.eu-west-1.amazonaws.com", "s3-external-1.amazonaws.com", "s3-fips.us-gov-west-1.amazonaws.com", "nyc3.digitaloceanspaces.com",
       "us-east-1.linodeobjects.com", "s3.us-west-004.backblazeb2.com"}.each { |host| asked.call("/acme-media/a.png", host).should eq(["/acme-media/#{s3}"]), host }
      (1..500).map { |i| key.call("/user-name-#{"abcdefghij"[i % 10]}#{i}x/1.png", "media.acme.test") }.uniq!.size.should be <= 64
      key.call("/3f/1.png", "media.acme.test").should eq(key.call("/a1/2.png", "media.acme.test"))
    end
  end

  it "asks below the first directory too on a host that may pass one on" do
    with_store do |store|
      flow = object_flow(store, "Server: AmazonS3\r\n", "/static/app/a.png")
      origin = ProbeSimOrigin.new(->(req : String) { req.starts_with?("GET /static/?list-type=2") ? {"200 OK", "", LISTING} : {"404 Not Found", "", ""} })
      dets = probe_run_only(ID, flow, origin)
      dets.map(&.url).first.should contain("/static/?list-type=2")
      origin.wire.size.should eq(2)
      rule.plan(object_flow(store, "Server: AmazonS3\r\n", "/static/a.png", "acme.s3.amazonaws.com")).not_nil!.followups.should be_empty
      # The root has refused, so another directory does not ask it again.
      probe_run_only(ID, object_flow(store, "Server: AmazonS3\r\n", "/static/app/a.png"), origin, remember: true)
      probe_run_only(ID, object_flow(store, "Server: AmazonS3\r\n", "/fonts/app/a.png"), origin, remember: true).should be_empty
      origin.wire[2..].map(&.split(' ')[1]).should eq(["/static/?list-type=2&max-keys=3", "/fonts/?list-type=2&max-keys=3"])
    end
  end
end
