require "./spec_helper"
require "./support/plist_vectors"
require "./support/serialized_vectors"

# Build a minimal head carrying just the Content-Type, then pretty-format a body.
private def pretty(ct : String, body : String | Bytes) : Gori::Pretty::Result?
  head = "POST /x HTTP/1.1\r\nContent-Type: #{ct}\r\n\r\n".to_slice
  Gori::Pretty.format(head, body.is_a?(String) ? body.to_slice : body)
end

private def text(res : Gori::Pretty::Result?) : String
  String.new(res.not_nil!.bytes)
end

private def jwt_token : String
  h = Base64.urlsafe_encode(%({"alg":"HS256","typ":"JWT"}), padding: false)
  p = Base64.urlsafe_encode(%({"sub":"1","name":"alice"}), padding: false)
  "#{h}.#{p}.c2ln"
end

# {"a": 1, "b": <2 raw bytes>} in MessagePack, and {"a": 1} in CBOR.
private def msgpack_body : Bytes
  Bytes[0x82, 0xa1, 0x61, 0x01, 0xa1, 0x62, 0xc4, 0x02, 0xff, 0xfe]
end

private def cbor_body : Bytes
  Bytes[0xa1, 0x61, 0x61, 0x01]
end

private def head_ct(ct : String) : Bytes
  "HTTP/1.1 200 OK\r\nContent-Type: #{ct}\r\n\r\n".to_slice
end

