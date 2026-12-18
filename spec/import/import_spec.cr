require "base64"
require "../spec_helper"

# A HAR-shaped import (complete_flow) against a ported URL, so the recorded Host can be made to
# disagree with the URL authority — see the "a recorded Host header" describe.
private def har_pair(headers)
  Gori::Import::Builder.complete_flow(
    0_i64, "http://127.0.0.1:8098/p", "GET", headers,
    nil, "HTTP/1.1", 200, "OK", Gori::Import::Builder::Headers.new, nil, nil, nil)
end

describe Gori::Import do
  it "imports flows from a HAR file into History" do
    har = File.tempname("gori", ".har")
    begin
      File.write(har, <<-JSON)
        {
          "log": {
            "entries": [
              {
                "startedDateTime": "2026-06-01T12:00:00.000Z",
                "time": 42,
                "request": {
                  "method": "GET",
                  "url": "https://shop.test/items",
                  "httpVersion": "HTTP/1.1",
                  "headers": [{"name": "Accept", "value": "*/*"}]
                },
                "response": {
                  "status": 200,
                  "statusText": "OK",
                  "httpVersion": "HTTP/1.1",
                  "headers": [{"name": "Content-Type", "value": "text/html"}],
                  "content": {"mimeType": "text/html", "text": "<p>ok</p>"}
                }
              }
            ]
          }
        }
        JSON

      with_store do |store|
        result = Gori::Import.import_file(store, :har, har)
        result.count.should eq(1)
        store.count.should eq(1)
        row = store.search(Gori::QL::EMPTY, 10).first
        row.host.should eq("shop.test")
        row.method.should eq("GET")
        row.target.should eq("/items")
        row.status.should eq(200)
      end
    ensure
      File.delete?(har)
    end
  end

  # `_webSocketMessages` lands on the flow it belongs to, which is `insert_all`'s job: the
  # transcript is stored against a flow ID that does not exist until the batch commits, so the
  # ids come back in PAIR ORDER and are walked as the pairing. Two flows here, only one of them
  # a socket, so an off-by-one would be visible rather than accidentally right.
  it "restores a HAR's WebSocket transcript onto the right imported flow" do
    har = File.tempname("gori", ".har")
    begin
      File.write(har, <<-JSON)
        {
          "log": {
            "entries": [
              {
                "startedDateTime": "2026-06-01T12:00:00.000Z",
                "request": {"method": "GET", "url": "https://shop.test/items",
                            "httpVersion": "HTTP/1.1", "headers": []},
                "response": {"status": 200, "statusText": "OK", "httpVersion": "HTTP/1.1",
                             "headers": [], "content": {"mimeType": "text/html", "text": "<p>ok</p>"}}
              },
              {
                "startedDateTime": "2026-06-01T12:00:01.000Z",
                "request": {"method": "GET", "url": "https://shop.test/chat",
                            "httpVersion": "HTTP/1.1", "headers": []},
                "response": {"status": 101, "statusText": "Switching Protocols",
                             "httpVersion": "HTTP/1.1", "headers": [], "content": {"size": 0}},
                "_resourceType": "websocket",
                "_webSocketMessages": [
                  {"type": "send", "time": 1780000000.125, "opcode": 1, "data": "ping-me"},
                  {"type": "receive", "time": 1780000000.5, "opcode": 2,
                   "data": "AP/+", "encoding": "base64"}
                ]
              }
            ]
          }
        }
        JSON

      with_store do |store|
        Gori::Import.import_file(store, :har, har).count.should eq(2) # the injected part name is skipped
        rows = store.search(Gori::QL::EMPTY, 10)
        http = rows.find { |r| r.target == "/items" }.not_nil!
        chat = rows.find { |r| r.target == "/chat" }.not_nil!

        store.ws_messages(http.id).should be_empty
        msgs = store.ws_messages(chat.id)
        msgs.map(&.direction).should eq(["out", "in"])
        msgs.map(&.opcode).should eq([1, 2])
        String.new(msgs[0].payload).should eq("ping-me")
        msgs[1].payload.should eq(Bytes[0x00, 0xff, 0xfe])
        # Each message keeps the time the HAR recorded, not the instant of the import.
        msgs.map(&.created_at).should eq([1_780_000_000_125_000_i64, 1_780_000_000_500_000_i64])
      end
    ensure
      File.delete?(har)
    end
  end

  # #1688: other generators write a handshake's socket URL; gori's own export writes http(s).
  it "imports a HAR handshake written with a ws:// or wss:// url, transcript and all" do
    har = File.tempname("gori", ".har")
    begin
      entry = ->(url : String) do
        %({"startedDateTime": "2026-06-01T12:00:00.000Z", ) +
        %("request": {"method": "GET", "url": "#{url}", "httpVersion": "HTTP/1.1", "headers": []}, ) +
        %("response": {"status": 101, "httpVersion": "HTTP/1.1", "headers": [], "content": {"size": 0}}, ) +
        %("_webSocketMessages": [{"type": "send", "time": 1780000000.125, "opcode": 1, "data": "hi"}]})
      end
      File.write(har, %({"log": {"entries": [#{entry.call("ws://chat.test:8080/ws")}, #{entry.call("WSS://chat.test/wss")}]}}))
      with_store do |store|
        result = Gori::Import.import_file(store, :har, har)
        {result.count, result.skipped}.should eq({2, 0})
        rows = store.search(Gori::QL::EMPTY, 10).sort_by(&.target)
        rows.map { |r| {r.scheme, r.host, r.port, r.target} }.should eq([
          {"http", "chat.test", 8080, "/ws"}, {"https", "chat.test", 443, "/wss"},
        ])
        rows.each { |r| String.new(store.ws_messages(r.id).first.payload).should eq("hi") }
      end
    ensure
      File.delete?(har)
    end
  end

  # #1687: a bare rescue counted the skip and threw its reason away.
  it "says which line of a URL list was skipped and why" do
    urls = File.tempname("gori", ".txt")
    begin
      File.write(urls, "http://ok.test/a\n\nftp://ok.test/file\nhttp://ok.test:99999/badport\n")
      with_store do |store|
        result = Gori::Import.import_file(store, :urls, urls)
        {result.count, result.skipped}.should eq({1, 2})
        result.notes.size.should eq(2)
        result.notes[0].should start_with("skipped line 3: invalid URL (ftp: is not a transport gori speaks)")
        result.notes[1].should start_with("skipped line 4: invalid URL (port out of range)")
      end
    ensure
      File.delete?(urls)
    end
  end

  it "says which HAR entry was skipped and why, and names the first reason when none landed" do
    har = File.tempname("gori", ".har")
    begin
      File.write(har, %({"log": {"entries": [{"request": {"url": "http://h.test:99999/x"}}, {"nope": 1}]}}))
      with_store do |store|
        expect_raises(Gori::Error, /all 2 entries were skipped as malformed \(skipped entry 1: invalid URL \(port out of range\)/) do
          Gori::Import.import_file(store, :har, har)
        end
      end
      File.write(har, %({"log": {"entries": [{"request": {"url": "https://h.test/ok"}}, {"nope": 1}]}}))
      with_store do |store|
        Gori::Import.import_file(store, :har, har).notes.should eq(["skipped entry 2: no request"])
      end
    ensure
      File.delete?(har)
    end
  end

  # #1690: curl sends `user:pass@` as Basic auth, and `import --curl` already did.
  it "encodes URL userinfo as Basic auth on a URL-list import, unless the source states one" do
    urls = File.tempname("gori", ".txt")
    begin
      File.write(urls, "http://us%40er:p%3Ass@h.test/creds\nhttp://only@h.test/user\nhttp://h.test/q?mail=a@b\n")
      with_store do |store|
        Gori::Import.import_file(store, :urls, urls).count.should eq(3)
        heads = store.search(Gori::QL::EMPTY, 10).sort_by(&.target).map { |r| String.new(store.get_flow(r.id).not_nil!.request_head) }
        heads[0].should contain("Authorization: Basic #{Base64.strict_encode("us@er:p:ss")}\r\n")
        heads[0].should contain("Host: h.test\r\n")
        heads[0].should_not contain("us%40er")
        heads[1].should_not contain("Authorization")
        heads[2].should contain("Authorization: Basic #{Base64.strict_encode("only:")}\r\n")
      end
      stated = Gori::Import::Builder.pending_request(0_i64, "http://u:p@h.test/x", "GET",
        Gori::Import::Builder::Headers{ {"authorization", "Bearer mine"} })
      head = String.new(stated.request.head)
      head.should contain("authorization: Bearer mine\r\n")
      head.should_not contain("Basic")
    ensure
      File.delete?(urls)
    end
  end

  it "clips a long skip reason and masks a URL's userinfo in it" do
    skips = Gori::Import::Skips.new
    skips.add("line 1", Gori::Error.new("invalid URL (bad host): \"http://u:secret@#{"x" * 5000}\""))
    note = skips.notes.first
    note.size.should eq(Gori::Import::Skips::NOTE_CHARS + 1)
    note.should end_with("…")
    note.should_not contain("secret")
    note.should contain("http://***@x")
  end

  # A HAR is a recorded exchange (P7): a response-less entry keeps the headers it recorded.
  it "adds no Basic auth to a response-less HAR entry with userinfo" do
    har = File.tempname("gori", ".har")
    begin
      File.write(har, %({"log": {"entries": [{"request": {"method": "GET", "url": "http://u:p@h.test/x", "headers": []}}]}}))
      with_store do |store|
        Gori::Import.import_file(store, :har, har).count.should eq(1)
        id = store.search(Gori::QL::EMPTY, 10).first.id
        String.new(store.get_flow(id).not_nil!.request_head).should_not contain("Authorization")
      end
    ensure
      File.delete?(har)
    end
  end

  it "caps the skip reasons and folds the rest into one line" do
    skips = Gori::Import::Skips.new
    25.times { |i| skips.add("line #{i + 1}", Gori::Error.new("bad")) }
    skips.count.should eq(25)
    skips.notes.size.should eq(Gori::Import::Skips::CAP + 1)
    skips.notes.last.should eq("+5 more skipped")
  end

  it "indexes the imported request body for FTS body: search (response-bearing entry)" do
    har = File.tempname("gori", ".har")
    begin
      # A response is present, so the import writer takes the insert_one + update_one path and
      # the row is left `fts_dirty` for the off-commit indexer (Store V4) — which indexes BOTH
      # sides in one pass. The distinctive token lives ONLY in the REQUEST body, so a body: hit
      # proves the indexer populated the request FTS column for an imported pair, not just the
      # response side it was re-dirtied for.
      File.write(har, <<-JSON)
        {
          "log": {
            "entries": [{
              "startedDateTime": "2026-06-01T12:00:00+00:00",
              "request": {
                "method": "POST",
                "url": "https://api.test/submit",
                "httpVersion": "HTTP/1.1",
                "postData": {"mimeType": "text/plain", "text": "hello zephyrquux world"}
              },
              "response": {
                "status": 200, "statusText": "OK", "httpVersion": "HTTP/1.1",
                "headers": [{"name": "Content-Type", "value": "text/html"}],
                "content": {"mimeType": "text/html", "text": "<p>ok</p>"}
              }
            }]
          }
        }
        JSON

      with_store do |store|
        Gori::Import.import_file(store, :har, har).count.should eq(1)
        store.flush # barrier: the index is written off-commit
        hits = store.search(Gori::QL.parse("body:zephyrquux"), 10)
        hits.size.should eq(1)
        hits.first.target.should eq("/submit")
        # A token that appears in neither body must not match (guards a bogus index).
        store.search(Gori::QL.parse("body:nonesuchtoken"), 10).size.should eq(0)
      end
    ensure
      File.delete?(har)
    end
  end

  it "preserves duplicate response headers (multiple Set-Cookie) on HAR import" do
    har = File.tempname("gori", ".har")
    begin
      File.write(har, <<-JSON)
        {
          "log": {
            "entries": [
              {
                "startedDateTime": "2026-06-01T12:00:00.000Z", "time": 1,
                "request": {"method": "GET", "url": "https://shop.test/x", "httpVersion": "HTTP/1.1", "headers": []},
                "response": {
                  "status": 200, "statusText": "OK", "httpVersion": "HTTP/1.1",
                  "headers": [
                    {"name": "Set-Cookie", "value": "session=abc"},
                    {"name": "Set-Cookie", "value": "csrf=def"}
                  ],
                  "content": {"mimeType": "text/html", "text": "ok"}
                }
              }
            ]
          }
        }
        JSON

      with_store do |store|
        Gori::Import.import_file(store, :har, har)
        row = store.search(Gori::QL::EMPTY, 10).first
        head = String.new(store.get_flow(row.id).not_nil!.response_head.not_nil!)
        head.scan(/^set-cookie:/im).size.should eq(2) # both cookies survive, not collapsed to the last
      end
    ensure
      File.delete?(har)
    end
  end

  # Chrome and Firefox list an h2 request's pseudo-headers in `headers`, so this is the
  # ORDINARY shape of a HAR of h2 traffic. Writing them out as header LINES did not preserve
  # them: gori's own `parse_request_head` reads `:method: GET` back as a field NAMED "" with
  # the value `method: GET`. `HeadCodec.synth_request` drops the same fields when gori captures
  # h2 itself, so the import now agrees with the capture.
  it "drops HTTP/2 pseudo-headers rather than storing them as garbled header lines" do
    har = File.tempname("gori", ".har")
    begin
      File.write(har, <<-JSON)
        {
          "log": {
            "entries": [
              {
                "startedDateTime": "2026-06-01T12:00:00.000Z", "time": 1,
                "request": {
                  "method": "GET", "url": "https://acme.test/x", "httpVersion": "http/2.0",
                  "headers": [
                    {"name": ":method", "value": "GET"},
                    {"name": ":authority", "value": "acme.test"},
                    {"name": ":scheme", "value": "https"},
                    {"name": ":path", "value": "/x"},
                    {"name": "user-agent", "value": "Chrome"}
                  ]
                },
                "response": {
                  "status": 200, "statusText": "", "httpVersion": "http/2.0",
                  "headers": [
                    {"name": ":status", "value": "200"},
                    {"name": "content-type", "value": "text/html"}
                  ],
                  "content": {"mimeType": "text/html", "text": "ok"}
                }
              }
            ]
          }
        }
        JSON

      with_store do |store|
        Gori::Import.import_file(store, :har, har)
        detail = store.get_flow(store.search(Gori::QL::EMPTY, 10).first.id).not_nil!
        req = String.new(detail.request_head)
        req.should eq("GET /x HTTP/2\r\nHost: acme.test\r\nuser-agent: Chrome\r\n\r\n")
        String.new(detail.response_head.not_nil!)
          .should eq("HTTP/2 200\r\ncontent-type: text/html\r\n\r\n")
        # The point of dropping them: what is stored re-parses as the fields it was written as,
        # with no ""-named field carrying a mangled value.
        parsed = Gori::Proxy::Codec::Http1.parse_request_head(detail.request_head)
        parsed.headers.to_a.map(&.name).should eq(["Host", "user-agent"])
      end
    ensure
      File.delete?(har)
    end
  end

  # Chrome writes `h3` for a response it fetched over QUIC. Folded to `HTTP/1.1` it replayed
  # over TCP and lost the one fact the capture had about its transport.
  it "imports an HTTP/3 entry as HTTP/3, whichever spelling the exporter used" do
    %w[h3 http/3 HTTP/3.0 h3-29].each do |spelling|
      har = File.tempname("gori", ".har")
      begin
        File.write(har, <<-JSON)
          {"log": {"entries": [{
            "startedDateTime": "2026-06-01T12:00:00.000Z", "time": 1,
            "request": {"method": "GET", "url": "https://acme.test/x", "httpVersion": "#{spelling}",
              "headers": [{"name": ":authority", "value": "acme.test"}, {"name": "accept", "value": "*/*"}]},
            "response": {"status": 200, "httpVersion": "#{spelling}",
              "headers": [{"name": "content-type", "value": "text/plain"}],
              "content": {"mimeType": "text/plain", "text": "ok"}}
          }]}}
          JSON
        with_store do |store|
          Gori::Import.import_file(store, :har, har)
          detail = store.get_flow(store.search(Gori::QL::EMPTY, 10).first.id).not_nil!
          detail.http_version.should eq("HTTP/3")
          String.new(detail.request_head).should start_with("GET /x HTTP/3\r\n")
          String.new(detail.response_head.not_nil!).should start_with("HTTP/3 200\r\n")
          Gori::Repeater::FlowRequest.build(detail).http3.should be_true
        end
      ensure
        File.delete?(har)
      end
    end
  end

  # The file readers skip a BOM; the text path (MCP `import_flows{text}`) sniffed JSON-vs-YAML
  # and tokenized curl before any reader saw it.
  it "skips a leading BOM on imported TEXT, for a curl paste and a JSON Insomnia export" do
    with_store do |store|
      Gori::Import.import_text(store, :curl, "\u{FEFF}curl https://bom.test/a").count.should eq(1)
      insomnia = %({"_type": "export", "__export_format": 4, "resources": [) +
                 %({"_id": "r", "_type": "request", "method": "GET", "url": "https://bom.test/b"}]})
      Gori::Import.import_text(store, :insomnia, "\u{FEFF}#{insomnia}").count.should eq(1)
    end
  end

  it "calls imported TEXT text, not a file, in a parse error" do
    with_store do |store|
      expect_raises(Gori::Error, /\AHAR text is not valid JSON/) { Gori::Import.import_text(store, :har, "{nope") }
    end
  end

  it "imports pending flows from a URL list file" do
    urls = File.tempname("gori", ".txt")
    begin
      # A leading BOM used to cost the first URL (counted as skipped).
      File.write(urls, "\u{FEFF}https://api.test/v1/ping\n# comment\n\nhttp://legacy.test/\n")

      with_store do |store|
        result = Gori::Import.import_file(store, :urls, urls)
        result.count.should eq(2)
        store.count.should eq(2)
        hosts = store.sitemap_entries.map(&.[0]).uniq.sort
        hosts.should eq(["api.test", "legacy.test"])
      end
    ensure
      File.delete?(urls)
    end
  end

  it "imports request templates from an OpenAPI JSON spec" do
    oas = File.tempname("gori", ".json")
    begin
      File.write(oas, <<-JSON)
        {
          "openapi": "3.0.0",
          "servers": [{"url": "https://api.test/v1"}],
          "paths": {
            "/users": {
              "get": {"summary": "list"},
              "post": {
                "summary": "create",
                "requestBody": {
                  "content": {"application/json": {"schema": {"type": "object"}}}
                }
              }
            },
            "/users/{id}": {
              "get": {"summary": "read"}
            }
          }
        }
        JSON

      with_store do |store|
        result = Gori::Import.import_file(store, :oas, oas)
        result.count.should eq(3)
        entries = store.sitemap_entries
        entries.map(&.[1]).sort.should eq(["GET", "GET", "POST"])
        entries.map(&.[2]).sort.should eq(["/v1/users", "/v1/users", "/v1/users/{id}"])
      end
    ensure
      File.delete?(oas)
    end
  end

  it "raises when the import file does not exist" do
    with_store do |store|
      expect_raises(Gori::Error, /file not found/) do
        Gori::Import.import_file(store, :har, "/no/such/file.har")
      end
    end
  end

  it "decodes base64-encoded HAR request bodies" do
    har = File.tempname("gori", ".har")
    begin
      body = Base64.strict_encode("payload")
      File.write(har, <<-JSON)
        {
          "log": {
            "entries": [{
              "startedDateTime": "2026-06-01T12:00:00+00:00",
              "request": {
                "method": "POST",
                "url": "https://api.test/submit",
                "httpVersion": "HTTP/1.1",
                "postData": {"mimeType": "application/octet-stream", "text": "#{body}", "encoding": "base64"}
              }
            }]
          }
        }
        JSON

      with_store do |store|
        result = Gori::Import.import_file(store, :har, har)
        result.count.should eq(1)
        detail = store.get_flow(store.search(Gori::QL::EMPTY, 1).first.id).not_nil!
        detail.request_body.should eq("payload".to_slice)
      end
    ensure
      File.delete?(har)
    end
  end

  it "reconstructs a form body from HAR postData.params when there is no text (Firefox/Safari shape)" do
    har = File.tempname("gori", ".har")
    begin
      File.write(har, <<-JSON)
        {
          "log": {
            "entries": [{
              "startedDateTime": "2026-06-01T12:00:00+00:00",
              "request": {
                "method": "POST",
                "url": "https://api.test/login",
                "httpVersion": "HTTP/1.1",
                "postData": {
                  "mimeType": "application/x-www-form-urlencoded",
                  "params": [{"name": "user", "value": "a b"}, {"name": "pw", "value": "s&t"}]
                }
              }
            }]
          }
        }
        JSON

      with_store do |store|
        result = Gori::Import.import_file(store, :har, har)
        result.count.should eq(1)
        detail = store.get_flow(store.search(Gori::QL::EMPTY, 1).first.id).not_nil!
        String.new(detail.request_body.not_nil!).should eq("user=a+b&pw=s%26t")
      end
    ensure
      File.delete?(har)
    end
  end

  it "keeps a HAR entry whose postData or response content is null, and frames multipart params with their boundary" do
    har = File.tempname("gori", ".har")
    begin
      File.write(har, <<-'JSON')
        {"log": {"entries": [
          {"startedDateTime": "2026-06-01T12:00:00+00:00",
           "request": {"method": "GET", "url": "https://api.test/a", "headers": [null], "postData": null},
           "response": {"status": 200, "headers": [], "content": null}},
          {"startedDateTime": "2026-06-01T12:00:01+00:00",
           "request": {"method": "POST", "url": "https://api.test/up",
             "headers": [{"name": "Content-Type", "value": "multipart/form-data; boundary=\"X B\""}],
             "postData": {"mimeType": "multipart/form-data; boundary=\"X B\"",
               "params": [{"name": "a", "value": "1"}, {"name": "f", "fileName": "x.txt", "contentType": "text/plain", "value": "hi"}]}}},
          {"startedDateTime": "2026-06-01T12:00:02+00:00",
           "request": {"method": "POST", "url": "https://api.test/inject",
             "postData": {"mimeType": "multipart/form-data; boundary=XB",
               "params": [{"name": "a\r\nX-Injected: 1", "value": "1"}]}}}]}}
        JSON

      with_store do |store|
        Gori::Import.import_file(store, :har, har).count.should eq(2) # the injected part name is skipped
        rows = store.search(Gori::QL::EMPTY, 2)
        up = store.get_flow(rows.find!(&.target.==("/up")).id).not_nil!
        String.new(up.request_body.not_nil!).should eq(
          "--X B\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n1\r\n" \
          "--X B\r\nContent-Disposition: form-data; name=\"f\"; filename=\"x.txt\"\r\nContent-Type: text/plain\r\n\r\nhi\r\n--X B--\r\n")
      end
    ensure
      File.delete?(har)
    end
  end

  it "overwrites a stale Content-Length to match a HAR params-only reconstructed body (R2-8)" do
    har = File.tempname("gori", ".har")
    begin
      # The original request advertised a large Content-Length (a multipart upload), but the
      # HAR recorded only postData.params (no text), so we rebuild a SHORTER urlencoded body.
      # The stored head must carry a single Content-Length matching the rebuilt body, not the
      # stale 9999.
      File.write(har, <<-JSON)
        {
          "log": {
            "entries": [{
              "startedDateTime": "2026-06-01T12:00:00+00:00",
              "request": {
                "method": "POST",
                "url": "https://api.test/upload",
                "httpVersion": "HTTP/1.1",
                "headers": [{"name": "Content-Length", "value": "9999"}],
                "postData": {
                  "mimeType": "application/x-www-form-urlencoded",
                  "params": [{"name": "secret_field", "value": "x"}]
                }
              }
            }]
          }
        }
        JSON

      with_store do |store|
        Gori::Import.import_file(store, :har, har).count.should eq(1)
        detail = store.get_flow(store.search(Gori::QL::EMPTY, 1).first.id).not_nil!
        body = String.new(detail.request_body.not_nil!)
        body.should eq("secret_field=x") # 14 bytes
        head = String.new(detail.request_head)
        head.scan(/Content-Length:/i).size.should eq(1)         # exactly one CL, no stale duplicate
        head.should contain("Content-Length: #{body.bytesize}") # matches the rebuilt body
        head.should_not contain("9999")
      end
    ensure
      File.delete?(har)
    end
  end

  it "prepends https:// to scheme-less URL list lines" do
    urls = File.tempname("gori", ".txt")
    begin
      File.write(urls, "api.test/v1/ping\n")

      with_store do |store|
        result = Gori::Import.import_file(store, :urls, urls)
        result.count.should eq(1)
        row = store.search(Gori::QL::EMPTY, 1).first
        row.host.should eq("api.test")
        row.target.should eq("/v1/ping")
      end
    ensure
      File.delete?(urls)
    end
  end

  it "raises when OpenAPI spec has no servers block" do
    oas = File.tempname("gori", ".json")
    begin
      File.write(oas, %({"openapi":"3.0.0","paths":{"/x":{"get":{}}}}))

      with_store do |store|
        expect_raises(Gori::Error, /servers/) do
          Gori::Import.import_file(store, :oas, oas)
        end
      end
    ensure
      File.delete?(oas)
    end
  end

  it "raises an actionable error when OpenAPI servers[0].url is relative (not the opaque 'no flows found')" do
    oas = File.tempname("gori", ".json")
    begin
      File.write(oas, %({"servers":[{"url":"/v3"}],"paths":{"/users":{"get":{}}}}))
      with_store do |store|
        expect_raises(Gori::Error, /relative.*\/v3.*absolute server URL/) do
          Gori::Import.import_file(store, :oas, oas)
        end
      end
    ensure
      File.delete?(oas)
    end
  end

  it "raises the same actionable error for a dot-relative OpenAPI servers[0].url (./v3, ../v3)" do
    ["./v3", "../v3", "v3"].each do |url|
      oas = File.tempname("gori", ".json")
      begin
        File.write(oas, %({"servers":[{"url":"#{url}"}],"paths":{"/users":{"get":{}}}}))
        with_store do |store|
          expect_raises(Gori::Error, /relative.*absolute server URL/) do
            Gori::Import.import_file(store, :oas, oas)
          end
        end
      ensure
        File.delete?(oas)
      end
    end
  end

  # `servers: ["https://api.example.com"]` is a common YAML shorthand and not the OpenAPI
  # shape. `as_a?` proves the ELEMENT exists, not that it is an object, and
  # `JSON::Any#[]?(String)` raises a raw `Exception` on a non-Hash — which `cmd_import`
  # (`rescue ex : Gori::Error`) and the deliberately narrow top-level rescue both let through,
  # so the operator got a Crystal backtrace. `server_base` runs before the per-operation
  # rescue, so nothing else caught it either.
  it "raises a clean Gori::Error when OpenAPI servers[0] is not an object" do
    [%("https://api.example.com"), "42", "[]", "null"].each do |element|
      oas = File.tempname("gori", ".json")
      begin
        File.write(oas, %({"servers":[#{element}],"paths":{"/users":{"get":{}}}}))
        with_store do |store|
          expect_raises(Gori::Error, /servers\[0\] is not an object/) do
            Gori::Import.import_file(store, :oas, oas)
          end
        end
      ensure
        File.delete?(oas)
      end
    end
  end

  it "reports the skipped count (not the opaque 'no flows found') when every OpenAPI operation is malformed" do
    oas = File.tempname("gori", ".json")
    begin
      File.write(oas, %({"servers":[{"url":"https://api.test"}],"paths":{"/bad":{"post":{"requestBody":{"content":"notanobject"}}}}}))
      with_store do |store|
        expect_raises(Gori::Error, /all 1 entry was skipped as malformed/) do
          Gori::Import.import_file(store, :oas, oas)
        end
      end
    ensure
      File.delete?(oas)
    end
  end

  it "fills declared path params, appends required query params, and seeds an apiKey header from an OpenAPI operation" do
    oas = File.tempname("gori", ".json")
    begin
      File.write(oas, <<-JSON)
        {
          "openapi": "3.0.0",
          "servers": [{"url": "https://api.test/v1"}],
          "components": {
            "securitySchemes": {
              "ApiKeyAuth": {"type": "apiKey", "in": "header", "name": "X-API-Key"}
            }
          },
          "security": [{"ApiKeyAuth": []}],
          "paths": {
            "/users/{id}": {
              "parameters": [
                {"name": "id", "in": "path", "required": true, "schema": {"type": "integer"}}
              ],
              "get": {
                "summary": "read",
                "parameters": [
                  {"name": "verbose", "in": "query", "required": true, "schema": {"type": "boolean"}},
                  {"name": "fields", "in": "query", "required": false}
                ]
              }
            }
          }
        }
        JSON
      with_store do |store|
        result = Gori::Import.import_file(store, :oas, oas)
        result.count.should eq(1)
        row = store.search(Gori::QL::EMPTY, 1).first
        # {id} filled from the path-ITEM-level declaration (integer -> "1"); required query
        # param appended; optional one omitted.
        row.target.should eq("/v1/users/1?verbose=true")
        detail = store.get_flow(row.id).not_nil!
        String.new(detail.request_head).should contain("X-API-Key: ") # apiKey security header seeded
      end
    ensure
      File.delete?(oas)
    end
  end

  # `ParseResult` carries a skipped tally so `Import.import_file` can say WHY nothing landed
  # instead of the opaque "no flows found". `Har.parse_file` raised its own message first, which
  # made that branch dead for the format it matters most for: an all-malformed OpenAPI spec
  # reported its count (the spec above) and an all-malformed HAR did not.
  it "reports the skipped count when every HAR entry is malformed" do
    har = File.tempname("gori", ".har")
    begin
      File.write(har, {"log" => {"entries" => [
        {"request" => {"method" => "GET", "url" => "", "headers" => [] of String}},
        {"request" => {"method" => "GET", "url" => "not a url at all", "headers" => [] of String}},
      ]}}.to_json)
      with_store do |store|
        expect_raises(Gori::Error, /all 2 entries were skipped as malformed/) do
          Gori::Import.import_file(store, :har, har)
        end
      end
    ensure
      File.delete?(har)
    end
  end

  it "skips a malformed HAR entry (invalid base64 body) instead of aborting the whole import" do
    har = File.tempname("gori", ".har")
    begin
      File.write(har, <<-JSON)
        {"log":{"entries":[
          {"request":{"method":"GET","url":"https://a.test/1"},"response":{"status":200,"content":{"text":"!!!notbase64!!!","encoding":"base64"}}},
          {"request":{"method":"GET","url":"https://a.test/2"},"response":{"status":200,"content":{"text":"ok"}}}
        ]}}
        JSON
      with_store do |store|
        result = Gori::Import.import_file(store, :har, har)
        result.count.should eq(1)   # the valid entry imported (was: whole import aborted)
        result.skipped.should eq(1) # the bad-base64 entry skipped
        result.notes.should eq(["skipped entry 1: response content is not valid base64 (Unexpected byte 0x21 at 0)"])
      end
    ensure
      File.delete?(har)
    end
  end

  # `Import::Urls` names `mailto:` and `tel:` among the lines it skips, and they were not
  # skipped: LEADING_SCHEME requires the `://`, so a `scheme:path` URI with no authority fell
  # through to the `"https://" + u` branch. `mailto:bob@example.com` imported as a real
  # `GET https://example.com/` — the userinfo swallowing `mailto:bob` — counted as a successful
  # import and offered to History, the Sitemap and Scope as a target nobody listed.
  it "skips an authority-less non-http URI instead of importing its tail as a host" do
    urls = File.tempname("gori", ".txt")
    begin
      File.write(urls, "https://a.test/1\nmailto:bob@example.com\ndata:text/html,x\nabout:blank\n")
      with_store do |store|
        result = Gori::Import.import_file(store, :urls, urls)
        result.count.should eq(1)
        result.skipped.should eq(3)
        store.search(Gori::QL::EMPTY, 10).map(&.host).should eq(["a.test"])
      end
    ensure
      File.delete?(urls)
    end
  end

  # The `://` in LEADING_SCHEME is load-bearing and the fix above must not relax it:
  # `example.com:8080/p` is a scheme-LESS line with a leading `token:` too, told apart by the
  # PORT after the colon.
  it "still imports a scheme-less host:port line" do
    urls = File.tempname("gori", ".txt")
    begin
      File.write(urls, "example.com:8080/p?x=1\nlocalhost:3000/x\n")
      with_store do |store|
        result = Gori::Import.import_file(store, :urls, urls)
        result.skipped.should eq(0)
        rows = store.search(Gori::QL::EMPTY, 10).map { |r| {r.host, r.port} }.to_set
        rows.should eq({ {"example.com", 8080}, {"localhost", 3000} }.to_set)
      end
    ensure
      File.delete?(urls)
    end
  end

  # `http:/h.test/x` matched neither scheme pattern and fell to the `host:port` shape with an
  # empty port, importing as `https://http:/h.test/x` (host `http`); `:65536` parsed because
  # `URI.parse` bounds a port only by Int32. Both are URLs nothing can dial, so both skip.
  it "skips a URL-list line with a mangled http scheme or an out-of-range port" do
    urls = File.tempname("gori", ".txt")
    begin
      File.write(urls, "https://a.test/1\nhttp:/one-slash.test/x\nhttps:two.test/y\n" \
                       "http://a.test:65536/\nhttps://a.test:99999/\nhttp://b.test:65535/\n")
      with_store do |store|
        result = Gori::Import.import_file(store, :urls, urls)
        result.skipped.should eq(4)
        rows = store.search(Gori::QL::EMPTY, 10).map { |r| {r.host, r.port} }.to_set
        rows.should eq({ {"a.test", 443}, {"b.test", 65535} }.to_set)
      end
    ensure
      File.delete?(urls)
    end
  end

  it "skips a non-http(s) URL line instead of discarding the whole list" do
    urls = File.tempname("gori", ".txt")
    begin
      File.write(urls, "https://a.test/1\nftp://bad.test/x\nhttps://a.test/2\n")
      with_store do |store|
        result = Gori::Import.import_file(store, :urls, urls)
        result.count.should eq(2)   # both valid URLs imported (was: all lost to one bad line)
        result.skipped.should eq(1) # the ftp:// line skipped
      end
    ensure
      File.delete?(urls)
    end
  end

  it "skips a malformed OpenAPI operation instead of aborting the spec import" do
    oas = File.tempname("gori", ".json")
    begin
      File.write(oas, <<-JSON)
        {"servers":[{"url":"https://api.test"}],"paths":{
          "/ok":{"get":{}},
          "/bad":{"post":{"requestBody":{"content":"notanobject"}}}
        }}
        JSON
      with_store do |store|
        result = Gori::Import.import_file(store, :oas, oas)
        result.count.should eq(1)   # /ok get imported
        result.skipped.should eq(1) # the /bad post (content not an object) skipped
      end
    ensure
      File.delete?(oas)
    end
  end

  it "raises a clean error when OpenAPI `paths` is not an object" do
    oas = File.tempname("gori", ".json")
    begin
      File.write(oas, %({"servers":[{"url":"https://api.test"}],"paths":"nope"}))
      with_store do |store|
        expect_raises(Gori::Error, /not an object/) { Gori::Import.import_file(store, :oas, oas) }
      end
    ensure
      File.delete?(oas)
    end
  end

  it "caps an oversized imported body at the capture limit (true size + truncated flag)" do
    max = Gori::Proxy::Codec::Body::CAPTURE_MAX
    big = "A" * (max + 1000)
    har = File.tempname("gori", ".har")
    begin
      File.write(har, {log: {entries: [
        {request:  {method: "GET", url: "https://a.test/big"},
         response: {status: 200, content: {text: big}}},
      ]}}.to_json)
      with_store do |store|
        Gori::Import.import_file(store, :har, har)
        row = store.search(Gori::QL::EMPTY, 10).first
        detail = store.get_flow(row.id).not_nil!
        detail.response_body.not_nil!.size.should eq(max) # stored blob capped, was unbounded
        detail.response_body_truncated?.should be_true
      end
    ensure
      File.delete?(har)
    end
  end

  it "imports a HAR entry whose startedDateTime has fractional seconds AND a numeric offset" do
    har = File.tempname("gori", ".har")
    begin
      # Firefox/Safari-style timestamp (numeric offset + fraction) — the old
      # strptime-only parser dropped this entry entirely.
      File.write(har, <<-JSON)
        {"log":{"entries":[
          {"startedDateTime":"2024-06-01T10:20:30.123-07:00","time":1,
           "request":{"method":"GET","url":"https://tz.test/x"},
           "response":{"status":200,"content":{"text":"ok"}}}
        ]}}
        JSON
      with_store do |store|
        result = Gori::Import.import_file(store, :har, har)
        result.count.should eq(1) # imported, not silently skipped
        row = store.search(Gori::QL::EMPTY, 1).first
        row.host.should eq("tz.test")
        # Parsed absolute time, not "now" — and the .123 fraction is KEPT (parse_started
        # used to truncate to whole seconds, collapsing a burst of flows onto one stamp).
        row.created_at.should eq(1_717_262_430_123_000_i64)
      end
    ensure
      File.delete?(har)
    end
  end

  it "imports a scheme-less URL whose query contains :// (not treated as a bad scheme)" do
    urls = File.tempname("gori", ".txt")
    begin
      File.write(urls, "example.test/redirect?next=http://inner.test/x\n")
      with_store do |store|
        result = Gori::Import.import_file(store, :urls, urls)
        result.count.should eq(1) # was rejected as "missing scheme" by a naive :// check
        row = store.search(Gori::QL::EMPTY, 1).first
        row.host.should eq("example.test")
        row.target.should eq("/redirect?next=http://inner.test/x")
      end
    ensure
      File.delete?(urls)
    end
  end

  it "imports a HAR entry whose URL PATH carries a CRLF, storing the operator's payload byte-exact (P7)" do
    har = File.tempname("gori", ".har")
    begin
      # A HAR the operator exported of a deliberate request-smuggling test: the CRLF lives in
      # the PATH, so the host is a real host and the entry is the operator's own payload. gori
      # must reproduce it, not sanitise it away — that is the point of a security-testing proxy
      # (P7; see #400, DESIGN.md §7). It is stored and replayed byte-exact, never skipped.
      File.write(har, {log: {entries: [
        {request: {method: "GET", url: "https://a.test/1"}, response: {status: 200, content: {text: "ok"}}},
        {request:  {method: "GET", url: "https://evil.test/path\r\nX-Injected: pwn\r\n\r\nGET /second HTTP/1.1"},
         response: {status: 200, content: {text: "ok"}}},
        {request: {method: "GET", url: "https://a.test/2"}, response: {status: 200, content: {text: "ok"}}},
      ]}}.to_json)
      with_store do |store|
        result = Gori::Import.import_file(store, :har, har)
        result.count.should eq(3)   # all three imported, the payload entry included
        result.skipped.should eq(0) # nothing rejected
        store.count.should eq(3)
        rows = store.search(Gori::QL::EMPTY, 10)
        payload = rows.find { |r| r.host == "evil.test" }.not_nil!
        # The forged bytes survive verbatim in both the target column and the stored head.
        payload.target.should eq("/path\r\nX-Injected: pwn\r\n\r\nGET /second HTTP/1.1")
        String.new(store.get_flow(payload.id).not_nil!.request_head).should contain("\r\nX-Injected: pwn\r\n")
      end
    ensure
      File.delete?(har)
    end
  end

  it "imports a URL-list line with a raw control character in the PATH byte-exact (operator payload, P7)" do
    urls = File.tempname("gori", ".txt")
    begin
      File.write(urls, "https://a.test/1\nhttp://a.test/\x01\x02control\nhttps://a.test/2\n")
      with_store do |store|
        result = Gori::Import.import_file(store, :urls, urls)
        result.count.should eq(3)   # all three lines imported, control-char one included
        result.skipped.should eq(0) # nothing rejected
        store.count.should eq(3)
        payload = store.search(Gori::QL::EMPTY, 10).find(&.target.includes?("control")).not_nil!
        payload.target.should eq("/\x01\x02control") # stored verbatim, not sanitised
      end
    ensure
      File.delete?(urls)
    end
  end

  it "still SKIPS a URL-list line whose HOST carries a space (not a URL, per #400)" do
    urls = File.tempname("gori", ".txt")
    begin
      # A space (or control byte) in the HOST is a parse failure, not a payload: URI.parse copies
      # the reg-name verbatim, so `ev il.test` becomes a bogus "host". Skip it the way a bad
      # scheme is skipped, while the clean lines around it still import. (CRLF-in-host can't ride
      # a line-oriented URL file — File.each_line would split it — so it is covered at the
      # Builder.endpoint unit level below.)
      File.write(urls, "https://a.test/1\nhttps://ev il.test/x\nhttps://a.test/2\n")
      with_store do |store|
        result = Gori::Import.import_file(store, :urls, urls)
        result.count.should eq(2)   # only the two clean lines
        result.skipped.should eq(1) # the bogus-host line skipped
        store.search(Gori::QL::EMPTY, 10).map(&.host).sort!.should eq(["a.test", "a.test"])
      end
    ensure
      File.delete?(urls)
    end
  end

  it "raises a clean Gori::Error for a HAR file that is not valid JSON" do
    har = File.tempname("gori", ".har")
    begin
      File.write(har, "not json at all {{{")
      with_store do |store|
        expect_raises(Gori::Error, /not valid JSON/) do
          Gori::Import.import_file(store, :har, har)
        end
      end
    ensure
      File.delete?(har)
    end
  end

  it "raises a clean Gori::Error for an OpenAPI .yaml file that is not valid YAML" do
    oas = File.tempname("gori", ".yaml")
    begin
      File.write(oas, "paths: [unclosed")
      with_store do |store|
        expect_raises(Gori::Error, /not valid YAML/) do
          Gori::Import.import_file(store, :oas, oas)
        end
      end
    ensure
      File.delete?(oas)
    end
  end

  it "raises a clean Gori::Error for a .json-named OpenAPI file with YAML-only (non-JSON) syntax" do
    oas = File.tempname("gori", ".json")
    begin
      File.write(oas, "paths:\n  /x:\n    get: {}\n")
      with_store do |store|
        expect_raises(Gori::Error, /not valid JSON/) do
          Gori::Import.import_file(store, :oas, oas)
        end
      end
    ensure
      File.delete?(oas)
    end
  end

  # --- valid-JSON-but-wrong-shape files must be clean errors, not raw crashes -------------
  # JSON::Any#[](String) raises a plain Exception on a non-Hash; cmd_import only rescues
  # Gori::Error, so an unshaped-but-valid file used to dump a raw backtrace.
  it "raises a clean Gori::Error (not a raw crash) for a valid-JSON but wrong-shape HAR" do
    ["[]", %q({"log":"oops"}), "42"].each do |bad|
      har = File.tempname("gori", ".har")
      begin
        File.write(har, bad)
        with_store do |store|
          expect_raises(Gori::Error) { Gori::Import.import_file(store, :har, har) }
        end
      ensure
        File.delete?(har)
      end
    end
  end

  it "raises a clean Gori::Error (not a raw crash) for a valid-JSON but wrong-shape OpenAPI spec" do
    oas = File.tempname("gori", ".json")
    begin
      File.write(oas, "[]")
      with_store do |store|
        expect_raises(Gori::Error) { Gori::Import.import_file(store, :oas, oas) }
      end
    ensure
      File.delete?(oas)
    end
  end

  # --- header/start-line CRLF injection (request smuggling on later replay) ---------------
  it "skips a HAR entry whose header value smuggles a CRLF, leaving no fabricated request" do
    # \r\n in a header value would forge a second HTTP message inside the stored head, which
    # gori replays byte-exact. The bad entry is dropped (counted as skipped); the clean one
    # imports, and the stored head carries no injected line.
    inject = %q(bar\r\nX-Injected: evil\r\n\r\nGET /admin HTTP/1.1)
    har = File.tempname("gori", ".har")
    begin
      File.write(har, <<-JSON)
        {"log":{"entries":[
          {"startedDateTime":"2026-06-01T12:00:00Z","request":{"method":"GET","url":"https://ok.test/a","httpVersion":"HTTP/1.1","headers":[{"name":"Accept","value":"*/*"}]}},
          {"startedDateTime":"2026-06-01T12:00:00Z","request":{"method":"GET","url":"https://bad.test/b","httpVersion":"HTTP/1.1","headers":[{"name":"X-Foo","value":"#{inject}"}]}}
        ]}}
        JSON

      with_store do |store|
        result = Gori::Import.import_file(store, :har, har)
        result.count.should eq(1)
        result.skipped.should eq(1)
        row = store.search(Gori::QL::EMPTY, 10).first
        row.host.should eq("ok.test")
        String.new(store.get_flow(row.id).not_nil!.request_head).should_not contain("X-Injected")
      end
    ensure
      File.delete?(har)
    end
  end

  # --- content_type derivation (real header wins over HAR content.mimeType) ----------------
  it "stores the real Content-Type response HEADER, not a disagreeing HAR content.mimeType" do
    # A HAR whose mimeType lies (`text/html`) about a real `application/json` response must
    # store the header's type as a live-captured flow would — else `run probe` fires HTML-only
    # findings (missing_csp, missing_x_frame_options, …) on a pure JSON body (false positives).
    har = File.tempname("gori", ".har")
    begin
      File.write(har, {log: {entries: [
        {startedDateTime: "2026-06-01T12:00:00Z",
         request:         {method: "GET", url: "https://api.test/data", httpVersion: "HTTP/1.1"},
         response:        {status: 200, statusText: "OK", httpVersion: "HTTP/1.1",
                    headers: [{name: "Content-Type", value: "application/json"}],
                    content: {mimeType: "text/html", text: %({"ok":true})}}},
      ]}}.to_json)
      with_store do |store|
        Gori::Import.import_file(store, :har, har).count.should eq(1)
        store.search(Gori::QL::EMPTY, 1).first.content_type.should eq("application/json")
      end
    ensure
      File.delete?(har)
    end
  end

  it "falls back to HAR content.mimeType for content_type when there is no Content-Type header" do
    har = File.tempname("gori", ".har")
    begin
      File.write(har, {log: {entries: [
        {startedDateTime: "2026-06-01T12:00:00Z",
         request:         {method: "GET", url: "https://api.test/x", httpVersion: "HTTP/1.1"},
         response:        {status: 200, statusText: "OK", httpVersion: "HTTP/1.1",
                    content: {mimeType: "application/json", text: "{}"}}},
      ]}}.to_json)
      with_store do |store|
        Gori::Import.import_file(store, :har, har).count.should eq(1)
        store.search(Gori::QL::EMPTY, 1).first.content_type.should eq("application/json")
      end
    ensure
      File.delete?(har)
    end
  end

  # --- host validation / IPv6 normalization ------------------------------------------------
  it "skips a --urls line that is non-URL garbage with spaces (never stored as a host)" do
    urls = File.tempname("gori", ".txt")
    begin
      File.write(urls, "not a url at all\nhttps://good.test/ok\n")
      with_store do |store|
        result = Gori::Import.import_file(store, :urls, urls)
        result.count.should eq(1)   # only the real URL imported
        result.skipped.should eq(1) # the space-laden garbage skipped, not stored
        hosts = store.search(Gori::QL::EMPTY, 10).map(&.host)
        hosts.should eq(["good.test"])
        hosts.each { |h| h.should_not contain(' ') }
      end
    ensure
      File.delete?(urls)
    end
  end

  it "stores an imported IPv6 host bracket-free (matching the CONNECT path), port kept" do
    urls = File.tempname("gori", ".txt")
    begin
      File.write(urls, "https://[::1]:9443/probe\n")
      with_store do |store|
        Gori::Import.import_file(store, :urls, urls).count.should eq(1)
        row = store.search(Gori::QL::EMPTY, 1).first
        row.host.should eq("::1") # not "[::1]"
        row.port.should eq(9443)
        # The Host line stays RFC 7230 §5.4 bracketed even though the stored host is bare — AND
        # carries the non-default port. Asserted as a whole line: `contain("Host: [::1]")` also
        # passed while the port was being dropped, which is how that went unnoticed.
        String.new(store.get_flow(row.id).not_nil!.request_head)
          .should contain("Host: [::1]:9443\r\n")
      end
    ensure
      File.delete?(urls)
    end
  end
end

describe Gori::Import::Builder do
  it "rejects a header value containing CR/LF (request smuggling guard)" do
    headers = Gori::Import::Builder::Headers.new
    headers << {"X-Foo", "bar\r\nX-Injected: evil"}
    expect_raises(Gori::Error, /control character/) do
      Gori::Import::Builder.request_head("GET", "/", "HTTP/1.1", scheme: "http", host: "h.test", port: 80, headers: headers, body: nil)
    end
  end

  it "rejects a header NAME containing CR/LF" do
    headers = Gori::Import::Builder::Headers.new
    headers << {"X-Foo\r\nEvil", "bar"}
    expect_raises(Gori::Error, /control character/) do
      Gori::Import::Builder.response_head("HTTP/1.1", 200, "OK", headers, nil)
    end
  end

  it "rejects a method / reason phrase containing CR/LF (start-line smuggling guard)" do
    empty = Gori::Import::Builder::Headers.new
    expect_raises(Gori::Error, /control character/) do
      Gori::Import::Builder.request_head("GET\r\nHost: evil", "/", "HTTP/1.1", scheme: "http", host: "h.test", port: 80, headers: empty, body: nil)
    end
    expect_raises(Gori::Error, /control character/) do
      Gori::Import::Builder.response_head("HTTP/1.1", 200, "OK\r\nX-Injected: evil", empty, nil)
    end
  end

  it "allows a horizontal tab in a header value (a legal field-value byte, not a boundary)" do
    headers = Gori::Import::Builder::Headers.new
    headers << {"X-Foo", "a\tb"}
    head = String.new(Gori::Import::Builder.request_head("GET", "/", "HTTP/1.1", scheme: "http", host: "h.test", port: 80, headers: headers, body: nil))
    head.should contain("X-Foo: a\tb")
  end

  # The boundary guard used to be a PCRE match, and PCRE2 RAISES `ArgumentError: UTF-8 error`
  # on an invalid-UTF-8 subject. A header value carrying obs-text (RFC 7230 field-value =
  # VCHAR / obs-text %x80-FF — a Latin-1 `Content-Disposition` filename is the everyday one)
  # therefore blew up inside the guard, and every import parser's bare per-entry rescue turned
  # that into a SILENTLY dropped entry: a third-party HAR lost the whole flow to a legal header.
  it "passes an obs-text header value through instead of raising inside the boundary guard" do
    headers = Gori::Import::Builder::Headers.new
    headers << {"Content-Disposition", "attachment; filename=\"caf\xe9.pdf\""}
    head = Gori::Import::Builder.request_head("GET", "/", "HTTP/1.1",
      scheme: "http", host: "h.test", port: 80, headers: headers, body: nil)
    # Byte-exact, never sanitised (P7): the guard REJECTS a boundary byte, it never repairs one.
    head.should eq("GET / HTTP/1.1\r\nHost: h.test\r\n" \
                   "Content-Disposition: attachment; filename=\"caf\xe9.pdf\"\r\n\r\n".to_slice)
  end

  it "still rejects CR/LF/NUL when the same value also carries obs-text" do
    headers = Gori::Import::Builder::Headers.new
    headers << {"X-Foo", "caf\xe9\r\nX-Injected: evil"}
    expect_raises(Gori::Error, /control character/) do
      Gori::Import::Builder.request_head("GET", "/", "HTTP/1.1", scheme: "http", host: "h.test", port: 80, headers: headers, body: nil)
    end
    expect_raises(Gori::Error, /control character/) do
      Gori::Import::Builder.response_head("HTTP/1.1", 200, "caf\xe9\x00", Gori::Import::Builder::Headers.new, nil)
    end
  end

  it "rejects a host containing a space (non-URL garbage), consistent with bad-scheme skips" do
    expect_raises(Gori::Error, /bad host/) do
      Gori::Import::Builder.endpoint("not a url at all")
    end
  end

  it "turns an overflowing URL port into a clean import error" do
    expect_raises(Gori::Error, /unparseable/) do
      Gori::Import::Builder.endpoint("https://api.example.test:99999999999/")
    end
  end

  it "rejects a port outside the TCP range instead of storing an undiallable target" do
    ["https://h.test:65536/", "http://h.test:70000/x", "https://h.test:0/"].each do |url|
      expect_raises(Gori::Error, /port out of range/) { Gori::Import::Builder.endpoint(url) }
    end
    Gori::Import::Builder.endpoint("http://h.test:65535/").should eq({"http", "h.test", 65535, "/"})
  end

  it "rejects an http(s) scheme missing its slashes instead of reading the scheme as a host" do
    ["http:/one-slash.test/x", "HTTPS:h.test/y"].each do |url|
      expect_raises(Gori::Error, /malformed scheme/) { Gori::Import::Builder.endpoint(url) }
    end
  end

  it "stores an IPv6 host bracket-free but re-brackets it in the Host header line" do
    pair = Gori::Import::Builder.pending_request(0_i64, "https://[::1]:9443/probe")
    pair.request.host.should eq("::1") # bare, matching the CONNECT path
    pair.request.port.should eq(9443)
    # RFC 7230 §5.4 valid means BOTH halves: brackets around the literal, and the non-default
    # port present. The old assertion stopped at `contain("Host: [::1]")`, which held while the
    # port was silently dropped.
    String.new(pair.request.head).should contain("Host: [::1]:9443\r\n")
  end

  # RFC 7230 §5.4 requires the port in Host whenever it is not the scheme's default. It was
  # being dropped for every reg-name/IPv4 import, because the line was synthesized from
  # `uri.host` — which never carries a port — while the operator's own Host header was skipped.
  # The stored head is replayed verbatim, so the wrong Host reached the origin too.
  describe "the Host header line" do
    it "carries a non-default port" do
      pair = Gori::Import::Builder.pending_request(0_i64, "http://127.0.0.1:8099/login")
      pair.request.port.should eq(8099)
      String.new(pair.request.head).should contain("Host: 127.0.0.1:8099\r\n")
    end

    it "omits the port when it is the scheme default" do
      String.new(Gori::Import::Builder.pending_request(0_i64, "http://example.com/p").request.head)
        .should contain("Host: example.com\r\n")
      String.new(Gori::Import::Builder.pending_request(0_i64, "https://example.com/p").request.head)
        .should contain("Host: example.com\r\n")
    end

    it "keeps a port that merely looks default for the OTHER scheme" do
      # http://h:443 and https://h:80 are both non-default for their own scheme.
      String.new(Gori::Import::Builder.pending_request(0_i64, "http://example.com:443/p").request.head)
        .should contain("Host: example.com:443\r\n")
      String.new(Gori::Import::Builder.pending_request(0_i64, "https://example.com:80/p").request.head)
        .should contain("Host: example.com:80\r\n")
    end

    it "distinguishes two imports that differ only by port" do
      # These used to produce an identical Host line, making them indistinguishable by Host.
      a = String.new(Gori::Import::Builder.pending_request(0_i64, "http://127.0.0.1:8099/x").request.head)
      b = String.new(Gori::Import::Builder.pending_request(0_i64, "http://127.0.0.1/x").request.head)
      a.should contain("Host: 127.0.0.1:8099\r\n")
      b.should contain("Host: 127.0.0.1\r\n")
      a.should_not eq(b)
    end

    it "synthesizes the line for a complete_flow import that recorded no Host" do
      pair = Gori::Import::Builder.complete_flow(
        0_i64, "http://127.0.0.1:8099/login", "POST", Gori::Import::Builder::Headers.new,
        nil, "HTTP/1.1", 200, "OK", Gori::Import::Builder::Headers.new, nil, nil, nil)
      String.new(pair.request.head).should contain("Host: 127.0.0.1:8099\r\n")
    end
  end

  # P7, and DESIGN.md §7 by name: a recorded `Host` is the OPERATOR's bytes. §7 lists "a
  # duplicate `Host`" among the smuggling payloads import must preserve, and a mismatched Host
  # is a Host-header attack being reproduced. These assert a Host that DIFFERS from the URL
  # authority — asserting one that matches passes whether the header is preserved or discarded
  # and re-synthesized, which is how the overwrite went unnoticed.
  describe "a recorded Host header" do
    it "goes out verbatim when it disagrees with the URL authority" do
      head = String.new(har_pair([{"Host", "evil.example"}] of {String, String}).request.head)
      head.should contain("Host: evil.example\r\n")
      head.should_not contain("Host: 127.0.0.1:8098") # not silently replaced
    end

    it "keeps a DUPLICATE Host — the payload DESIGN.md §7 names" do
      head = String.new(har_pair(
        [{"Host", "127.0.0.1:8098"}, {"Host", "evil.example"}] of {String, String}).request.head)
      head.scan(/^Host:/im).size.should eq(2)
      head.should contain("Host: 127.0.0.1:8098\r\n")
      head.should contain("Host: evil.example\r\n")
    end

    it "keeps the operator's spelling rather than canonicalizing the port away" do
      # A bare Host recorded against a ported URL: previously stored bare (accidentally right),
      # then :8098 was appended by the port fix. Either way it must be the operator's bytes.
      head = String.new(har_pair([{"Host", "example.com"}] of {String, String}).request.head)
      head.should contain("Host: example.com\r\n")
      head.should_not contain("Host: example.com:8098")
    end

    it "is matched case-insensitively, so a lowercased HAR header still suppresses the synth" do
      head = String.new(har_pair([{"host", "evil.example"}] of {String, String}).request.head)
      head.scan(/^host:/im).size.should eq(1)
      head.should contain("host: evil.example\r\n")
    end

    it "still rejects a CR/LF in the host it is handed (boundary guard, not canonicalization)" do
      expect_raises(Gori::Error, /control character/) do
        Gori::Import::Builder.request_head("GET", "/", "HTTP/1.1",
          scheme: "http", host: "h.test\r\nX-Injected: evil", port: 80,
          headers: Gori::Import::Builder::Headers.new, body: nil)
      end
    end

    it "builds the value directly, including the IPv6 + default-port corners" do
      Gori::Import::Builder.host_header("http", "example.com", 80).should eq("example.com")
      Gori::Import::Builder.host_header("https", "example.com", 443).should eq("example.com")
      Gori::Import::Builder.host_header("http", "example.com", 8080).should eq("example.com:8080")
      Gori::Import::Builder.host_header("https", "::1", 443).should eq("[::1]")
      Gori::Import::Builder.host_header("https", "::1", 9443).should eq("[::1]:9443")
    end
  end

  # `Export::Har` writes `Content-Length: 0` and no `postData` for a captured request with an
  # empty entity, so gori's own HAR round trip has to carry that pair back. It did not: the loop
  # skipped the incoming length and the re-emit was gated on a BODY, so a POST framed
  # `Content-Length: 0` came back framed by nothing at all — measured through
  # `gori run show 8 --format har | gori run import --har -`, whose stored head lost the line.
  describe "a source that stated Content-Length with no body" do
    it "keeps the length it stated" do
      headers = Gori::Import::Builder::Headers.new
      headers << {"Content-Type", "application/json"}
      headers << {"Content-Length", "0"}
      head = String.new(Gori::Import::Builder.request_head("POST", "/empty", "HTTP/1.1",
        scheme: "http", host: "h.test", port: 80, headers: headers, body: nil))
      head.should contain("Content-Length: 0\r\n")
      head.scan(/^Content-Length:/im).size.should eq(1)
    end

    # The complement: a bodiless source that stated NO length still gets none — `--urls` and
    # OpenAPI carry no headers at all, and a GET framed by nothing must stay that way.
    it "invents nothing for a bodiless source that stated no length" do
      head = String.new(Gori::Import::Builder.request_head("GET", "/x", "HTTP/1.1",
        scheme: "http", host: "h.test", port: 80,
        headers: Gori::Import::Builder::Headers.new, body: nil))
      head.should_not contain("Content-Length")
    end
  end

  # R4-F4. `Content-Length` + `Transfer-Encoding` on one message is THE request-smuggling
  # primitive, and it was the one framing this Builder could not express: the incoming CL was
  # dropped unconditionally and `wire_chunked?` then picked a single framing, so the entry
  # imported as a different, well-formed request and was counted as a clean import.
  describe "a message stating BOTH Content-Length and Transfer-Encoding" do
    chunked_body = "5\r\nhello\r\n0\r\n\r\n"

    it "keeps both, in wire order, and synthesizes nothing beside them" do
      headers = Gori::Import::Builder::Headers.new
      headers << {"Host", "127.0.0.1:8098"}
      headers << {"Content-Length", "5"}
      headers << {"Transfer-Encoding", "chunked"}
      head = String.new(Gori::Import::Builder.request_head("POST", "/clte", "HTTP/1.1",
        scheme: "http", host: "127.0.0.1", port: 8098, headers: headers,
        body: chunked_body.to_slice))
      head.should eq("POST /clte HTTP/1.1\r\nHost: 127.0.0.1:8098\r\n" \
                     "Content-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n")
      # Exactly one Content-Length: the source's, not the source's plus a fresh one.
      head.scan(/^Content-Length:/im).size.should eq(1)
    end

    it "keeps both even when the body does NOT back the chunked framing" do
      # `wire_chunked?`'s body-decides rule repairs a head that lies about its body. There is
      # no repair here that is not a rewrite — the message is already illegal whichever
      # framing the bytes back — so the operator's two lines both stand.
      headers = Gori::Import::Builder::Headers.new
      headers << {"Content-Length", "5"}
      headers << {"Transfer-Encoding", "chunked"}
      head = String.new(Gori::Import::Builder.request_head("POST", "/x", "HTTP/1.1",
        scheme: "http", host: "h.test", port: 80, headers: headers, body: "hello".to_slice))
      head.should contain("Content-Length: 5\r\n")
      head.should contain("Transfer-Encoding: chunked\r\n")
      head.scan(/^Content-Length:/im).size.should eq(1)
    end

    it "keeps both on the RESPONSE side too" do
      headers = Gori::Import::Builder::Headers.new
      headers << {"Content-Length", "5"}
      headers << {"Transfer-Encoding", "chunked"}
      head = String.new(Gori::Import::Builder.response_head("HTTP/1.1", 200, "OK", headers,
        "hello".to_slice))
      head.should contain("Content-Length: 5\r\n")
      head.should contain("Transfer-Encoding: chunked\r\n")
    end

    it "does not invent a Content-Length on a response that stated no framing" do
      empty = Gori::Import::Builder::Headers.new
      # Close-delimited / bodyless 304 / HTTP/2 DATA-framed: no CL on the wire.
      head = String.new(Gori::Import::Builder.response_head("HTTP/1.1", 304, "Not Modified",
        empty, nil))
      head.should_not contain("Content-Length")
      head = String.new(Gori::Import::Builder.response_head("HTTP/1.1", 200, "OK", empty,
        "<html>".to_slice))
      head.should_not contain("Content-Length")
      head = String.new(Gori::Import::Builder.response_head("HTTP/2", 200, "", empty,
        %({"a":1}).to_slice))
      head.should_not contain("Content-Length")
      head.should eq("HTTP/2 200\r\n\r\n") # no trailing space on empty reason
    end

    # The complements: each framing ALONE keeps the behaviour the surrounding comments
    # describe, so "keep both" cannot be read as "keep whatever the source said".
    it "still drops a Content-Length that stands alone and re-states the real one" do
      headers = Gori::Import::Builder::Headers.new
      headers << {"Content-Length", "999"}
      head = String.new(Gori::Import::Builder.request_head("POST", "/x", "HTTP/1.1",
        scheme: "http", host: "h.test", port: 80, headers: headers, body: "hello".to_slice))
      head.should contain("Content-Length: 5\r\n")
      head.should_not contain("Content-Length: 999")
    end

    it "keeps a CL.CL pair in source order without synthesizing another length" do
      headers = Gori::Import::Builder::Headers.new
      headers << {"Content-Length", "4"}
      headers << {"Content-Length", "5"}
      head = String.new(Gori::Import::Builder.request_head("POST", "/clcl", "HTTP/1.1",
        scheme: "http", host: "h.test", port: 80, headers: headers, body: "ABCD".to_slice))
      head.should contain("Content-Length: 4\r\nContent-Length: 5\r\n")
      head.scan(/^Content-Length:/im).size.should eq(2)
    end

    it "keeps a Content-Length value the repeater refuses to rewrite" do
      headers = Gori::Import::Builder::Headers.new
      headers << {"Content-Length", "0abc"}
      head = String.new(Gori::Import::Builder.request_head("POST", "/bad-length", "HTTP/1.1",
        scheme: "http", host: "h.test", port: 80, headers: headers, body: "ABCD".to_slice))
      head.should contain("Content-Length: 0abc\r\n")
      head.should_not contain("Content-Length: 4\r\n")
    end

    it "still drops a lone Transfer-Encoding the body does not back" do
      headers = Gori::Import::Builder::Headers.new
      headers << {"Transfer-Encoding", "chunked"}
      head = String.new(Gori::Import::Builder.request_head("POST", "/x", "HTTP/1.1",
        scheme: "http", host: "h.test", port: 80, headers: headers, body: "hello".to_slice))
      head.should_not contain("Transfer-Encoding")
      head.should contain("Content-Length: 5\r\n")
    end

    it "still keeps a lone Transfer-Encoding the body DOES back, with no length beside it" do
      headers = Gori::Import::Builder::Headers.new
      headers << {"Transfer-Encoding", "chunked"}
      head = String.new(Gori::Import::Builder.request_head("POST", "/x", "HTTP/1.1",
        scheme: "http", host: "h.test", port: 80, headers: headers,
        body: chunked_body.to_slice))
      head.should contain("Transfer-Encoding: chunked\r\n")
      head.should_not contain("Content-Length")
    end

    it "survives a whole HAR import, body byte-exact" do
      har = File.tempname("gori", ".har")
      begin
        File.write(har, {"log" => {"version" => "1.2", "creator" => {"name" => "hand", "version" => "1"},
                                   "entries" => [{
                                     "startedDateTime" => "2026-07-31T00:00:00.000Z", "time" => 1.0,
                                     "request" => {"method" => "POST", "url" => "http://127.0.0.1:19802/clte",
                                                   "httpVersion" => "HTTP/1.1",
                                                   "headers" => [{"name" => "Host", "value" => "127.0.0.1:19802"},
                                                                 {"name" => "Content-Length", "value" => "5"},
                                                                 {"name" => "Transfer-Encoding", "value" => "chunked"}],
                                                   "postData" => {"mimeType" => "", "text" => "5\r\nhello\r\n0\r\n\r\n"}},
                                     "response" => {"status" => 200, "statusText" => "OK", "httpVersion" => "HTTP/1.1",
                                                    "headers" => [] of String,
                                                    "content" => {"size" => 0, "mimeType" => ""}},
                                   }]}}.to_json)
        with_store do |store|
          Gori::Import.import_file(store, :har, har).count.should eq(1)
          detail = store.get_flow(store.recent_flows(2).first.id).not_nil!
          String.new(detail.request_head).should eq(
            "POST /clte HTTP/1.1\r\nHost: 127.0.0.1:19802\r\n" \
            "Content-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n")
          detail.request_body.should eq("5\r\nhello\r\n0\r\n\r\n".to_slice)
        end
      ensure
        File.delete?(har)
      end
    end

    it "imports CL.CL and malformed Content-Length HAR entries without rewriting them" do
      har = File.tempname("gori", ".har")
      request = ->(path : String, headers : Array({String, String})) do
        {
          "startedDateTime" => "2026-07-31T00:00:00.000Z",
          "request"         => {"method" => "POST", "url" => "http://127.0.0.1:19802#{path}",
                        "httpVersion" => "HTTP/1.1",
                        "headers" => headers.map { |(name, value)| {"name" => name, "value" => value} },
                        "postData" => {"mimeType" => "text/plain", "text" => "ABCD"}},
          "response" => {"status" => 200, "statusText" => "OK", "httpVersion" => "HTTP/1.1",
                         "headers" => [] of String,
                         "content" => {"size" => 0, "mimeType" => ""}},
        }
      end
      begin
        clcl = [{"Host", "127.0.0.1:19802"}, {"Content-Length", "4"}, {"Content-Length", "5"}]
        malformed = [{"Host", "127.0.0.1:19802"}, {"Content-Length", "0abc"}]
        File.write(har, {"log" => {"version" => "1.2", "creator" => {"name" => "hand", "version" => "1"},
                                   "entries" => [request.call("/clcl", clcl), request.call("/bad", malformed)]}}.to_json)
        with_store do |store|
          Gori::Import.import_file(store, :har, har).count.should eq(2) # the injected part name is skipped
          details = store.recent_flows(2).map { |row| store.get_flow(row.id).not_nil! }
          clcl_detail = details.find { |detail| detail.row.target == "/clcl" }.not_nil!
          malformed_detail = details.find { |detail| detail.row.target == "/bad" }.not_nil!
          String.new(clcl_detail.request_head).should contain(
            "Content-Length: 4\r\nContent-Length: 5\r\n")
          String.new(malformed_detail.request_head).should contain("Content-Length: 0abc\r\n")
          String.new(malformed_detail.request_head).should_not contain("Content-Length: 4\r\n")
        end
      ensure
        File.delete?(har)
      end
    end
  end

  # R4-F5(a). `Export::Har` writes `req.method` on purpose — "a lowercase or non-standard
  # method is the operator's" — and the importer upcased it straight back off the wire, so a
  # method-case bypass probe could not survive gori's own HAR round trip.
  describe "the method's case" do
    it "reaches the start line exactly as the source recorded it" do
      pair = Gori::Import::Builder.pending_request(0_i64, "http://h.test/admin", "get")
      String.new(pair.request.head).should start_with("get /admin HTTP/1.1\r\n")
    end

    # The projection COLUMN keeps the case too, matching live capture: `FlowMapper.request`
    # passes `req.method` straight through, and the consumers that need a canonical form
    # upcase at the comparison (`Authorize::Passive`, QL's `upper(method) = ?`). Upcasing on
    # import made the two ingest paths disagree about the same message, and folded a
    # method-case ACL bypass into the GET rows of every list view — the finding itself. The
    # demo project's `get /admin/dashboard` came back from gori's own HAR round trip as `GET`.
    it "reaches the projection column History renders with its case intact" do
      pair = Gori::Import::Builder.pending_request(0_i64, "http://h.test/admin", "get")
      pair.request.method.should eq("get")
    end

    it "survives a whole HAR import into the column, not just the start line" do
      har = File.tempname("gori", ".har")
      begin
        File.write(har, {"log" => {"entries" => [{
          "startedDateTime" => "2026-06-01T12:00:00.000Z", "time" => 1,
          "request" => {"method" => "get", "url" => "https://shop.test/admin/dashboard",
                        "httpVersion" => "HTTP/1.1", "headers" => [] of String},
          "response" => {"status" => 200, "statusText" => "OK", "httpVersion" => "HTTP/1.1",
                         "headers" => [] of String, "content" => {"mimeType" => "text/html", "text" => "ok"}},
        }]}}.to_json)
        with_store do |store|
          Gori::Import.import_file(store, :har, har)
          store.search(Gori::QL::EMPTY, 10).first.method.should eq("get")
          # QL is unaffected either way — it upcases both sides — which is why the column was
          # free to keep the wire case all along.
          store.search(Gori::QL.parse("method:GET"), 10).size.should eq(1)
        end
      ensure
        File.delete?(har)
      end
    end

    it "keeps a non-standard method verbatim on both sides of complete_flow" do
      empty = Gori::Import::Builder::Headers.new
      pair = Gori::Import::Builder.complete_flow(
        0_i64, "http://h.test/x", "PaTcH", empty, nil, "HTTP/1.1", 200, "OK", empty, nil, nil, nil)
      String.new(pair.request.head).should start_with("PaTcH /x HTTP/1.1\r\n")
      pair.request.method.should eq("PaTcH")
    end

    it "still refuses a method that would forge a start line" do
      expect_raises(Gori::Error, /control character/) do
        Gori::Import::Builder.pending_request(0_i64, "http://h.test/x", "GET\r\nX-Injected: evil")
      end
    end
  end

  # R4-F5(b). A chunked body the SOURCE says was cut short can never reach its zero chunk, so
  # the strict walk called it "not chunked", dropped the Transfer-Encoding and stated a
  # Content-Length over raw chunk octets — the head-lies-about-body misframe `chunk_framed?`
  # exists to prevent, in the case it did not cover.
  describe "a chunked body the source declares TRUNCATED" do
    it "keeps the Transfer-Encoding instead of framing raw chunk octets as an entity" do
      headers = Gori::Import::Builder::Headers.new
      headers << {"Transfer-Encoding", "chunked"}
      empty = Gori::Import::Builder::Headers.new
      # The body walks cleanly as chunks and then simply stops: a 2 MiB-capped capture.
      partial = "5\r\nhello\r\n5\r\nwor".to_slice
      pair = Gori::Import::Builder.complete_flow(
        0_i64, "http://h.test/big", "GET", empty, nil, "HTTP/1.1", 200, "OK",
        headers, partial, "text/plain", nil, nil, 5_000_i64)
      head = String.new(pair.response.not_nil!.head)
      head.should contain("Transfer-Encoding: chunked\r\n")
      head.should_not contain("Content-Length")
      pair.response.not_nil!.body_truncated?.should be_true
    end

    it "does NOT rescue a body that was never chunk framing to begin with" do
      # The complement, and the reason the relaxation is bounded: a DECODED body a
      # third-party HAR shipped under a Transfer-Encoding header still loses the header,
      # truncation flag or no truncation flag. CL is restated so framing matches the
      # stored body (the TE-strip case) — not invented when the source stated no framing.
      headers = Gori::Import::Builder::Headers.new
      headers << {"Transfer-Encoding", "chunked"}
      empty = Gori::Import::Builder::Headers.new
      pair = Gori::Import::Builder.complete_flow(
        0_i64, "http://h.test/big", "GET", empty, nil, "HTTP/1.1", 200, "OK",
        headers, "hello world".to_slice, "text/plain", nil, nil, 5_000_i64)
      head = String.new(pair.response.not_nil!.head)
      head.should_not contain("Transfer-Encoding")
      head.should contain("Content-Length: 11\r\n")
    end

    it "does NOT relax the walk for an UNtruncated body" do
      headers = Gori::Import::Builder::Headers.new
      headers << {"Transfer-Encoding", "chunked"}
      empty = Gori::Import::Builder::Headers.new
      pair = Gori::Import::Builder.complete_flow(
        0_i64, "http://h.test/big", "GET", empty, nil, "HTTP/1.1", 200, "OK",
        headers, "5\r\nhello\r\n5\r\nwor".to_slice, "text/plain", nil, nil, nil)
      String.new(pair.response.not_nil!.head).should_not contain("Transfer-Encoding")
    end
  end

  # A chunk-size line near 2^31 is the canonical chunk-size-overflow smuggling payload —
  # exactly the byte pattern an operator imports a HAR to preserve. The walk bounds-checked
  # with `pos + size + 2`, a CHECKED Int32 add, so gori's OWN arithmetic raised OverflowError
  # and the per-entry rescue reported the entry as `skipped`: `7ffffff0` imported and the
  # byte-identical `7fffffff` vanished. `Codec::Body.chunked_complete?` already subtracts.
  describe "a chunk-size line near Int32::MAX" do
    it "answers the walk instead of overflowing on it" do
      headers = Gori::Import::Builder::Headers.new
      headers << {"Transfer-Encoding", "chunked"}
      # `ffffffff` is refuted as a trigger (to_i? returns nil); leading zeros still reach
      # Int32::MAX, so the padded form has to be pinned too.
      %w[7ffffffe 7fffffff 000000007fffffff].each do |hex|
        body = "#{hex}\r\nabc".to_slice
        head = String.new(Gori::Import::Builder.request_head("POST", "/a", "HTTP/1.1",
          scheme: "https", host: "x.test", port: 443, headers: headers, body: body))
        # The declared chunk is larger than the bytes present, so the body does not back the
        # framing — the same answer `7ffffff0` already got, which is the point.
        head.should_not contain("Transfer-Encoding")
        head.should contain("Content-Length: #{body.size}\r\n")
      end
    end

    it "keeps the framing when the source says the body was TRUNCATED, like any other size" do
      headers = Gori::Import::Builder::Headers.new
      headers << {"Transfer-Encoding", "chunked"}
      empty = Gori::Import::Builder::Headers.new
      pair = Gori::Import::Builder.complete_flow(
        0_i64, "http://h.test/big", "GET", empty, nil, "HTTP/1.1", 200, "OK",
        headers, "5\r\nhello\r\n7fffffff\r\nwor".to_slice, "text/plain", nil, nil, 5_000_i64)
      head = String.new(pair.response.not_nil!.head)
      head.should contain("Transfer-Encoding: chunked\r\n")
      head.should_not contain("Content-Length")
    end

    it "imports the HAR entry rather than counting it as skipped" do
      har = File.tempname("gori", ".har")
      begin
        File.write(har, <<-JSON)
          {"log":{"entries":[
            {"startedDateTime":"2026-06-01T12:00:00.000Z","time":1,
             "request":{"method":"POST","url":"https://x.test/a","httpVersion":"HTTP/1.1",
               "headers":[{"name":"Transfer-Encoding","value":"chunked"}],
               "postData":{"mimeType":"text/plain","text":"7fffffff\\r\\nabc"}},
             "response":{"status":200,"statusText":"OK","httpVersion":"HTTP/1.1","headers":[],
               "content":{"size":0,"mimeType":"text/plain"}}}
          ]}}
          JSON
        with_store do |store|
          result = Gori::Import.import_file(store, :har, har)
          result.count.should eq(1)
          result.skipped.should eq(0)
        end
      ensure
        File.delete?(har)
      end
    end
  end

  # R4-F6. `HOST_INVALID` was a C0/space/DEL blacklist, so `https://{/` sailed through and
  # `gori run import --urls <a HAR>` stored 120 flows with hosts `{`, `},` and `],` — reported
  # as a successful import. A host is a narrow thing; whitelist it.
  describe "the host guard" do
    it "rejects the punctuation a non-URL file is made of" do
      ["{", "},", "],", "}", "[", "a\"b", "a<b", "a|b", "a\\b", "a^b", "a`b", "not a url at all"]
        .each do |bad|
          expect_raises(Gori::Error, /bad host/) do
            Gori::Import::Builder.endpoint("https://#{bad}/x")
          end
        end
    end

    it "still accepts every host shape a real import carries" do
      {
        "https://shop.test/x"             => "shop.test",
        "http://127.0.0.1:8099/x"         => "127.0.0.1",
        "https://[::1]:9443/x"            => "::1",
        "https://[2001:db8::1]/x"         => "2001:db8::1",
        "https://xn--e1afmkfd.xn--p1ai/x" => "xn--e1afmkfd.xn--p1ai",
        "https://my_host.internal/x"      => "my_host.internal",
        "https://Example.COM/x"           => "Example.COM",
        "https://sub.example.co.uk./x"    => "sub.example.co.uk.",
      }.each do |url, host|
        Gori::Import::Builder.endpoint(url)[1].should eq(host)
      end
    end

    # A host is not an ASCII thing. `URI.parse` copies an IDN authority through in whatever
    # form the source wrote it and gori CAPTURES and stores the Unicode form, so an ASCII-only
    # whitelist meant gori could not read its own HAR export back: the demo project's own
    # U-label host exported fine and re-imported as a skipped malformed entry, against
    # `Export::Har`'s stated export→import→export fixed point. The homograph host is the
    # same bug, and it is evidence an operator imports a capture specifically to keep.
    it "accepts a U-label IDN host and a homograph one, not just punycode" do
      {
        "https://쇼핑몰.한국/api/주문/9"      => "쇼핑몰.한국",
        "https://ѕhop.demo.test/login" => "ѕhop.demo.test",
        "https://münchen.de/x"         => "münchen.de",
      }.each do |url, host|
        Gori::Import::Builder.endpoint(url)[1].should eq(host)
      end
    end

    it "makes a file that is not a URL list fail AS one, rather than importing its punctuation" do
      urls = File.tempname("gori", ".txt")
      begin
        File.write(urls, <<-JSON)
          {
            "log": {
              "entries": [
                { "request": { "url": "https://a.test/x" } }
              ]
            }
          }
          JSON
        with_store do |store|
          expect_raises(Gori::Error, /all \d+ entries were skipped as malformed/) do
            Gori::Import.import_file(store, :urls, urls)
          end
          store.search(Gori::QL::EMPTY, 10).should be_empty
        end
      ensure
        File.delete?(urls)
      end
    end
  end
end

# #1244 — curl commands into History. Each request is stored BYTE-EXACT through `Raw.flow`:
# the head `Import::Curl` built is the request, and re-serializing it through `Builder` would
# re-derive framing the operator stated.
describe "Gori::Import curl" do
  it "stores each request as built, stamped import / the surface / the ref" do
    with_store do |store|
      result = Gori::Import.import_curl_text(store,
        "curl 'https://a.test/p?x=1' -X post -H 'Content-Length: 1' -d abc -k ;\ncurl http://b.test:8080/",
        Gori::FlowSource::Surface::Tui, "curl (pasted)")
      result.count.should eq(2)
      result.notes.join.should contain("-k")
      rows = store.recent_flows(2)
      post = rows.find! { |r| r.host == "a.test" }
      post.method.should eq("post")
      post.target.should eq("/p?x=1")
      post.source.should eq(Gori::FlowSource::Kind::Import)
      post.source_surface.should eq(Gori::FlowSource::Surface::Tui)
      post.source_ref.should eq("curl (pasted)")
      detail = store.get_flow(post.id).not_nil!
      # The stated Content-Length stays beside the longer body — nothing reframed it.
      String.new(detail.request_head).should eq(
        "post /p?x=1 HTTP/1.1\r\nHost: a.test\r\nContent-Length: 1\r\n" \
        "Content-Type: application/x-www-form-urlencoded\r\n\r\n")
      detail.request_body.not_nil!.should eq("abc".to_slice)
      rows.find! { |r| r.host == "b.test" }.port.should eq(8080)
    end
  end

  # `Raw.flow` would re-split and CRLF-normalize the head; a head `Curl` built is stored as
  # built, so History holds the same bytes the Repeater does for the same paste.
  it "stores a bare LF inside a -H value byte-exact" do
    with_store do |store|
      Gori::Import.import_curl_text(store, %q(curl http://a.test/p -H $'X: a\nY: b' -H $'Z: 1\n\nq'))
      head = String.new(store.get_flow(store.recent_flows(1).first.id).not_nil!.request_head)
      head.should eq("GET /p HTTP/1.1\r\nHost: a.test\r\nX: a\nY: b\r\nZ: 1\n\nq\r\n\r\n")
    end
  end

  it "reads a file through import_file, naming the file as the ref" do
    with_store do |store|
      path = File.tempname("gori-curl", ".sh")
      File.write(path, "curl https://a.test/f\n")
      begin
        Gori::Import.import_file(store, :curl, path, Gori::FlowSource::Surface::Cli).count.should eq(1)
        store.recent_flows(1).first.source_ref.should eq(File.basename(path))
      ensure
        File.delete?(path)
      end
    end
  end

  # `gori run import --urls -` (#1386) spools stdin to a temp file and imports it under
  # `ref: "stdin"`, so the flows' provenance never names the spool.
  it "names a ref'd import by its ref, not by the file it was read from" do
    with_store do |store|
      path = File.tempname("gori-stdin-import", ".txt")
      File.write(path, "http://a.test/one\n")
      begin
        Gori::Import.import_file(store, :urls, path, Gori::FlowSource::Surface::Cli, ref: "stdin").count.should eq(1)
        store.recent_flows(1).first.source_ref.should eq("stdin")
      ensure
        File.delete?(path)
      end
    end
  end

  it "raises the refusal itself when no request came out, and counts a refused one as skipped" do
    with_store do |store|
      expect_raises(Gori::Error, /local file/) do
        Gori::Import.import_curl_text(store, "curl -d @body.json https://a.test/")
      end
      store.count.should eq(0)
      Gori::Import.import_curl_text(store, "curl https://a.test/ok\ncurl -T f https://a.test/no").skipped.should eq(1)
    end
  end
end

# A store whose generic write closures never commit — the reply a batch rolled back by a peer
# gori holding the lock gets. An import's WebSocket transcript used to be written through one
# of those, separately from its flow and with the reply thrown away.
private class ExecTaskDroppingStore < Gori::Store
  private def exec_task(run : DB::Connection -> Nil, *, event : Bool = false) : Int64
    0_i64
  end
end

private def with_exec_task_dropping_store(&)
  path = File.tempname("gori-import-wsdrop", ".db")
  db = DB.open("sqlite3:#{path}?journal_mode=wal&synchronous=normal&busy_timeout=5000")
  Gori::SafeRegexp.install(db)
  Gori::Store::Schema.migrate!(db)
  store = ExecTaskDroppingStore.new(db)
  begin
    yield store
  ensure
    store.close
    File.delete?(path)
    File.delete?("#{path}-wal")
    File.delete?("#{path}-shm")
  end
end

describe "Gori::Import.insert_chunk" do
  it "commits a flow's WebSocket transcript with the flow, never the flow alone" do
    with_exec_task_dropping_store do |store|
      msg = Gori::Store::ImportedWsMessage.new(1_i64, "out", 1, "ping".to_slice)
      pair = har_pair(Gori::Import::Builder::Headers.new).copy_with(ws_messages: [msg])
      Gori::Import.insert_chunk(store, [pair]).should eq(1)
      id = store.search(Gori::QL::EMPTY, 10).first.id
      store.ws_messages(id).map { |m| String.new(m.payload) }.should eq(["ping"])
    end
  end
end
