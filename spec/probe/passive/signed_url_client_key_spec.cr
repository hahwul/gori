require "../../spec_helper"
require "../../support/probe_harness"

private STORE  = "https://acme-media.s3.amazonaws.com"
private SIGNED = "X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Expires=900&X-Amz-SignedHeaders=host&X-Amz-Signature=#{"ab12cd34" * 8}"

private def signed(store, query : String, url : String, *, body : String? = nil, status = 200, location = false, target = "/api/sign")
  extra = "Location: #{url}\r\n" if location
  detail = probe_capture_flow(store, "HTTP/1.1 #{status} OK\r\nContent-Type: application/json\r\n#{extra}\r\n", status: status,
    content_type: "application/json", body: location ? "" : %({"url":"#{url}"}), target: query.empty? ? target : "#{target}?#{query}",
    method: body ? "POST" : "GET", req_body: body, req_headers: "Origin: https://acme.test\r\n#{"Content-Type: application/json\r\n" if body}")
  probe_check(Gori::Probe::Passive::SignedUrlClientKey.new, detail).map(&.evidence)
end

describe Gori::Probe::Passive::SignedUrlClientKey do
  it "flags a signed URL for exactly the name that was sent, and leaves the signature out" do
    with_store do |store|
      key = "uploads/48213/a.png"
      signed(store, "", "#{STORE}/#{key}?#{SIGNED}", body: %({"key":"#{key}","contentType":"image/png"})).should eq(["key (JSON): #{key} on acme-media.s3.amazonaws.com"])
      signed(store, "file=%2F#{key}", "#{STORE}/#{key}?#{SIGNED}").should eq(["file (query): #{key} on acme-media.s3.amazonaws.com"])
      signed(store, "file=report.pdf", "#{STORE}/report.pdf?#{SIGNED}").should eq(["file (query): report.pdf on acme-media.s3.amazonaws.com"])
      signed(store, "file=#{key}", "#{STORE}/#{key}?#{SIGNED}", status: 302, location: true).size.should eq(1)
      signed(store, "url=#{URI.encode_www_form("#{STORE}/#{key}")}", "#{STORE}/#{key}?#{SIGNED}").size.should eq(1)
    end
  end

  it "knows the services whose path opens with the bucket, and how JSON escapes an address" do
    with_store do |store|
      {"https://s3.eu-west-1.amazonaws.com/acme/docs/a%20b.pdf?#{SIGNED}",
       "https:\\/\\/s3.eu-west-1.amazonaws.com\\/acme\\/docs\\/a%20b.pdf?#{SIGNED.gsub("&", "\\u0026")}",
       "https://storage.googleapis.com/acme/docs/a%20b.pdf?X-Goog-Algorithm=GOOG4-RSA-SHA256&X-Goog-Signature=ab",
       "https://acme.blob.core.windows.net/files/docs/a%20b.pdf?sv=2024-11-04&sr=b&sp=r&sig=abc%3D",
       "https://acme.oss-cn-hangzhou.aliyuncs.com/docs/a%20b.pdf?OSSAccessKeyId=x&Expires=1&Signature=a",
       "https://d111111abcdef8.cloudfront.net/docs/a%20b.pdf?Expires=1&Signature=a&Key-Pair-Id=K1"}.each do |url|
        signed(store, "path=docs%2Fa+b.pdf", url).size.should eq(1), url
      end
      # An id in the bucket's name does not hide the file's.
      signed(store, "path=docs/a.pdf", "https://s3.eu-west-1.amazonaws.com/acme-7f3a9b2c1d4e8f60/docs/a.pdf?#{SIGNED}").size.should eq(1)
    end
  end

  it "says nothing when the server chose a part of the name" do
    with_store do |store|
      signed(store, "name=photo.png", "#{STORE}/48213/photo.png?#{SIGNED}").should be_empty
      signed(store, "name=photo.png", "https://s3.amazonaws.com/acme/48213/photo.png?#{SIGNED}").should be_empty
      signed(store, "folder=uploads/48213", "#{STORE}/uploads/48213/a.png?#{SIGNED}").should be_empty
      signed(store, "id=48213", "#{STORE}/48213?#{SIGNED}").should be_empty
    end
  end

  it "says nothing of a name that nobody can guess" do
    with_store do |store|
      {"uploads/8c1f0a52-6f0e-4a5e-9a57-3b2a1c0d9e8f.png", "uploads/cl9ebqhxk00003b600tymydho.png", "507f1f77bcf86cd799439011/a.png",
       "uploads/V1StGXR8_Z5jdHi6B-myT.png", "docs/0ujtsYcgvSTl8PAuAdqWYSMnLOv/report.pdf"}.each do |key|
        signed(store, "key=#{key}", "#{STORE}/#{key}?#{SIGNED}").should be_empty, key
      end
      {"uploads/1735540000000-a.png", "IMG20261230123456.jpg", "annual-report-2026-final.pdf", "docs/AnnualReport2026Final.pdf"}.each do |key|
        signed(store, "key=#{key}", "#{STORE}/#{key}?#{SIGNED}").size.should eq(1), key
      end
    end
  end

  it "says nothing of an echo, an unsigned address, the request's own path and a refusal" do
    with_store do |store|
      url = "#{STORE}/uploads/48213/a.png?#{SIGNED}"
      signed(store, "", url, body: {"image" => url}.to_json).should be_empty
      signed(store, "key=uploads/48213/a.png", "#{STORE}/uploads/48213/a.png").should be_empty
      signed(store, "", url, status: 302, location: true, target: "/uploads/48213/a.png").should be_empty
      signed(store, "key=uploads/48213/a.png", url, status: 403).should be_empty
      signed(store, "key=img/a.png", "https://img.acme.test/img/a.png?w=20&sig=abc").should be_empty
    end
  end

  it "takes what Math.random gives for a part that nobody can guess" do
    with_store do |store|
      ["1735540033696-jc83dyntv9n.png", "uploads/9f3ac21b.png", "avatars/a1b2c3d4e5f6.jpg", "0.7715302941882.png", "u/1735540033696_x7f2k.png"].each do |key|
        signed(store, "", "#{STORE}/#{key}?#{SIGNED}", body: {key: key}.to_json).should be_empty, key
      end
      ["1735540033696-photo.png", "1735540033696-photo1.jpg", "1735540033696.png", "iphone15pro.png", "mp3player.png", "covid19data.csv", "v1.2.3/app.zip", "sha256.txt"].each do |key|
        signed(store, "", "#{STORE}/#{key}?#{SIGNED}", body: {key: key}.to_json).size.should eq(1), key
      end
    end
  end

  it "reads the fields of a signed upload form, and a bucket behind an address of the network" do
    with_store do |store|
      form = ->(key : String) do
        answer = {url: "#{STORE}/", fields: {key: key, bucket: "acme", "X-Amz-Algorithm": "AWS4-HMAC-SHA256", "X-Amz-Signature": "ab12"}}.to_json
        detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n", content_type: "application/json", body: answer, target: "/api/form",
          method: "POST", req_body: %({"name":"cv/ann.pdf"}), req_headers: "Origin: https://acme.test\r\nContent-Type: application/json\r\n")
        probe_check(Gori::Probe::Passive::SignedUrlClientKey.new, detail).map(&.evidence)
      end
      form.call("cv/ann.pdf").should eq(["name (JSON): cv/ann.pdf in an upload form"])
      form.call("48213/cv/ann.pdf").should be_empty
      {"http://203.0.113.9:9000/acme/ann.pdf", "https://nyc3.digitaloceanspaces.com/acme/ann.pdf"}.each { |url| signed(store, "file=ann.pdf", "#{url}?#{SIGNED}").size.should eq(1), url }
    end
  end

  it "is through a page of addresses without a signature at once" do
    with_store do |store|
      Time.measure { signed(store, "file=a.pdf", "https://a.test/?" * 4_000 + "&X-Amz-Signature=a") }.should be < 200.milliseconds
    end
  end

  it "tells a name with numbers in it from a random one" do
    with_store do |store|
      {"reports/report2026q4.pdf", "docs/invoice1042v2.pdf", "a/part1of3.zip", "icons/icon16x16.png", "v/1080p60fps.mp4", "schemas/v1beta1/user.json", "up/1735600000000-resume2026final.pdf"}.each do |key|
        signed(store, "file=#{key}", "https://acme.s3.amazonaws.com/#{key}?#{SIGNED}").size.should eq(1), key
      end
      {"uploads/jc83dyntv9n.png", "uploads/9f3ac21b.png", "up/1735540033696-k3j9x.png"}.each do |key|
        signed(store, "file=#{key}", "https://acme.s3.amazonaws.com/#{key}?#{SIGNED}").should be_empty, key
      end
    end
  end
end