describe Gori::Pretty do
  it "renders Apple binary/XML plists and keyed archives as JSON without changing the input" do
    {PlistVectors::BINARY, PlistVectors::XML, PlistVectors::ARCHIVE}.each do |body|
      before = body.dup
      {"application/octet-stream", "application/x-apple-binary-plist", "application/x-plist", "application/xml"}.each do |ct|
        result = pretty(ct, body).not_nil!
        result.kind.should eq(:json)
        result.note.should eq("decoded: apple-plist")
        JSON.parse(String.new(result.bytes))
      end
      body.should eq(before)
    end
    pretty("application/octet-stream", PlistVectors::BINARY[0, 40]).should be_nil
  end

  describe "JSON" do
    it "reflows minified JSON (kind stays content-type-derived)" do
      res = pretty("application/json", %({"a":1,"b":[1,2]}))
      res.should_not be_nil
      res.not_nil!.kind.should be_nil
      t = text(res)
      t.should contain(%("a": 1))
      t.lines.size.should be > 1
    end

    it "reflows JSON carrying a number past Int64/Float64, keeping its digits (#1200)" do
      t = text(pretty("application/json", %({"id":18446744073709551615,"f":1.5e400,"a":[1]})))
      t.should contain(%("id": 18446744073709551615))
      t.should contain(%("f": 1.5e400))
      t.lines.size.should be > 1
    end

    it "keeps escapes and duplicate members visible in the default pretty view" do
      body = "{\"k\":\"\\u003c\\/x\",\"k\":1E+05}"
      result = pretty("application/json", body).not_nil!
      text(result).should contain("\\u003c\\/x")
      text(result).should contain("\"k\": 1E+05")
      text(result).should_not contain("<")
      result.unicode_escape_count.should eq(1)
    end

    it "preserves a number that collides with the first template-marker placeholder" do
      seed = "87654321098765432109876543210987654321"
      prefix = seed[0, seed.bytesize - 8] + "00000000"
      body = %({"n":#{prefix}00000000,"template":"§val§"})

      formatted = Gori::Pretty.format_request(
        "POST /x HTTP/1.1\r\nContent-Type: application/json\r\n\r\n", body
      ).not_nil!
      formatted.should contain(%("n": #{prefix}00000000))
      formatted.should contain(%("template": "§val§"))
    end

    it "preserves invalid UTF-8 bytes through request reindent" do
      body = Bytes[
        0x7b_u8, 0x22_u8, 0x61_u8, 0x22_u8, 0x3a_u8, 0x22_u8, 0xff_u8, 0x22_u8,
        0x2c_u8, 0x22_u8, 0x62_u8, 0x22_u8, 0x3a_u8, 0x31_u8, 0x7d_u8,
      ]
      formatted = Gori::Pretty.format_request(
        "POST /x HTTP/1.1\r\nContent-Type: application/json\r\n\r\n", String.new(body)
      ).not_nil!
      formatted.to_slice.should eq(Bytes[
        0x7b_u8, 0x0a_u8, 0x20_u8, 0x20_u8, 0x22_u8, 0x61_u8, 0x22_u8, 0x3a_u8,
        0x20_u8, 0x22_u8, 0xff_u8, 0x22_u8, 0x2c_u8, 0x0a_u8, 0x20_u8, 0x20_u8,
        0x22_u8, 0x62_u8, 0x22_u8, 0x3a_u8, 0x20_u8, 0x31_u8, 0x0a_u8, 0x7d_u8,
      ])
    end

    it "decodes Unicode escapes only on request and carries highlight ranges" do
      body = "{\"value\":\"\\u003c\\u200b\"}"
      raw = Gori::Pretty.format(head_ct("application/json"), body.to_slice).not_nil!
      String.new(raw.bytes).should contain("\\u003c\\u200b")
      raw.decoded_ranges.should be_empty

      decoded = Gori::Pretty.format(head_ct("application/json"), body.to_slice, decode_unicode: true).not_nil!
      String.new(decoded.bytes).should contain("<\u{200b}")
      decoded.note.should contain("\\u decoded (2 escapes)")
      decoded.decoded_ranges.should eq([{1, 12, 13}, {1, 13, 14}])
    end

    it "offers the decode count without pretty reflow" do
      body = "{ \"x\" : \"\\u003c\" }".to_slice
      Gori::Pretty.unicode_escape_count(head_ct("application/json"), body).should eq(1)
      Gori::Pretty.decode_unicode_json(head_ct("application/json"), body).not_nil!.bytes
        .should eq("{ \"x\" : \"<\" }".to_slice)
    end

    it "is a no-op on already-pretty JSON (idempotent → nil)" do
      r1 = pretty("application/json", %({"a":1})).not_nil!
      pretty("application/json", String.new(r1.bytes)).should be_nil
    end

    it "falls back to raw (nil) on malformed / trailing / binary / empty" do
      pretty("application/json", "{bad").should be_nil
      pretty("application/json", "{}{}").should be_nil
      pretty("application/json", Bytes[0xff, 0xfe, 0x00]).should be_nil
      pretty("application/json", "").should be_nil
    end

    it "guards deep-nesting DoS via JSON max_nesting" do
      pretty("application/json", "[" * 1000 + "]" * 1000).should be_nil
    end

    it "reflows a top-level array and no-ops a scalar (shared-parse path, non-object roots)" do
      arr = pretty("application/json", "[1,2,3]").not_nil!
      arr.kind.should be_nil
      text(arr).lines.size.should be > 1                # array pretty-printed, not GraphQL-hijacked
      pretty("application/json", "42").should be_nil    # scalar → already-"pretty" → nil
      pretty("application/json", %("hi")).should be_nil # string scalar → nil
    end
  end

  describe "GraphQL" do
    it "keeps JSON GraphQL envelopes as escaped JSON in the default pane" do
      body = %({"operationName":"Q","query":"query Q { me { id } }","variables":{"x":1}})
      res = pretty("application/json", body)
      res.not_nil!.kind.should be_nil
      t = text(res)
      t.should contain(%("operationName": "Q"))
      t.should contain("query Q { me { id } }")
      t.should contain(%("variables": {))
    end

    it "keeps JSON escape spellings in a GraphQL envelope" do
      body = %({"query":"query {\\n  me {\\n    id\\n  }\\n}"})
      text(pretty("application/json", body)).should contain(%(\\n))
    end

    it "plain JSON (no query field) routes to the JSON formatter (kind nil)" do
      pretty("application/json", %({"a":1,"b":2})).not_nil!.kind.should be_nil
    end

    it "does not hijack a REST body whose 'query' is not a GraphQL document" do
      # {"query":"shoes","page":2} must render as JSON (keeping page), not as GraphQL.
      res = pretty("application/json", %({"query":"shoes","page":2,"sort":"price"}))
      res.not_nil!.kind.should be_nil
      t = text(res)
      t.should contain("page")
      t.should contain("sort")
    end

    it "treats an empty query as JSON, not a blank GraphQL panel" do
      res = pretty("application/json", %({"query":""}))
      res.not_nil!.kind.should be_nil
      text(res).should contain(%("query"))
    end
  end

  describe "JWT" do
    it "decodes header/payload (signature not verified), kind :json" do
      res = pretty("text/plain", jwt_token)
      res.not_nil!.kind.should eq(:json)
      t = text(res)
      t.should contain("// header")
      t.should contain(%("alg": "HS256"))
      t.should contain("// payload")
      t.should contain("signature (not verified)")
    end

    it "ignores dotted words whose header is not JSON" do
      pretty("text/plain", "a.b.c").should be_nil
      pretty("text/plain", "not-a-jwt").should be_nil
    end
  end

  describe "XML / SOAP / SAML" do
    it "indents nested elements, balanced, kind nil" do
      res = pretty("application/xml", "<a><b>x</b></a>")
      res.not_nil!.kind.should be_nil
      text(res).should eq("<a>\n  <b>\n    x\n  </b>\n</a>")
    end

    it "preserves comments / CDATA / declarations verbatim" do
      t = text(pretty("text/xml", %(<?xml version="1.0"?><r><!--c--><![CDATA[a<b]]></r>)))
      t.should contain(%(<?xml version="1.0"?>))
      t.should contain("<!--c-->")
      t.should contain("<![CDATA[a<b]]>")
    end

    it "is quote-aware for '>' inside attribute values" do
      text(pretty("application/xml", %(<a t="x>y"><b/></a>))).should contain(%(<a t="x>y">))
    end

    it "falls back to raw (nil) on imbalance / unterminated" do
      pretty("application/xml", "<a><b></a>").should be_nil
      pretty("application/xml", "<a>").should be_nil
      pretty("application/xml", "<a").should be_nil
    end
  end

  describe "HTML" do
    it "breaks tag seams but never drops a byte" do
      t = text(pretty("text/html", "<div><p>hi</p></div>"))
      t.should contain("<div>")
      t.should contain("<p>hi</p>")
      # insert-only: stripping inserted whitespace recovers the original
      t.gsub(/\s+/, "").should eq("<div><p>hi</p></div>")
    end

    it "passes <script>/<pre> content through verbatim (no false tag seams)" do
      t = text(pretty("text/html", "<div><script>if(a<b){x()}</script></div>"))
      t.should contain("if(a<b){x()}")
    end

    it "does not end a <script> on a false-prefix close tag (</scriptlet>)" do
      # </scriptlet> must NOT be mistaken for </script>; the inner text stays verbatim.
      t = text(pretty("text/html", "<div><script>x</scriptlet>y</script></div>"))
      t.should contain("x</scriptlet>y")
    end

    it "treats void elements as self-closing" do
      pretty("text/html", "<ul><br><br></ul>").should_not be_nil
    end
  end

  describe "form-urlencoded" do
    it "decodes one field per line, kind :form" do
      res = pretty("application/x-www-form-urlencoded", "a=1&b=hello+world&c=%2F")
      res.not_nil!.kind.should eq(:form)
      text(res).should eq("a = 1\nb = hello world\nc = /")
    end

    it "shows a bare key with no value" do
      text(pretty("application/x-www-form-urlencoded", "flag&x=1")).should contain("flag =")
    end

    it "tolerates a trailing '&' without a spurious blank field" do
      res = pretty("application/x-www-form-urlencoded", "a=1&b=2&")
      text(res).should eq("a = 1\nb = 2")
      res.not_nil!.note.should contain("2 field")
    end
  end

  describe "multipart" do
    it "splits parts with headers + bodies, kind :text" do
      body = "--X\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\nhello\r\n" \
             "--X\r\nContent-Disposition: form-data; name=\"b\"\r\n\r\nworld\r\n--X--\r\n"
      res = pretty("multipart/form-data; boundary=X", body)
      res.not_nil!.kind.should eq(:text)
      t = text(res)
      t.should contain("part 1")
      t.should contain("part 2")
      t.should contain("hello")
      t.should contain("world")
    end

    it "falls back to raw (nil) without a boundary" do
      pretty("multipart/form-data", "whatever").should be_nil
    end

    it "reads a part that is all header lines in one pass" do
      started = Time.instant
      pretty("multipart/form-data; boundary=X", "--X\r\n" + "a:b\r\n" * 100_000).should be_nil
      (Time.instant - started).should be < 2.seconds
    end
  end

  describe "guards" do
    it "leaves oversize bodies raw (nil)" do
      big = "{\"a\":\"" + ("x" * (Gori::Pretty::MAX_PRETTY + 1)) + "\"}"
      pretty("application/json", big).should be_nil
    end

    it "returns nil for unknown content-types and missing content-type" do
      pretty("application/octet-stream", "\x00\x01").should be_nil
      Gori::Pretty.format(nil, %({"a":1}).to_slice).should be_nil
    end

    it "never mutates the input slice and returns a fresh slice (P7)" do
      body = %({"a":1}).to_slice
      orig = body.dup
      res = pretty("application/json", body).not_nil!
      body.should eq(orig)
      res.bytes.to_unsafe.should_not eq(body.to_unsafe)
    end
  end

  describe "format_request (marker-preserving pretty)" do
    it "restores every §…§ marker intact with ≥11 markers (no placeholder prefix-collision)" do
      head = "POST /x HTTP/1.1\r\nContent-Type: application/json"
      pairs = (0...12).map { |i| %("k#{i}":"§m#{i}§") }
      body = "{#{pairs.join(",")}}"
      out = Gori::Pretty.format_request(head, body)
      out.should_not be_nil
      formatted = out.not_nil!
      # Under the old ascending-order gsub, marker 10 became "§m1§0" (idx-1 placeholder
      # is a prefix of idx-10's). Every marker must survive verbatim.
      (0...12).each { |i| formatted.should contain("§m#{i}§") }
      formatted.lines.size.should be > 1 # actually reflowed
    end

    it "keeps an XML marker followed by a digit (`§id§0` was restored as marker 10)" do
      head = "POST /x HTTP/1.1\r\nContent-Type: application/xml"
      body = "<r><a>§u§</a><b>§id§0</b>#{(0...9).map { |k| "<c>§m#{k}§</c>" }.join}</r>"
      formatted = Gori::Pretty.format_request(head, body).not_nil!
      formatted.should contain("§id§0\n")
      (0...9).each { |k| formatted.should contain("§m#{k}§\n") }
    end

    it "refuses an XML body with invalid UTF-8 instead of writing back U+FFFD" do
      head = "POST /x HTTP/1.1\r\nContent-Type: application/xml"
      body = String.new(Bytes[0x3c, 0x61, 0x3e, 0x3c, 0x62, 0x3e, 0x58, 0xff, 0x59, 0x3c, 0x2f, 0x62, 0x3e, 0x3c, 0x2f, 0x61, 0x3e])
      Gori::Pretty.format_request(head, body).should be_nil
    end
  end

  # `format_request` is the ONE write-back consumer of `format`: both callers
  # (repeater_view/send.cr, fuzzer_view.cr) push its return value straight into the send editor
  # via `set_text` (which also clears undo). A display rendering that is not the body's own
  # grammar — the form field listing, the multipart part listing, the decoded JWT, the GraphQL
  # document — therefore replaces a sendable body with something un-sendable.
  describe "format_request — only renderings that stay the request's own grammar" do
    it "refuses the form-urlencoded field listing" do
      head = "POST /login HTTP/1.1\r\nHost: x\r\nContent-Type: application/x-www-form-urlencoded"
      Gori::Pretty.format_request(head, "user=admin&pass=secret%21").should be_nil
    end

    it "refuses the multipart part listing" do
      head = "POST /u HTTP/1.1\r\nHost: x\r\nContent-Type: multipart/form-data; boundary=X"
      Gori::Pretty.format_request(head, "--X\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\nhello\r\n--X--\r\n").should be_nil
    end

    it "refuses the decoded JWT" do
      head = "POST /t HTTP/1.1\r\nHost: x\r\nContent-Type: text/plain"
      Gori::Pretty.format_request(head, jwt_token).should be_nil
    end

    it "keeps the JSON envelope while reflowing whitespace only" do
      head = "POST /g HTTP/1.1\r\nHost: x\r\nContent-Type: application/json"
      body = "{\"query\":\"query Me { me { id } }\",\"query\":\"other\",\"n\":1E+05}"
      formatted = Gori::Pretty.format_request(head, body).not_nil!
      formatted.should contain("\"query\": \"query Me { me { id } }\"")
      formatted.should contain("\"query\": \"other\"")
      formatted.should contain("1E+05")
    end

    # Positive control: the guard must not be a blanket `return nil`.
    it "still formats the branches whose output re-parses as the same document" do
      json = "POST /x HTTP/1.1\r\nHost: x\r\nContent-Type: application/json"
      out = Gori::Pretty.format_request(json, %({"a":1,"b":[1,2]})).not_nil!
      out.should contain("\"b\": [")

      xml = "POST /x HTTP/1.1\r\nHost: x\r\nContent-Type: application/xml"
      Gori::Pretty.format_request(xml, "<a><b>1</b></a>").should_not be_nil
    end
  end

  # Pretty used to carry its OWN idea of what a GraphQL body is — a hand-rolled
  # `{"query": …}` object check — beside the decoded pane's. The two drifted exactly as
  # duplicated detectors do: a batched request was GraphQL to the pane and anonymous JSON to
  # the `p` toggle, on the same flow, on the same screen. It now asks `Gori::Graphql`.
  describe "GraphQL — one detector, shared with the decoded pane" do
    envelope = %({"operationName":"Me","variables":{"a":1},"query":"query Me { me { id } }"})

    it "keeps batch and persisted-query JSON envelopes in the default pane" do
      res = pretty("application/json", %([{"query":"{a}"},{"query":"{b}"}])).not_nil!
      res.note.should eq("pretty: json")
      text(res).should contain(%("query": "{a}"))
      text(res).should contain(%("query": "{b}"))

      res = pretty("application/json", %({"extensions":{"persistedQuery":{"sha256Hash":"h"}}})).not_nil!
      res.note.should eq("pretty: json")
    end

    it "renders a urlencoded GraphQL body as the document, not as anonymous fields" do
      res = pretty("application/x-www-form-urlencoded", "query=query+Me+%7B+me+%7D&variables=%7B%7D").not_nil!
      res.note.should eq("pretty: graphql (urlencoded)")
      res.kind.should eq(:graphql)
      text(res).should contain("query Me { me }")
    end

    it "still renders an ordinary form body as fields" do
      pretty("application/x-www-form-urlencoded", "user=a&pass=b").not_nil!.note.should contain("pretty: form")
    end

    it "finds an envelope hiding under a content-type that does not describe it" do
      # text/plain and a missing Content-Type are the two standard JSON-content-type filter
      # bypasses, and both were shown as raw bytes.
      pretty("text/plain", envelope).not_nil!.note.should eq("pretty: graphql (json)")
      Gori::Pretty.format("POST /g HTTP/1.1\r\n\r\n".to_slice, envelope.to_slice)
        .not_nil!.note.should eq("pretty: graphql (json)")
    end

    it "leaves an ordinary body under an unknown content-type alone (the sniff is anchored)" do
      pretty("text/plain", %({"page":2,"query":"shoes"})).should be_nil
      pretty("application/octet-stream", "just some text").should be_nil
    end

    it "keeps a REST JSON body on the plain JSON path" do
      pretty("application/json", %({"query":"shoes","page":2})).not_nil!.note.should eq("pretty: json")
    end

    # The gate is `MediaType.json?`, which is a permissive substring on "json" — so the vendor
    # spellings that carry ordinary JSON without a `+json` suffix still pretty-print. The
    # strict-suffix version dropped every `application/x-amz-json` body (all AWS API traffic),
    # which is the display half of the same "gori did not notice this is JSON" family.
    it "pretty-prints a vendor json type with no +json suffix (AWS)" do
      pretty("application/x-amz-json-1.1", %({"a":1,"b":[1,2]})).not_nil!.note.should eq("pretty: json")
    end
  end
  describe "native serialization" do
    # The sibling of the block below, and the one difference is the whole design: these four
    # formats have no content-type, so the dispatch is the bytes' own marker
    # (`Decoder::Serialized.sniff`) rather than a header. #1011.
    it "renders a Java stream carried as an ordinary binary body, and styles the pane as JSON" do
      r = Gori::Pretty.format(head_ct("application/octet-stream"), SerializedVectors::JAVA_HASHMAP).not_nil!
      r.note.should eq("decoded: java-serialized")
      r.kind.should eq(:json)
      String.new(r.bytes).should contain(%("$object": "java.util.HashMap"))
    end

    it "renders a serialized PHP body under the text/plain a PHP endpoint sends it as" do
      r = Gori::Pretty.format(head_ct("text/plain"), SerializedVectors::PHP_OBJECT).not_nil!
      r.note.should eq("decoded: php-serialized")
      String.new(r.bytes).should contain(%("$class": "MyClass"))
    end

    it "renders a pickle body, and a ViewState pasted as one" do
      Gori::Pretty.format(head_ct("application/octet-stream"), SerializedVectors::PICKLE_REDUCE)
        .not_nil!.note.should eq("decoded: python-pickle")
      Gori::Pretty.format(nil, SerializedVectors::VIEWSTATE_CLASSIC)
        .not_nil!.note.should eq("decoded: aspnet-viewstate")
    end

    it "leaves an ordinary body alone, whatever it opens with" do
      # nil = the caller shows what it would have shown anyway. A marker-driven sniff that
      # fires on ordinary traffic is worse than no sniff: it replaces the body an operator
      # came to read with a tree built out of something else.
      rng = Random.new(11)
      tail = Bytes.new(4_000) { rng.rand(256).to_u8 }
      Gori::Pretty.format(head_ct("application/octet-stream"),
        Bytes[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a] + tail).should be_nil
      Gori::Pretty.format(head_ct("text/plain"), "hello world, an ordinary page".to_slice).should be_nil
      # An HTML page that merely CONTAINS the shape still renders as HTML.
      Gori::Pretty.format(head_ct("text/html"), "<html><body>a:1:{}</body></html>".to_slice)
        .try(&.note).should_not eq("decoded: php-serialized")
      # A JSON body is still JSON — the sniff runs first, and has to decline it.
      Gori::Pretty.format(head_ct("application/json"), %({"a":1,"b":[1,2]}).to_slice)
        .not_nil!.note.should eq("pretty: json")
    end

    it "leaves a body whose marker is right and whose bytes are not" do
      Gori::Pretty.format(head_ct("application/octet-stream"),
        SerializedVectors::VIEWSTATE_CLASSIC + Bytes.new(300, 0x41_u8)).should be_nil
    end
  end

  describe "binary documents" do
    it "renders a MessagePack body as JSON, and styles the pane as JSON" do
      r = Gori::Pretty.format(head_ct("application/msgpack"), msgpack_body).not_nil!
      String.new(r.bytes).should contain(%("$bin": "//4="))
      r.note.should eq("decoded: msgpack")
      r.kind.should eq(:json) # the pane is showing JSON now, whatever the content-type says
    end

    it "renders a CBOR body, including the `+cbor` structured-syntax suffix" do
      Gori::Pretty.format(head_ct("application/cbor"), cbor_body).not_nil!.note.should eq("decoded: cbor")
      Gori::Pretty.format(head_ct("application/senml+cbor"), cbor_body).not_nil!.note.should eq("decoded: cbor")
    end

    it "says so when the document ends mid-value rather than pretending it is whole" do
      r = Gori::Pretty.format(head_ct("application/msgpack"), Bytes[0x93, 0x01, 0x02]).not_nil!
      r.note.should contain("partial")
      String.new(r.bytes).should contain("$partial") # the marker names WHERE it stopped
    end

    it "keeps a document's duplicate members instead of merging them away" do
      # The rendering used to be re-parsed to pretty-print it, and `JSON.parse` keeps the last
      # of two identical keys. A body deliberately built around which member a downstream
      # parser keeps is exactly the body an operator is looking at, and the pane silently
      # showed one of them while the headless projection showed both.
      dup = Bytes[0x82, 0xa1, 0x61, 0x01, 0xa1, 0x61, 0x02] # {"a": 1, "a": 2}
      text = String.new(Gori::Pretty.format(head_ct("application/msgpack"), dup).not_nil!.bytes)
      text.scan(/"a"/).size.should eq(2)
    end

    it "leaves a body raw when its bytes are not the document the content-type claims" do
      # nil = the caller shows the ordinary binary placeholder and the hex view. A reader with
      # no schema makes SOMETHING of any bytes, so the test cannot be "did it render" — it is
      # "did it get to the END of the body", which only a real document or a truncated one does.
      Gori::Pretty.format(head_ct("application/msgpack"), Bytes[0xc1, 0xc1]).should be_nil
      # A PNG of a size a PNG actually is. A dozen bytes cannot be told apart from a truncated
      # document — `0x89` opens a fixmap of 9 and runs out just as a cut-off body would — and
      # that residual is stated in `BinaryDocument::Rendering#describes?` rather than papered
      # over; at any real size the reader stops with bytes to go and the fallback holds.
      rng = Random.new(5)
      png = Bytes[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a] +
            Bytes.new(20_000) { rng.rand(256).to_u8 }
      Gori::Pretty.format(head_ct("application/msgpack"), png).should be_nil
      Gori::Pretty.format(head_ct("application/cbor"), png).should be_nil
      gz = Bytes[0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03]
      Gori::Pretty.format(head_ct("application/msgpack"), gz).should be_nil
      Gori::Pretty.format(head_ct("application/msgpack"), %({"a":1,"b":"hi"}).to_slice).should be_nil
      Gori::Pretty.format(head_ct("application/cbor"), "<html><body>x</body></html>".to_slice).should be_nil
    end

    it "still renders a body the capture cap cut short — the case that wears the same flag" do
      # Truncation and a lying header are both "incomplete". The one that is still this body is
      # the one the reader consumed ENTIRELY and wanted more of.
      cut = Bytes[0x82, 0xa1, 0x61, 0x01, 0xa1, 0x62] # {"a": 1, "b": <cut>
      r = Gori::Pretty.format(head_ct("application/msgpack"), cut).not_nil!
      String.new(r.bytes).should contain(%("a": 1))
      r.note.should contain("partial")
    end

    it "never formats a binary document in the REQUEST editor, whose buffer it replaces" do
      # `format_request`'s result is written back over the operator's request. The projection
      # cannot be re-encoded, so formatting one there would destroy the bytes they were about
      # to send — the one thing this codebase does not do to operator bytes.
      head = "POST /rpc HTTP/1.1\r\nContent-Type: application/msgpack\r\n"
      Gori::Pretty.format_request(head, String.new(msgpack_body)).should be_nil
      Gori::Pretty.format_request("POST /a HTTP/1.1\r\nContent-Type: application/cbor\r\n",
        String.new(cbor_body)).should be_nil
      # A JSON request body still formats, which is what the key is for.
      Gori::Pretty.format_request("POST /a HTTP/1.1\r\nContent-Type: application/json\r\n",
        %({"a":1})).should_not be_nil
    end

    it "does not dispatch on a content-type that merely mentions the word" do
      # Precision belongs to dispatch: handing an arbitrary body to a binary reader because
      # its type contained "cbor" would render whatever the reader made of unrelated bytes.
      Gori::Pretty.format(head_ct("text/plain; note=cbor"), cbor_body).should be_nil
      # A CBOR *sequence* is several documents; this reader takes one, and rendering the first
      # while dropping the rest is the silent-truncation shape.
      Gori::Pretty.format(head_ct("application/cbor-seq"), cbor_body).should be_nil
    end
  end
end

# Each tag reflows onto its own line indented up to MAX_DEPTH, ~170x the input for a run of
# `<a>`. The cap used to be checked on the joined result, after allocating all of it.
describe "Gori::Pretty markup output cap" do
  it "refuses an over-cap XML/HTML reflow before building it" do
    body = "<a>" * 340_000 # just under MAX_PRETTY
    %w[text/html text/xml].each do |ct|
      before = GC.stats.total_bytes
      pretty(ct, body).should be_nil
      (GC.stats.total_bytes - before).should be < 100_000_000
    end
  end
end

describe "Gori::Pretty.fold_h2_cookies" do
  it "folds an adjacent run of h2 cookie fields into one line (#1817)" do
    head = "GET / HTTP/2\r\nHost: a\r\ncookie: a=1\r\ncookie: b=2\r\ncookie: c=3\r\naccept: */*\r\n\r\n"
    String.new(Gori::Pretty.fold_h2_cookies(head.to_slice).not_nil!).should eq(
      "GET / HTTP/2\r\nHost: a\r\ncookie: a=1; b=2; c=3\r\naccept: */*\r\n\r\n")
  end

  it "leaves non-adjacent cookie fields where they are" do
    head = "GET / HTTP/2\r\ncookie: a=1\r\naccept: */*\r\ncookie: b=2\r\n\r\n"
    Gori::Pretty.fold_h2_cookies(head.to_slice).should be_nil
  end

  it "keeps an uppercase or look-alike name on its own line: malformed h2 is the payload" do
    ["Cookie: b=2", "coo\u212Aie: b=2"].each do |odd|
      head = "GET / HTTP/2\r\ncookie: a=1\r\n#{odd}\r\n\r\n"
      Gori::Pretty.fold_h2_cookies(head.to_slice).should be_nil
    end
  end

  it "joins values as captured: surrounding whitespace is malformed h2 and stays visible" do
    head = "GET / HTTP/2\r\ncookie: a=1 \r\ncookie:  b=2\r\n\r\n"
    String.new(Gori::Pretty.fold_h2_cookies(head.to_slice).not_nil!).should eq(
      "GET / HTTP/2\r\ncookie: a=1 ;  b=2\r\n\r\n")
  end

  # Copilot on #1818: appending to the accumulated line was quadratic, and this runs on the
  # shared scheduler (P6). 20k crumbs is ~2.4 GB of copying that way; linear is a few MB.
  it "folds a long run in linear allocation" do
    head = "GET / HTTP/2\r\n" + (0...20_000).map { |i| "cookie: c#{i}=1\r\n" }.join + "\r\n"
    before = GC.stats.total_bytes
    out = String.new(Gori::Pretty.fold_h2_cookies(head.to_slice).not_nil!)
    (GC.stats.total_bytes - before).should be < 50_000_000
    out.count("\n").should eq(3)
    out.should contain("c0=1; c1=1")
    out.should contain("c19999=1\r\n\r\n")
  end

  it "never invents a separator for an empty cookie field" do
    head = "GET / HTTP/2\r\ncookie: a=1\r\ncookie: \r\ncookie: b=2\r\n\r\n"
    Gori::Pretty.fold_h2_cookies(head.to_slice).should be_nil
  end

  it "does not fold a header that only starts with cookie" do
    head = "GET / HTTP/2\r\ncookie: a=1\r\ncookie2: b=2\r\n\r\n"
    Gori::Pretty.fold_h2_cookies(head.to_slice).should be_nil
  end
end
