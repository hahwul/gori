require "../../spec_helper"
require "../../support/probe_harness"

private PDF  = "%PDF-1.4\n1 0 obj\n<</Creator (HeadlessChrome\\(x\\))\n/Producer (Skia/PDF m120)>>\nendobj\n%%EOF"
private HTML = %({"html":"<html><body><h1>Invoice 7</h1></body></html>","format":"A4"})

private def rendered(store, body = HTML, *, type = "application/json", answer = PDF, answer_type = "application/pdf", target = "/api/export", status = 200)
  detail = probe_capture_flow(store, "HTTP/1.1 #{status} OK\r\nContent-Type: #{answer_type}\r\n\r\n", status: status,
    content_type: answer_type, body: answer, target: target, method: "POST", req_body: body, req_headers: "Content-Type: #{type}\r\n")
  probe_check(Gori::Probe::Passive::HtmlRenderInput.new, detail).map(&.evidence)
end

describe Gori::Probe::Passive::HtmlRenderInput do
  it "flags HTML that comes back as a PDF, and names the renderer" do
    with_store do |store|
      made = "PDF by HeadlessChrome(x) / Skia/PDF m120"
      rendered(store).should eq(["html (JSON) -> #{made}"])
      rendered(store, %({"content":"\\u003cdiv class=\\"a\\"\\u003ex\\u003c/div\\u003e"})).should eq(["content (JSON) -> #{made}"])
      rendered(store, "tpl=%3Ch1%3EInvoice%3C%2Fh1%3E", type: "application/x-www-form-urlencoded").should eq(["tpl (form) -> #{made}"])
      rendered(store, "<!doctype html><p>x</p>", type: "text/html").should eq(["HTML in the body -> #{made}"])
      wide = "%PDF-1.4\n1 0 obj\n<<\n/Creator (\u{fe}\u{ff}" + "wkhtmltopdf 0.12.6".chars.map { |c| "\0#{c}" }.join + ")\n>>"
      rendered(store, answer: wide).should eq(["html (JSON) -> PDF by wkhtmltopdf 0.12.6"])
    end
  end

  it "names the field of a long document too" do
    with_store do |store|
      page = "<html><body>#{"<p>line</p>" * 2_000}</body></html>"
      rendered(store, %({"format":"A4","markup":"\\n#{page}"}))[0].to_s.should start_with("markup (JSON) -> PDF")
      rendered(store, "size=A4&tpl=#{URI.encode_www_form(page)}", type: "application/x-www-form-urlencoded")[0].to_s.should start_with("tpl (form) -> PDF")
    end
  end

  it "flags a picture of it, and a PDF inside JSON" do
    with_store do |store|
      rendered(store, answer: "\u{89}PNG" + "x" * 2000, answer_type: "image/png").should eq(["html (JSON) -> image/png"])
      rendered(store, answer: %({"file":"JVBERi0xLjQK"}), answer_type: "application/json").should eq(["html (JSON) -> PDF"])
    end
  end

  it "says nothing without HTML, without a document, or about a tracking pixel" do
    with_store do |store|
      rendered(store, %({"report":7})).should be_empty
      rendered(store, %({"text":"a < b and c > d"})).should be_empty
      rendered(store, answer: %({"ok":true}), answer_type: "application/json").should be_empty
      rendered(store, answer: "x" * 80, answer_type: "image/png").should be_empty
      rendered(store, status: 500).should be_empty
      rendered(store, target: "/collect", answer: "x" * 2000, answer_type: "image/png").should be_empty
    end
  end

  it "flags a page in the query, a vector picture and a created document" do
    with_store do |store|
      detail = probe_capture_flow(store, "HTTP/1.1 200 OK\r\nContent-Type: application/pdf\r\n\r\n", content_type: "application/pdf", body: PDF, target: "/render?html=%3Ch1%3Ex%3C%2Fh1%3E")
      probe_check(Gori::Probe::Passive::HtmlRenderInput.new, detail).map(&.evidence.to_s[0, 20]).should eq(["html (query) -> PDF "])
      rendered(store, status: 201).size.should eq(1)
      rendered(store, %({"svg":"<svg width="9"></svg>"}), answer: "\u{89}PNG" + "x" * 2000, answer_type: "image/png").should eq(["svg (JSON) -> image/png"])
      rendered(store, answer: "JVBERi0xLjQK", answer_type: "text/plain").should eq(["html (JSON) -> PDF"])
    end
  end

  it "says nothing about a file that the client sent itself" do
    with_store do |store|
      mail = %({"html":"<p>Hi</p>","attachments":[{"content":"JVBERi0xLjQK"}]})
      rendered(store, mail, answer: mail, answer_type: "application/json").should be_empty
      form = %(--x\r\nContent-Disposition: form-data; name="caption"\r\n\r\n<p>Hi</p>\r\n--x\r\nContent-Disposition: form-data; name="f"; filename="a.png"\r\nContent-Type: image/png\r\n\r\nPNG\r\n--x--\r\n)
      rendered(store, form, type: "multipart/form-data; boundary=x", answer: "\u{89}PNG" + "x" * 2000, answer_type: "image/png").should be_empty
    end
  end

  it "does not find markup in the bytes of an uploaded file, or a page in a graph" do
    with_store do |store|
      part = ->(head : String, value : String) { "--x\r\nContent-Disposition: form-data; #{head}\r\n\r\n#{value}\r\n" }
      file = part.call(%(name="f"; filename="a.docx"\r\nContent-Type: application/zip), "PK\u{3}<p x</x")
      rendered(store, "#{file}--x--\r\n", type: "multipart/form-data; boundary=x").should be_empty
      page = part.call(%(name="files"; filename="index.html"\r\nContent-Type: text/html), "<h1>x</h1>")
      rendered(store, "#{file}#{page}--x--\r\n", type: "multipart/form-data; boundary=x").size.should eq(1)
      rendered(store, "digraph G { a [label=<<table border=\"0\"><tr></tr></table>>] }", type: "text/plain").should be_empty
    end
  end

  it "reads a page that was sent as a Blob, with a type that says little" do
    with_store do |store|
      part = ->(type : String, value : String) { %(--x\r\nContent-Disposition: form-data; name="files"; filename="blob"\r\nContent-Type: #{type}\r\n\r\n#{value}\r\n--x--\r\n) }
      form = "multipart/form-data; boundary=x"
      page = "<!doctype html><h1>x</h1>"
      {"application/octet-stream", "application/xhtml+xml"}.each do |type|
        rendered(store, part.call(type, page), type: form).size.should eq(1), type
      end
      rendered(store, part.call("application/json", {html: page}.to_json), type: form)[0].to_s.should start_with("html (multipart) -> PDF")
      rendered(store, part.call("application/octet-stream", "PK\u{3}<p x</x"), type: form).should be_empty
      rendered(store, part.call("application/zip", page), type: form).should be_empty
    end
  end
end
