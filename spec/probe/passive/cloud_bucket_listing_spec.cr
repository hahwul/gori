require "../../spec_helper"
require "../../support/probe_harness"

CLOUD_BUCKET_S3_LISTING = <<-XML
  <?xml version="1.0" encoding="UTF-8"?>
  <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>acme-backups</Name><Prefix></Prefix><MaxKeys>1000</MaxKeys><IsTruncated>false</IsTruncated><Contents><Key>db/2026-11-30.sql.gz</Key><Size>1048576</Size></Contents></ListBucketResult>
  XML

private def bucket(store, body : String, *, target = "/", req_headers = "", status = 200,
                   ct = "application/xml")
  probe_analyze(store, resp_head: "HTTP/1.1 #{status} OK\r\nContent-Type: #{ct}\r\n\r\n",
    content_type: ct, body: body, target: target, req_headers: req_headers, status: status,
    host: "acme-backups.s3.amazonaws.com")
end

describe Gori::Probe::Passive::CloudBucketListing do
  it "flags an anonymous S3 ListBucketResult with object keys" do
    with_store do |store|
      det = bucket(store, CLOUD_BUCKET_S3_LISTING).find { |d| d.code == "cloud_bucket_listing" }.should_not be_nil
      det.evidence.should eq("S3-compatible ListBucketResult")
      det.severity.should eq(Gori::Store::Severity::Medium)
    end
  end

  it "flags an anonymous Azure Blob container listing" do
    with_store do |store|
      body = %(﻿<?xml version="1.0" encoding="utf-8"?><EnumerationResults ServiceEndpoint="https://acme.blob.core.windows.net/" ContainerName="exports"><Blobs><Blob><Name>users.csv</Name></Blob></Blobs><NextMarker /></EnumerationResults>)
      bucket(store, body, target: "/exports?restype=container&comp=list")
        .find { |d| d.code == "cloud_bucket_listing" }.try(&.evidence).should eq("Azure Blob EnumerationResults")
    end
  end

  it "flags an anonymous GCS JSON API object list" do
    with_store do |store|
      body = %({\n  "kind": "storage#objects",\n  "items": [\n    {"kind": "storage#object", "name": "dump.tar"}\n  ]\n})
      probe_codes_of(bucket(store, body, target: "/storage/v1/b/acme/o", ct: "application/json"))
        .should contain("cloud_bucket_listing")
    end
  end

  it "stays silent on a SigV4-signed listing (the operator's own SDK call)" do
    with_store do |store|
      auth = "Authorization: AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/20261201/us-east-1/s3/aws4_request, SignedHeaders=host, Signature=abc\r\n"
      probe_codes_of(bucket(store, CLOUD_BUCKET_S3_LISTING, req_headers: auth)).should_not contain("cloud_bucket_listing")
    end
  end

  it "stays silent on a pre-signed or SAS-signed listing" do
    with_store do |store|
      probe_codes_of(bucket(store, CLOUD_BUCKET_S3_LISTING, target: "/?list-type=2&X-Amz-Credential=a%2Fb&X-Amz-Signature=ff"))
        .should_not contain("cloud_bucket_listing")
      probe_codes_of(bucket(store, CLOUD_BUCKET_S3_LISTING, target: "/?restype=container&comp=list&sv=2022-11-02&sig=abc%3D"))
        .should_not contain("cloud_bucket_listing")
      # The older V2 query signatures name the access key instead.
      probe_codes_of(bucket(store, CLOUD_BUCKET_S3_LISTING, target: "/?AWSAccessKeyId=AKIAEXAMPLE&Expires=1&Signature=abc%3D"))
        .should_not contain("cloud_bucket_listing")
      probe_codes_of(bucket(store, CLOUD_BUCKET_S3_LISTING, target: "/?GoogleAccessId=svc%40p.iam&Expires=1&Signature=abc%3D"))
        .should_not contain("cloud_bucket_listing")
    end
  end

  it "stays silent on an empty bucket and an AccessDenied error document" do
    with_store do |store|
      empty = %(<?xml version="1.0" encoding="UTF-8"?><ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>acme</Name><KeyCount>0</KeyCount></ListBucketResult>)
      probe_codes_of(bucket(store, empty)).should_not contain("cloud_bucket_listing")
      denied = %(<?xml version="1.0" encoding="UTF-8"?><Error><Code>AccessDenied</Code><Message>Access Denied</Message></Error>)
      probe_codes_of(bucket(store, denied, status: 403)).should_not contain("cloud_bucket_listing")
    end
  end

  it "stays silent on a docs page quoting a ListBucketResult sample" do
    with_store do |store|
      html = %(<html><body><h1>ListObjectsV2</h1><pre>&lt;ListBucketResult&gt;</pre><pre><ListBucketResult><Contents><Key>photo.jpg</Key></Contents></ListBucketResult></pre></body></html>)
      probe_codes_of(bucket(store, html, ct: "text/html")).should_not contain("cloud_bucket_listing")
    end
  end

  it "flags a listing of folders, of versions and Firebase Storage's own" do
    with_store do |store|
      {
        %(<?xml version="1.0"?><ListBucketResult><Name>b</Name><Delimiter>/</Delimiter><CommonPrefixes><Prefix>backups/</Prefix></CommonPrefixes></ListBucketResult>) => "S3-compatible ListBucketResult",
        %(<ListVersionsResult><Name>b</Name><Version><Key>db.sql</Key><VersionId>1</VersionId></Version></ListVersionsResult>)                                        => "S3-compatible ListVersionsResult",
        %({"prefixes":["users/"],"items":[{"name":"a.png","bucket":"shop.appspot.com"}]})                                                                             => "Firebase Storage list",
      }.each do |body, label|
        bucket(store, body, ct: body.starts_with?('{') ? "application/json" : "application/xml")
          .select(&.code.==("cloud_bucket_listing")).map(&.evidence).should eq([label])
      end
      probe_codes_of(bucket(store, "<ListBucketResult><Name>b</Name></ListBucketResult>")).should_not contain("cloud_bucket_listing")
      probe_codes_of(bucket(store, %({"prefixes":[],"items":[]}), ct: "application/json")).should_not contain("cloud_bucket_listing")
      probe_codes_of(bucket(store, %({"prefixes":[],"items":[{"name":"a","bucket":"b"}]}), ct: "application/json",
        req_headers: "Authorization: Firebase x\r\n")).should_not contain("cloud_bucket_listing")
    end
  end

  it "reads a GCS list of folders alone, asked for with a delimiter" do
    with_store do |store|
      folders = %({\n  "kind": "storage#objects",\n  "prefixes": [\n    "backups/",\n    "users/"\n  ]\n})
      bucket(store, folders, target: "/storage/v1/b/acme/o?delimiter=/", ct: "application/json")
        .select(&.code.==("cloud_bucket_listing")).map(&.evidence).should eq(["GCS JSON object list"])
      empty = %({\n  "kind": "storage#objects",\n  "prefixes": []\n})
      probe_codes_of(bucket(store, empty, ct: "application/json")).should_not contain("cloud_bucket_listing")
    end
  end

  it "reads a Firebase list of folders, and leaves out what an Alibaba or Tencent key signed" do
    with_store do |store|
      listed = ->(host : String, target : String, type : String, body : String) { probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: #{type}\r\n\r\n", content_type: type, host: host, target: target, body: body).count(&.code.==("cloud_bucket_listing")) }
      listed.call("firebasestorage.googleapis.com", "/v0/b/acme/o", "application/json", %({"prefixes":["users/","docs/"],"items":[]})).should eq(1)
      listed.call("firebasestorage.googleapis.com", "/v0/b/acme/o", "application/json", %({"prefixes":[],"items":[]})).should eq(0)
      xml = "<ListBucketResult><Name>b</Name><Contents><Key>a.txt</Key></Contents></ListBucketResult>"
      {"/" => 1, "/?OSSAccessKeyId=a&Signature=b" => 0, "/?x-oss-signature=b" => 0, "/?q-ak=a&q-signature=b" => 0}.each { |target, count| listed.call("acme.test", target, "application/xml", xml).should eq(count), target }
    end
  end

  it "takes a list of folders for Firebase's at its own address only" do
    with_store do |store|
      listed = ->(target : String) { probe_analyze(store, resp_head: "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n", content_type: "application/json", target: target, body: %({"prefixes":["docs/","img/"],"items":[]})).count(&.code.==("cloud_bucket_listing")) }
      {"/api/files?prefix=" => 0, "/v0/b/acme.appspot.com/o?delimiter=%2F" => 1, "/v0/b/acme.appspot.com/o" => 1, "/v0/b/acme/orders" => 0}.each { |target, count| listed.call(target).should eq(count), target }
    end
  end
end
