require "./ascii_bytes"

module Gori
  # The `Content-Type` of a message head, and the questions every body decoder asks of it.
  #
  # Five surfaces had grown their own copy of this scan — `Graphql`, `FormData`, `Pretty`,
  # `Mcp::Serialize` and `CLI::Run::History` — and they did not agree: two matched the header
  # name by taking the first 13 bytes (so `Content-Type:x` with no space still worked but a
  # leading space did not), three compared the pre-colon token case-insensitively, and only
  # some stopped at the blank line that ends the head. A decoder that reads the content type
  # differently from the decoder next to it is exactly how a body ends up parsed on one
  # surface and shown as an ordinary request on another, which is the whole failure this
  # module exists to remove. One scan, one spelling of "is this JSON", one place to fix.
  #
  # Parsing is deliberately lenient in the way HTTP is: the media TYPE is case-insensitive and
  # is folded, a PARAMETER value is not (a multipart `boundary=----X` and `boundary=----x`
  # delimit different bodies) so `of` hands back the original spelling and only `essence`
  # folds.
  module MediaType
    extend self

    # The `Content-Type` header VALUE — media type plus parameters, original case — or nil
    # when the head carries none. `scrub`bed: a head is read straight off the wire and a
    # hostile one is not guaranteed to be valid UTF-8.
    #
    # Two paths, one answer. `insert_one` reads this for EVERY captured flow on the Store
    # writer fiber, and the `String` scan below copied the whole head, scrubbed it and built a
    # `String` per line to find one header (4.9µs / 2.2 KB on a 14-header POST). A pure-ASCII
    # head — every real one — is walked as bytes instead (`AsciiBytes.each_head_field`, the
    # same line/chomp/colon/strip rules), allocating only the returned value. Any byte ≥ 0x80
    # takes the `String` scan verbatim, since `scrub`, Unicode `strip` and Unicode case
    # folding only differ there. `spec/media_type_spec.cr` holds the two to one answer.
    def of(head : Bytes?) : String?
      h = head || return nil
      return of_string(h) unless AsciiBytes.ascii_only?(h)
      AsciiBytes.each_head_field(h) do |na, nz, va, vz|
        return String.new(h[va, vz - va]) if AsciiBytes.range_eq_ci?(h, na, nz, CONTENT_TYPE)
      end
      nil
    end

    private CONTENT_TYPE = "content-type".to_slice

    private def of_string(h : Bytes) : String?
      String.new(h).scrub.each_line do |raw|
        line = raw.chomp
        break if line.empty? # the blank line ends the head — the body is not searched
        idx = line.index(':') || next
        next unless line[0, idx].strip.compare("content-type", case_insensitive: true) == 0
        return line[(idx + 1)..].strip
      end
      nil
    end

    # The media type alone, folded to lower case with the parameters dropped — the "essence"
    # a dispatch should switch on. `application/graphql+json; charset=utf-8` →
    # `application/graphql+json`. nil for a nil/blank value.
    #
    # Dispatching on this rather than on `starts_with?` is not a tidy-up: `application/graphql`
    # (the body IS the document) is a PREFIX of `application/graphql+json` and
    # `application/graphql-response+json` (the body is the ordinary JSON envelope), so a
    # prefix test routed two JSON envelopes into the raw-document parser and every GraphQL
    # request a spec-conformant client sent came out as an unparsed blob.
    def essence(value : String?) : String?
      v = value || return nil
      t = v.split(';', 2)[0].strip.downcase
      t.empty? ? nil : t
    end

    private JAVASCRIPT_TYPES = %w[
      application/javascript application/ecmascript application/x-javascript application/x-ecmascript
      text/javascript text/ecmascript text/x-javascript text/x-ecmascript
    ]

    # A declared HTML document, not an arbitrary Content-Type parameter that happens to contain
    # the word "html".
    def html_document?(value : String?) : Bool
      type = essence(value) || return false
      type == "text/html" || type == "application/xhtml+xml"
    end

    # A response a browser parses as markup: HTML, or any XML type (SVG, RSS, `+xml`), or one
    # that declares no type, which it sniffs.
    def markup?(value : String?) : Bool
      type = essence(value) || return true
      html_document?(type) || type == "text/xml" || type == "application/xml" || type.ends_with?("+xml")
    end

    # JavaScript media types accepted by browsers, compared as the parsed media type so profile
    # parameters on JSON or other documents cannot activate client-side JavaScript rules.
    def javascript?(value : String?) : Bool
      type = essence(value) || return false
      JAVASCRIPT_TYPES.includes?(type)
    end

    # A response format that carries JSON documents or JSON records. This is narrower than
    # `json?`, which is intentionally a permissive "worth trying to parse" check for readers.
    def json_document?(value : String?) : Bool
      type = essence(value) || return false
      return true if type == "application/json" || type == "text/json" || type == "application/json-seq"
      return true if type.ends_with?("+json")
      (type.starts_with?("application/x-") || type.starts_with?("text/x-")) && type.includes?("json")
    end

    def graphql_document?(value : String?) : Bool
      type = essence(value) || return false
      type == "application/graphql" || type.ends_with?("+graphql")
    end

    # `essence(of(head))` — the common pairing.
    def essence_of(head : Bytes?) : String?
      essence(of(head))
    end

    # Whether the type is worth handing to a JSON reader — the PERMISSIVE gate, deliberately
    # not the precise dispatch. `application/json`, every `+json` structured-syntax suffix
    # (`application/graphql+json`, `application/vnd.api+json`), `text/json`, AND the vendor
    # spellings that carry ordinary JSON without the suffix: AWS's `application/x-amz-json-1.1`,
    # `application/x-ndjson`, anything with `json` in the subtype. A substring match, because
    # the readers this gates (Pretty's pretty-print, the Highlighter's colouring, the
    # Minimizer's key extraction) all `JSON.parse` and fall back to raw on failure — so a false
    # positive costs one failed parse, while a false negative (the old strict-suffix test
    # dropped every `x-amz-json` body) loses the feature on a whole class of real API traffic.
    #
    # This is NOT the axis `Graphql.from_body` dispatches on: THAT needs `essence` and an
    # EXACT match, because `application/graphql` (a raw document) is a prefix of
    # `application/graphql+json` (a JSON envelope) and the two route to different parsers.
    # Precision belongs to dispatch; permissiveness belongs to "is it worth trying".
    def json?(value : String?) : Bool
      folded = value.try(&.downcase) || return false
      folded.includes?("json")
    end

    # Worth reading as `x-www-form-urlencoded` — PERMISSIVE like `json?`, a substring over the
    # folded value so a `; charset=` parameter or a comma-joined content type (a standard
    # parser-differential probe) still matches. The precise `essence == …` dispatch stays in
    # the callers that re-encode.
    def form_urlencoded?(value : String?) : Bool
      !!value.try(&.downcase.includes?("x-www-form-urlencoded"))
    end

    # A binary DOCUMENT format gori can render — MessagePack, CBOR or a DNS message. Precise, not permissive,
    # and that split is the same one `json?` documents: a permissive test is right for "is this
    # worth trying" (a failed JSON parse costs one parse) and wrong for DISPATCH, which is what
    # this is. Handing an arbitrary body to a binary reader because its content-type contained
    # the word would render whatever the reader made of unrelated bytes.
    #
    # `application/cbor-seq` (RFC 8742) deliberately does NOT match: a sequence is several
    # documents back to back, `Gori::Cbor` reads one, and rendering the first while dropping
    # the rest is exactly the silent-truncation shape this codebase keeps finding.
    def msgpack?(value : String?) : Bool
      e = essence(value) || return false
      e == "application/msgpack" || e == "application/x-msgpack" ||
        e == "application/vnd.msgpack" || e.ends_with?("+msgpack")
    end

    def cbor?(value : String?) : Bool
      e = essence(value) || return false
      e == "application/cbor" || e.ends_with?("+cbor")
    end

    # A DNS wire-format message, the body of a DNS-over-HTTPS exchange (RFC 8484). Not
    # `application/dns-json`, which is JSON already.
    def dns_message?(value : String?) : Bool
      essence(value) == "application/dns-message"
    end

    # :ditto: — any of them, for a caller that only has to decide whether the body is one.
    def binary_document?(value : String?) : Bool
      msgpack?(value) || cbor?(value) || dns_message?(value)
    end

    # Any `multipart/*` (the GraphQL upload spec and every ordinary file upload are
    # `multipart/form-data`; `multipart/mixed` carries an incremental-delivery response).
    def multipart?(value : String?) : Bool
      !!essence(value).try(&.starts_with?("multipart/"))
    end

    # A server push that replaces its own previous part and never ends (an MJPEG feed). Exact,
    # because the proxy reads this to decide a response must not be buffered. The byte test
    # comes first because the proxy asks this of every chunked response it streams, and
    # `essence` builds three strings (P6, the same reason `Sse.sse?` has one).
    def mixed_replace?(value : String?) : Bool
      v = value || return false
      AsciiBytes.contains_ci?(v.to_slice, "mixed-replace".to_slice) &&
        essence(v) == "multipart/x-mixed-replace"
    end

    # Content types whose body is a stream of messages rather than one entity: SSE, gRPC (and
    # gRPC-Web), Connect streaming, newline-delimited JSON, a `multipart/x-mixed-replace` push.
    # Matched as lowercase PREFIXES, so `application/grpc` covers `application/grpc-web+proto`
    # and `application/connect+` every codec. The list the body-rule and hold paths of both
    # transports ask (#1901). `H2::Extract#copies_body?` deliberately asks a narrower question:
    # it copies frames as they pass and stalls nothing, so it gives up only on SSE and
    # mixed-replace and still reads an NDJSON body that ends.
    MESSAGE_STREAMS = {"text/event-stream", "application/grpc", "application/connect+",
                       "application/x-ndjson", "application/ndjson", "multipart/x-mixed-replace"}

    # Newline-delimited JSON: the message stream with no envelope, so the one a declared length
    # turns back into an ordinary document.
    def ndjson?(value : String?) : Bool
      essence(value).in?("application/x-ndjson", "application/ndjson")
    end

    # Whether `value` names one of `MESSAGE_STREAMS`. Allocates (`downcase`), so it belongs
    # behind a rule or a hold and never on the path every response takes (P6).
    def message_stream?(value : String?) : Bool
      type = value.try(&.downcase) || return false
      MESSAGE_STREAMS.any? { |prefix| type.starts_with?(prefix) }
    end

    # `boundary=…` off a multipart Content-Type, quoted or bare. The parameter NAME is
    # case-insensitive; its VALUE is not.
    BOUNDARY_RE = /boundary\s*=\s*(?:"([^"]*)"|([^;\s]+))/i

    def boundary(value : String?) : String?
      # Total on purpose. `of` scrubs, but two probe callers hand us a header value read
      # straight off the wire (`Http1.parse_headers` builds values with a bare `String.new`,
      # and obs-text 0x80-0xFF is legal there), and PCRE RAISES on the first illegal byte
      # instead of not matching — which took out a whole flow's passive+active scan. Scrub the
      # SUBJECT the way secret_in_url and cors already do before their match. The boundary
      # grammar is ASCII, so every well-formed value comes back byte-identical.
      # `valid_encoding?` first rather than an unconditional `scrub`, the rule `Export::Har.text`
      # states and measures (~9µs against ~130µs on 40 KB): `scrub` returns `self` for a valid
      # string, but only after walking it.
      raw = value || return nil
      valid = raw.valid_encoding?
      m = BOUNDARY_RE.match(valid ? raw : raw.scrub) || return nil
      v = m[1]? || m[2]? || return nil
      return nil if v.empty?
      # The scrub is safe for FINDING the boundary and not for returning it. Every caller
      # (`Graphql.from_body`, twice) uses this string to split the captured body BYTES, so a
      # token whose own illegal octet became U+FFFD is a delimiter that appears nowhere in
      # them — worse than admitting there is none, because the caller would go looking. Gated
      # on the value being invalid in the first place, so a boundary that really does contain
      # U+FFFD (valid UTF-8, and legal in the token) still comes back.
      return nil if !valid && v.includes?(Char::REPLACEMENT)
      v
    end
  end
end
