require "uri"
require "../store/models"
require "../proxy/codec/body"
require "../proxy/codec/http1"
require "../discover/url"         # Url.default_port? — the scheme/port default predicate
require "../repeater/url_request" # UrlRequest.basic_auth — userinfo as curl sends it
require "./budget"
require "./pace"

module Gori
  module Import
    # Shared helpers for turning parsed import data into store DTOs.
    module Builder
      # `ws_messages` is the flow's captured WebSocket transcript, empty for everything that is
      # not a 101 — only `Import::Har` fills it in (from Chrome's `_webSocketMessages`, which
      # `Export::Har` writes), and only `Import.insert_all` reads it, writing it in the same
      # transaction as the flow it belongs to. A DEFAULTED field so the five other parsers and `Discover::Adapters`,
      # none of which describe a socket, construct a pair exactly as they did.
      record FlowPair, request : Store::CapturedRequest, response : Store::CapturedResponse?,
        ws_messages : Array(Store::ImportedWsMessage) = [] of Store::ImportedWsMessage

      MAX_DECLARED_SIZE = 1_i64 << 50 # 1 PiB, see `capped`

      # Bound a stored import body to the same ceiling live capture uses, so a HAR
      # with a huge (e.g. media/base64) body can't insert an arbitrarily large,
      # never-truncated BLOB straight into the DB. Returns {stored, truncated, true_size}.
      #
      # `declared_size` is the size the SOURCE says the body had on the wire — HAR's
      # `bodySize` / `content.size`, which `Export::Har` writes as the true size while the
      # file carries only the bytes gori captured. When it exceeds the bytes we actually
      # have, the body arrives already truncated and is stored that way: dropping the flag
      # would present a capture-capped body as complete one hop later, which is the whole
      # thing the export marking exists to prevent. Every other import source passes nil and
      # keeps its exact previous behaviour. A declared size past `MAX_DECLARED_SIZE` is not a
      # size anything sent, and near Int64::MAX it overflowed the head + body sums the store
      # takes on insert and on every read of the row; it is ignored like an absent one.
      def self.capped(body : Bytes?, declared_size : Int64? = nil) : {Bytes?, Bool, Int64?}
        return {nil, false, nil} unless body
        size = body.size.to_i64
        max = Settings.capture_max
        declared_size = nil if declared_size && declared_size > MAX_DECLARED_SIZE
        true_size = declared_size && declared_size > size ? declared_size : size
        return {body[0, max].dup, true, true_size} if body.size > max
        {body, true_size > size, true_size}
      end

      # Whether a timestamp parsed from an import file names an instant `Time` can hold. The
      # parsers accept an offset that carries a legal wall-clock date past either end of the
      # range (`9999-12-31T23:59:59-23:59` is year 10000 in UTC), and the resulting `created_at`
      # then raises in every `Time.unix` that reads it back — the TUI's Project tab did so before
      # its first frame, so the project could not be opened at all. An importer treats such a
      # stamp like an unparseable one.
      def self.representable?(time : Time) : Bool
        Time.unix(time.to_unix)
        true
      rescue ArgumentError
        false
      end

      # Add generated query parameters before a URL fragment: the query is part of the request
      # target, while a `#fragment` is not sent and must not swallow it.
      def self.append_query(url : String, query : String) : String
        return url if query.empty?

        if fragment_at = url.index('#')
          base = url[0...fragment_at]
          fragment = url[fragment_at..]
        else
          base = url
          fragment = ""
        end

        separator = base.includes?('?') ? '&' : '?'
        "#{base}#{separator}#{query}#{fragment}"
      end

      # A scheme is `scheme://` at the very START of the string (RFC 3986 §3.1); a
      # `://` later on (e.g. inside a query, `?next=http://x`) is NOT a scheme, so
      # match the leading scheme only — else a scheme-less endpoint carrying a URL in
      # its query was wrongly rejected as "missing scheme" and dropped from the import.
      # Case-insensitive (schemes are, RFC 3986 §3.1) so no per-URL `.downcase` allocation.
      LEADING_SCHEME = /\A[a-z][a-z0-9+.-]*:\/\//i
      HTTP_SCHEME    = /\Ahttps?:\/\//i

      # The OTHER shape of a non-http scheme: `scheme ":" path` with no `//` authority at all
      # (RFC 3986 §3) — `mailto:`, `tel:`, `data:`, `urn:`, `about:`. `Import::Urls` names
      # `mailto:` and `tel:` among the lines it skips and they were NOT skipped: LEADING_SCHEME
      # requires the `://`, so these fell through to the `"https://#{u}"` branch and became real
      # requests. `mailto:bob@example.com` imported as a `GET https://example.com/` — the
      # userinfo swallowing `mailto:bob` — counted as a successful import and offered to
      # History, the Sitemap and Scope as a target the operator never listed. A scraped URL
      # list is full of `mailto:` links, so this was the everyday case, not a corner.
      #
      # The `://` in LEADING_SCHEME is not gratuitous, which is why this is a second pattern
      # and not a relaxation of that one: `example.com:8080/p` is a scheme-LESS line every URL
      # list carries and it has a leading `token:` too. What tells them apart is what follows
      # the colon — a PORT (digits, then a path/query/fragment delimiter or the end) and
      # nothing else.
      SCHEME_NO_AUTHORITY = /\A[a-z][a-z0-9+.-]*:(?!\/\/)(?!\d*(?:[\/?#]|\z))/i

      # An `http:`/`https:` scheme whose `//` is short or missing (`http:/h.test/x`,
      # `https:h.test`). SCHEME_NO_AUTHORITY reads `http:/` as a `host:` with an empty port — the
      # shape `example.com:/p` legitimately has — so the line became `https://http:/h.test/x`, a
      # request to a host named `http`. No one names a host after the scheme, so it is a typo'd
      # URL: skip it, never guess the missing slash.
      HTTP_SCHEME_MANGLED = /\Ahttps?:(?!\/\/)/i

      # A raw control byte (CR, LF, other C0 or DEL) in the PATH or QUERY of an imported
      # URL is NOT rejected: it is the operator's own payload. Importing a HAR of a deliberately
      # CRLF-bearing request — a smuggling case — is exactly what a security-testing proxy is
      # for, so the entry is stored and replayed byte-exact, never sanitised (P7; DESIGN.md §7).
      # URI.parse copies a literal control byte verbatim into `path`/`query`, and `request_head`
      # writes the target onto the request line as-is, which faithfully reproduces the operator's
      # forged message on the wire — the point, not a defect. (Header/method/version smuggling is
      # a DIFFERENT boundary and keeps its own guards below; see HEADER_INJECT.)
      #
      # KNOWN GAP — NUL (0x00) is the one exception, and it is NOT byte-exact today. Crystal's
      # `URI.parse` truncates `path` and `query` at a NUL, so an imported
      # `http://h/nul\0byte` stores target `/nul` and the payload tail is silently lost — no
      # skip, no warning. CR and LF are unaffected and do round-trip verbatim as described
      # above. Verified against 0.2.0; `URI.parse("http://h/p?a=b\0c").query == "a=b"`. The same
      # round-trip truncates the wire target in the proxy's absolute-form rewrite
      # (`Proxy::Conn::ClientConn#resolve_forward` → `origin_form`), so a fix belongs with that
      # one, not here. Until then, do not read the paragraph above as covering NUL.

      # The HOST is the one place import still rejects malformed bytes, because there they
      # mean the string is not a URL at all — a parse failure, not a URL describing a malformed
      # request. URI.parse copies a reg-name authority into `host` VERBATIM without validating it,
      # so a `--urls`/HAR line like `not a url at all` becomes a stored "host" of literal spaces
      # instead of being skipped the way `ftp://…` and empty URLs already are. Userinfo, port and
      # the `://` sit outside `uri.host`, so what is left is a reg-name, an IPv4 literal, punycode,
      # or a BRACKETED IP literal — and nothing else. Reject anything else in `endpoint`, at the
      # same raise-to-skip point the scheme/shape checks use.
      #
      # This was a C0/space/DEL blacklist and that was far too narrow: `normalize_url` prepends
      # `https://` to ANY line, so feeding a JSON document to `--urls` (`gori run import --urls
      # cap.har`, the flag typo that actually happens) turned its punctuation into 120 stored
      # flows with hosts `{`, `},` and `],`, reported as a successful import, and polluted
      # History / Sitemap / scope with fabricated `https://{/` endpoints. A whitelist is the
      # right shape here: `}` and `{` are not the point, "a host is a narrow thing" is. RFC 3986
      # also permits sub-delims (`!$&'()*+,;=`) in a reg-name; they are excluded deliberately,
      # because no http(s) authority in the wild carries one and allowing `,` alone is what let
      # `],` through. `%` stays for percent-encoded IDN forms and `_` for the illegal-but-common
      # underscore label. Callers that want a BETTER message for a specific shape still check
      # first (`Vars.unresolved` for `{{baseUrl}}`, `Oas`/`Postman`/`Insomnia`); this is the
      # backstop, not their replacement.
      #
      # The reg-name half is `\p{L}\p{N}`, not `A-Za-z0-9`, because a host is not an ASCII
      # thing: `URI.parse` copies an IDN authority through in whatever form the source wrote
      # it, and gori CAPTURES and stores the Unicode form. An ASCII-only whitelist meant gori
      # could not read its own HAR export back — `https://쇼핑몰.한국/…` exported fine and
      # re-imported as a skipped, malformed entry, against `Export::Har`'s stated fixed point.
      # It cost the homograph cases too (`ѕhop.demo.test`, a Cyrillic dze), which are evidence
      # an operator imports a capture specifically to keep. The exclusions above are unchanged
      # and still do the work: `{`, `}`, `,`, `;` and space are neither a letter nor a digit.
      HOST_VALID = /\A(?:\[[A-Za-z0-9:.%_-]+\]|[\p{L}\p{N}._~%-]+)\z/

      def self.normalize_url(url : String) : String
        u = url.strip
        return u if u.starts_with?(HTTP_SCHEME)
        raise Gori::Error.new("invalid URL (malformed scheme): #{url}") if u.matches?(HTTP_SCHEME_MANGLED)
        if u.matches?(LEADING_SCHEME) || u.matches?(SCHEME_NO_AUTHORITY)
          # The scheme is there, just not one gori sends: say that, as `Wsdl` does.
          raise Gori::Error.new("invalid URL (#{u[0, u.index!(':')]}: is not a transport gori speaks): #{url}")
        end
        "https://#{u}"
      end

      def self.endpoint(url : String) : {String, String, Int32, String}
        uri = URI.parse(normalize_url(url))
        scheme = uri.scheme.not_nil!
        host = uri.host.presence || raise Gori::Error.new("URL missing host: #{url}")
        raise Gori::Error.new("invalid URL (bad host): #{url.inspect}") unless host.matches?(HOST_VALID)
        # URI.parse keeps the brackets on an IPv6 literal (`[::1]`); the CONNECT/tunnel path
        # stores the bare inner address (`::1`). Strip the brackets so an imported IPv6 target
        # matches that canonical bracket-free form and Scope host rules see ONE target, not two.
        host = host[1..-2] if host.starts_with?('[') && host.ends_with?(']')
        port = uri.port || (scheme == "https" ? 443 : 80)
        # `URI.parse` bounds a port only by Int32, so `:65536` or `:99999` parsed and was stored as
        # a target nothing can dial. Out of the TCP range is a parse failure, like the overflow.
        raise Gori::Error.new("invalid URL (port out of range): #{url.inspect}") unless (1..65_535).includes?(port)
        path = uri.path.presence || "/"
        target = uri.query ? "#{path}?#{uri.query}" : path
        {scheme, host, port, target}
      rescue URI::Error | ArgumentError | OverflowError
        # Import callers speak Gori::Error so one malformed URL skips its entry instead of
        # unwinding the whole collection. URI.parse raises OverflowError for a port that does
        # not fit Int32, rather than returning an invalid URI.
        raise Gori::Error.new("invalid URL (unparseable): #{url.inspect}")
      end

      # Headers are an ORDERED list of {name, value} pairs, not a map, so a repeated
      # header (Set-Cookie, Via, …) survives import as its own line — a Hash would
      # silently collapse duplicates to the last value.
      alias Headers = Array({String, String})

      # A raw CR/LF (or NUL) inside a header NAME or VALUE forges a message boundary once
      # the head is serialized here and later replayed byte-exact (Repeater): a HAR/OAS
      # value of `"a\r\nX-Injected: evil\r\n\r\nGET /admin HTTP/1.1"` would smuggle a whole
      # second request into the stored head. This guard still fires. Unlike the request
      # TARGET — deliberately permissive now, a control byte there being the operator's own
      # payload (see HOST_INVALID above and DESIGN.md §7) — header-boundary import was not
      # part of the #400 decision and stays rejected here, for every source that DESCRIBES a
      # request in parts (HAR, OpenAPI, URL lists, Postman, Insomnia) and has this Builder
      # serialize a head from them. `Import::Raw` — the Burp item path — is the deliberate
      # exception and does not pass through here at all: it stores the operator's own wire
      # bytes byte-exact, where there is no boundary to forge because the bytes ARE the
      # message. Do not "fix" that inconsistency by routing Raw through Builder; it would
      # destroy the hand-forged requests that are the whole reason to import from Burp.
      # Reject the entry
      # at the SAME point (a raise here is caught by every import parser's per-entry rescue,
      # dropping the bad entry exactly like a bad host). Only CR/LF/NUL: a header VALUE may
      # legally contain a horizontal tab (RFC 7230 §3.2 field-value), so bytes that merely
      # break a value without forging a boundary are left alone.
      #
      # A byte SET and not a Regex, and there is deliberately no Regex spelling of it left to
      # reach for. A header value a THIRD-PARTY HAR recorded (Chrome, Burp) can carry a raw
      # obs-text octet — RFC 7230 field-value is VCHAR / obs-text %x80-FF, and a Latin-1
      # filename in a `Content-Disposition` is the everyday one — and PCRE2 raises
      # `ArgumentError: UTF-8 error` on an invalid-UTF-8 subject rather than not matching.
      # Every import parser's bare per-entry rescue caught that and dropped the entry SILENTLY,
      # so an obs-text header cost the whole flow. The `scrub` in `Issues::Export.json` names
      # the same hazard from the writing side. These three are ASCII, so `inject_bytes?` answers exactly
      # the same question for every subject and cannot raise; the bytes are never sanitised,
      # only rejected.
      HEADER_INJECT = StaticArray[0x0d_u8, 0x0a_u8, 0x00_u8]

      # Whether `s` carries any of them. The one home for the question — matching
      # HEADER_INJECT with a Regex is what raised, so it is not expressible any more.
      def self.inject_bytes?(s : String) : Bool
        s.each_byte { |b| return true if HEADER_INJECT.includes?(b) }
        false
      end

      # Reject any header whose name/value could forge a message boundary (see HEADER_INJECT).
      def self.reject_header_injection!(headers : Headers) : Nil
        headers.each do |k, v|
          raise Gori::Error.new("invalid header (control character): #{k.inspect}") if inject_bytes?(k) || inject_bytes?(v)
        end
      end

      # A start-line scalar (method / statusText reason / HTTP version) that reaches the
      # request/status line: same boundary-forging risk as a header, so reject the same
      # CR/LF/NUL bytes. (`host` is cleaned by HOST_INVALID; `target` is intentionally NOT —
      # a control byte there is the operator's payload, replayed byte-exact. See DESIGN.md §7.)
      def self.reject_inject!(field : String, label : String) : Nil
        raise Gori::Error.new("invalid #{label} (control character): #{field.inspect}") if inject_bytes?(field)
      end

      # The `Host` header value for a stored request, per RFC 7230 §5.4.
      #
      # Takes scheme/host/port rather than a pre-built string so a new caller CANNOT forget the
      # port half — that is exactly how it went missing. §5.4 REQUIRES the port whenever it is
      # not the scheme's default, and synthesizing the line from `uri.host` alone silently
      # dropped it: `http://h:8099/p` was stored — and REPLAYED — as `Host: h`, so a
      # name/port-routing origin saw a different request than the one imported, and two imports
      # differing only in port became indistinguishable by Host.
      #
      # An IPv6 literal must be bracketed (`Host: [::1]`); a reg-name/IPv4 host never contains
      # `:`, since userinfo and port live outside `uri.host`. `endpoint` hands us a bracket-free
      # host (matching the CONNECT path), but the `starts_with?('[')` guard is kept anyway so an
      # already-bracketed host cannot double-bracket to `[[::1]]` — the same guard every sibling
      # carries (`store/models.cr:107`, `repeater/h2_engine.cr:300`, `proxy/upstream.cr:206`).
      #
      # NOTE: other places build this same authority and do not all agree — `store/models.cr`,
      # `repeater/h2_engine.cr` and `proxy/upstream.cr` bracket; `mcp/request_builder.cr:90` and
      # `discover/engine.cr:187` still do not. The repeater pair that used to be wrong here is
      # now one home, `Repeater::FlowRequest.authority`.
      #
      # This does NOT delegate to that one, deliberately: it is ws/wss-aware, and import speaks
      # only http/https (`normalize_url`), so `Discover::Url.default_port?` is the right
      # predicate here and reaching into `Repeater` from `Import` would be the wrong dependency
      # for no behavioural gain. The remaining MCP/discover copies want their own change.
      def self.host_header(scheme : String, host : String, port : Int32) : String
        authority = host.includes?(':') && !host.starts_with?('[') ? "[#{host}]" : host
        Discover::Url.default_port?(scheme, port) ? authority : "#{authority}:#{port}"
      end

      def self.request_head(method : String, target : String, http_version : String,
                            scheme : String, host : String, port : Int32, headers : Headers,
                            body : Bytes?, content_length : Int64? = nil,
                            truncated : Bool = false, frame_body : Bool = true) : Bytes
        reject_inject!(method, "method")
        reject_inject!(http_version, "HTTP version")
        # `host` reaches the Host line, so it forges a message boundary the same way a header
        # value would. `endpoint`'s HOST_INVALID already covers both internal callers, but this
        # is a public serializer taking a caller-supplied host, so guard it here too rather than
        # leave the one field on the start of the head unchecked.
        reject_inject!(host, "host")
        reject_header_injection!(headers)
        # P7, and DESIGN.md §7 by name: when the source RECORDED a `Host`, those are the
        # OPERATOR's bytes and go out verbatim — order kept, duplicates kept. §7 lists "a
        # duplicate `Host`" among "the smuggling payloads an operator tests with, not corruption
        # to be repaired", and a deliberately mismatched Host is a Host-header attack the
        # operator is reproducing. Skipping the incoming line and synthesizing one silently
        # replaced both: a HAR recording `Host: evil.example` for `http://127.0.0.1:8098/p` was
        # stored — and replayed — as `Host: 127.0.0.1:8098`, so the recorded attack could not
        # reproduce. Synthesize ONLY when the source described no Host at all, which is the
        # `--urls` / OpenAPI case (they carry no headers). Safe because the scope gate judges the
        # host actually DIALLED (`Outbound.scope_url`), never this line.
        has_host = headers.any? { |(k, _)| k.compare("host", case_insensitive: true) == 0 }
        String.build do |b|
          # The METHOD goes on the start line in the case the source recorded it (P7), not
          # upcased. `Export::Har` deliberately writes `req.method` — "a lowercase or
          # non-standard method is the operator's" — and upcasing it here destroyed a
          # method-case bypass probe (`get /admin`) on the way back in, so gori's own HAR
          # round-trip could not carry the test case it had captured. `reject_inject!` above
          # already refuses the CR/LF/NUL that would forge a start line. The `flows.method`
          # projection column carries the same case, for the reason `pending_request` states.
          b << method << ' ' << target << ' ' << http_version << "\r\n"
          b << "Host: " << host_header(scheme, host, port) << "\r\n" unless has_host
          # One pass, allocation-free case-insensitive compares. Skip any incoming
          # Content-Length: the stored head must agree with the body we actually build and store,
          # but a HAR postData.params entry (no `text`) rebuilds a fresh urlencoded body whose
          # length differs from the original request's Content-Length. Keeping that header
          # verbatim left the stored request advertising the wrong length; re-emit one correct
          # Content-Length below from the true (pre-cap) body size.
          #
          # `content_length` overrides that when the source told us the body was longer than
          # the bytes it shipped (a capture-capped body in a gori-written HAR). A live capture
          # stores the ORIGIN's Content-Length beside a capped BLOB, so honouring the declared
          # size here is what makes a re-imported truncated flow match the captured one instead
          # of advertising the prefix length as the whole entity.
          #
          # NEITHER of those reasons applies when the source stated BOTH framings — see
          # `preserve_request_framing?`. There the source's framing lines are the payload, so
          # they go out in order and nothing is synthesized beside them.
          #
          # What gets re-emitted is `synthesized_length`'s answer, which is nil only when the
          # source described no length at all — a body is not the gate, since a source can state
          # a length and ship no entity.
          wire_chunked = wire_chunked?(headers, body, truncated)
          preserve_framing = preserve_request_framing?(headers)
          headers.each do |k, v|
            next if !preserve_framing && k.compare("content-length", case_insensitive: true) == 0
            next if !preserve_framing && !wire_chunked && transfer_encoding?(k)
            b << k << ": " << v << "\r\n"
          end
          # The verbatim-body suppression is scoped to a version that FRAMES its own body
          # without a `content-length` — HTTP/2 (and HTTP/3) carry the body in DATA frames
          # ended by END_STREAM, so a captured POST legitimately has neither header. HTTP/1.x
          # frames a body only by `Content-Length` or `Transfer-Encoding`, so a verbatim h1
          # body that stated NEITHER is not a fidelity case worth preserving — it is an
          # unframed request the origin cannot read, and one this builder still has to make
          # sendable. So `frame_body: false` only reaches `synthesized_length` under implicit
          # framing; otherwise a length is synthesized as it always was.
          frame = frame_body || !implicit_body_framing?(http_version)
          if !preserve_framing && !wire_chunked && (length = synthesized_length(headers, body, content_length, frame))
            b << "Content-Length: " << length << "\r\n"
          end
          b << "\r\n"
        end.to_slice
      end

      # Does this HTTP version frame a request body WITHOUT a `content-length` on the wire?
      # HTTP/2 and HTTP/3 do (DATA frames ended by END_STREAM); HTTP/1.x and HTTP/0.9 do not.
      # `Import::Har.normalize_http_version` folds every h2 spelling to `HTTP/2`, and h3 arrives
      # as `HTTP/3`, so a prefix test covers both.
      private def self.implicit_body_framing?(http_version : String) : Bool
        http_version.starts_with?("HTTP/2") || http_version.starts_with?("HTTP/3")
      end

      private def self.transfer_encoding?(name : String) : Bool
        name.compare("transfer-encoding", case_insensitive: true) == 0
      end

      # The Content-Length `request_head` writes beside the body it actually stored, or nil when
      # the source described no length at all. `declared` is the capture-cap override; otherwise
      # the stored body's own size. The bodiless arm is the case a body alone cannot answer: a
      # source that STATED a length and shipped no entity (`Export::Har` writes exactly that pair —
      # `Content-Length: 0` and no `postData` — for a captured request with an empty body) is
      # framed, and dropping the line turned gori's own HAR round trip of such a POST into a
      # request carrying no framing header. A bodiless source that stated nothing (`--urls`,
      # OpenAPI) still gets nothing.
      #
      # `frame_body` is the request side's version of the rule `response_head` states in prose:
      # never invent a Content-Length for a source that stated no framing at all, because an
      # HTTP/2 POST frames its body with DATA/END_STREAM and carries no `content-length` on the
      # wire — synthesizing one rewrote the operator's captured head (P7) and broke the
      # export→import fixed point, exactly the way inventing a phrase on a reason-less status line
      # did. It is `false` only for a body handed over VERBATIM (a HAR `postData.text`); a
      # CONSTRUCTED body — one this module rebuilt from parts (`postData.params`, an OpenAPI stub,
      # a Postman/Insomnia collection) — is ours to frame, so those callers keep the default and
      # still get a length.
      #
      # Two cases override `frame_body: false` and still emit a length, because there the head
      # would otherwise contradict or lose its own framing:
      #   * the source STATED a `Content-Length` — re-emit one, since the stored head must agree
      #     with the bytes and a capped or rebuilt body may differ from the entry's own header;
      #   * the source stated a `Transfer-Encoding` that this call is STRIPPING (a lying `chunked`
      #     over a body that is not chunked octets — `request_head` only reaches here when
      #     `!wire_chunked`), which is the same condition `response_head` frames a body under.
      # A source that stated NEITHER keeps no length — the pure h2 DATA-framed case. That case
      # holds even when the body was capped: a truncated HTTP/2 POST still carries `bodySize`
      # (`declared`) yet no `content-length`, so `declared` must not resurrect one on a head that
      # stated none — emitting it (worse, the full pre-cap size beside a prefix body) is the very
      # misframe `frame_body: false` exists to prevent. `declared` re-frames only a body the
      # source already framed (`stated`/`frame_body`/a stripped `Transfer-Encoding`).
      private def self.synthesized_length(headers : Headers, body : Bytes?, declared : Int64?,
                                          frame_body : Bool = true) : Int64?
        stated = headers.any? { |(k, _)| k.compare("content-length", case_insensitive: true) == 0 }
        if body
          return declared || body.size.to_i64 if stated || frame_body
          stripped_te = headers.any? { |(k, _)| transfer_encoding?(k) }
          return declared || body.size.to_i64 if stripped_te
          return nil
        end
        return declared if declared
        stated ? 0_i64 : nil
      end

      # Did the SOURCE state a `Content-Length` and a `Transfer-Encoding` on the same
      # message? That pair is the canonical request-smuggling primitive — the one shape
      # `Codec::Body.request_framing` refuses BY NAME on the live MITM path, which is
      # precisely why an operator imports a HAR carrying it.
      #
      # It is also the one framing this Builder could not express. `request_head` dropped
      # every incoming Content-Length and `wire_chunked?` then picked ONE framing, so a HAR
      # entry stating both imported as a well-formed TE-only request and was counted as a
      # clean import: gori silently rewrote the test case into a different, legal message.
      # (The same round trip through gori's OWN HAR writer lost it, so the format gori
      # writes could not carry the case gori had captured.) P7 and DESIGN.md §7 put the
      # illegal pair with "the smuggling payloads an operator tests with, not corruption to
      # be repaired", so when both are stated both survive, in wire order, and no
      # Content-Length is synthesized beside them.
      #
      # Note this is about what the SOURCE said, not about what the body is: a message
      # stating both is already illegal whichever framing the bytes back, so there is no
      # "repair" here that is not a rewrite. The single-framing cases are untouched and keep
      # `wire_chunked?`'s body-decides rule.
      private def self.both_framings?(headers : Headers) : Bool
        has_cl = false
        has_te = false
        headers.each do |(k, _)|
          has_cl = true if !has_cl && k.compare("content-length", case_insensitive: true) == 0
          has_te = true if !has_te && transfer_encoding?(k)
          return true if has_cl && has_te
        end
        false
      end

      # Preserve the framing bytes the source supplied when they describe a probe gori cannot
      # safely rewrite: CL+TE, multiple Content-Length lines, or one line the shared HTTP/1
      # predicate refuses to canonicalize. A lone decimal Content-Length keeps the existing
      # body-derived rewrite behavior. Names are lstripped only to recognize an obs-folded
      # Content-Length; the shared predicate then refuses to rewrite its indented wire line.
      private def self.preserve_request_framing?(headers : Headers) : Bool
        content_lengths = 0
        has_transfer_encoding = false
        headers.each do |(name, value)|
          has_transfer_encoding = true if transfer_encoding?(name)
          next unless name.lstrip.compare("content-length", case_insensitive: true) == 0
          content_lengths += 1
          return true if content_lengths > 1
          return true unless Proxy::Codec::Http1.rewritable_length_header?("#{name}: #{value}")
        end
        content_lengths > 0 && has_transfer_encoding
      end

      # Whether this message is chunk-framed AS STORED — a `Transfer-Encoding` header AND a
      # body that really is chunked octets. Both halves are load-bearing, because the two
      # sources these builders serve disagree about the body and the headers cannot tell them
      # apart:
      #
      #   * a gori-written HAR carries the WIRE body (`export/har.cr` writes the wire form on
      #     purpose), so a chunked flow round-trips with its framing intact — and synthesizing
      #     a Content-Length beside the TE produced the CL+TE shape gori's own
      #     `Codec::Body.request_framing` REJECTS as illegal, out of a flow captured legally;
      #   * a browser / Charles / Postman HAR passes `transfer-encoding: chunked` through
      #     verbatim while `content.text` is the DECODED body. Trusting the header alone there
      #     stores a head declaring `Chunked` over a body that is not, which every consumer
      #     (Repeater replay, `gori run` reconstruct, re-export) then misframes — silently,
      #     where the CL+TE at least got refused loudly.
      #
      # So the BODY decides and the head is made to describe what is actually stored: keep the
      # TE when the bytes back it, otherwise drop the header and state the real length.
      #
      # `truncated` is the third case: a chunked body the SOURCE says was cut short (a gori
      # capture capped at `Settings.capture_max`, marked in the HAR by a `bodySize` larger
      # than the text it ships). Those octets can never reach a zero chunk, so the strict
      # walk called them "not chunked", dropped the Transfer-Encoding and stated a
      # Content-Length over raw chunk framing — the head-lies-about-body misframe this
      # predicate exists to prevent, in the one case it did not cover. When the source has
      # already told us the bytes are a PREFIX, a clean walk that simply runs out is the
      # right answer.
      private def self.wire_chunked?(headers : Headers, body : Bytes?, truncated : Bool = false) : Bool
        return false unless body
        headers.any? { |(k, _)| transfer_encoding?(k) } && chunk_framed?(body, truncated)
      end

      # A strict walk: `<hex-size>[;ext]CRLF <size octets> CRLF` repeated, ending at a zero
      # chunk, consuming the WHOLE slice. Deliberately stricter than
      # `ContentDecode.dechunk` (which is lenient by design, for a display projection): here a
      # false positive would keep a `Transfer-Encoding` over a body that is not chunked, which
      # is the misframe this is written to prevent. Real decoded content parsing cleanly as
      # complete chunk framing is not a case that occurs.
      #
      # `truncated`: the walk may run OUT of bytes (an unfinished size line, or a chunk whose
      # data is cut short) and still be chunk framing, but only after at least one whole
      # chunk has been consumed — a body that is not chunked at all fails on its very first
      # line and must keep failing. Malformation is still malformation: a chunk that ends on
      # something other than CRLF is rejected either way.
      private def self.chunk_framed?(body : Bytes, truncated : Bool = false) : Bool
        pos = 0
        loop do
          size, pos = chunk_size(body, pos) || return truncated && pos > 0
          return pos == body.size || trailer_only?(body, pos) if size == 0
          # Bounds-check by SUBTRACTION, never `pos + size + 2`: `chunk_size` accepts any hex
          # up to Int32::MAX, so a size line of `7fffffff` — a canonical chunk-size-overflow
          # smuggling payload, exactly what an operator imports a HAR to preserve — made that
          # checked Int32 add raise OverflowError, and the per-entry rescue in `Import::Har`
          # turned gori's own arithmetic into a silently skipped entry. `Codec::Body
          # .chunked_complete?` already states the rule: a chunk declaring more data than is
          # here is unprovable framing, so say so rather than overflow.
          return truncated && pos > 0 if size > body.size - pos - 2
          return false unless body[pos + size] == 0x0d_u8 && body[pos + size + 1] == 0x0a_u8
          pos += size + 2
        end
      end

      # {declared size, offset past the CRLF} for the chunk-size line at `pos`, or nil when it
      # is not one. `<hex>[;ext]CRLF` — the CR is required here even though `ContentDecode`
      # tolerates a bare LF, because a lenient read is what would let a decoded body pass.
      private def self.chunk_size(body : Bytes, pos : Int32) : {Int32, Int32}?
        eol = body.index(0x0a_u8, pos)
        return nil unless eol && eol > pos && body[eol - 1] == 0x0d_u8
        line = String.new(body[pos, eol - 1 - pos])
        hex = line.index(';').try { |i| line[0...i] } || line
        return nil if hex.empty? || !hex.each_char.all?(&.to_i?(16))
        size = hex.to_i?(base: 16)
        return nil unless size && size >= 0
        {size, eol + 1}
      end

      # After the terminating zero chunk a message may carry TRAILER FIELDS and must end with
      # a blank line. The first version accepted only a bare CRLF, which the name already
      # contradicted — and it dropped the Transfer-Encoding off every trailered message
      # (`grpc-status` / `grpc-message` on gRPC and gRPC-web over h1, anything declared via
      # `Trailer:`), re-framing raw chunk octets as a plain entity. That is the very
      # head-lies-about-body shape this walker exists to prevent, inverted.
      #
      # `name: value CRLF` repeated, then the terminating CRLF. Deliberately strict — a bare
      # LF, a missing colon or trailing garbage all mean the bytes were not really a chunked
      # message, and a false positive here keeps a TE over a body that is not chunked.
      private def self.trailer_only?(body : Bytes, pos : Int32) : Bool
        loop do
          return false if pos >= body.size
          eol = body.index(0x0a_u8, pos)
          return false unless eol && eol > pos && body[eol - 1] == 0x0d_u8
          line_len = eol - 1 - pos
          return eol + 1 == body.size if line_len == 0 # the terminating blank line
          colon = body[pos, line_len].index(0x3a_u8)
          return false unless colon && colon > 0
          pos = eol + 1
        end
      end

      def self.response_head(http_version : String, status : Int32, reason : String,
                             headers : Headers, body : Bytes?, truncated : Bool = false) : Bytes
        reject_inject!(http_version, "HTTP version")
        reject_inject!(reason, "reason phrase")
        reject_header_injection!(headers)
        String.build do |b|
          # HTTP/2 status lines carry no reason phrase on the wire; inventing "OK" (or a
          # trailing space after an empty reason) broke the export→import fixed point for
          # every h2 flow. Omit the phrase when empty rather than force a space.
          if reason.empty?
            b << http_version << ' ' << status << "\r\n"
          else
            b << http_version << ' ' << status << ' ' << reason << "\r\n"
          end
          wire_chunked = wire_chunked?(headers, body, truncated)
          # A response stating both framings keeps both, for the reason `both_framings?`
          # gives: the pair is the operator's evidence, and a response desync is the same
          # primitive read from the other end.
          both = both_framings?(headers)
          # The same body-decides rule for `Content-Encoding`: a browser HAR keeps
          # `content-encoding: gzip` and the compressed `content-length` beside a DECODED
          # `content.text`, so every compressed entry failed to decode on every surface. Only a
          # body that provably is not in the stated coding loses the header (and the length that
          # measured the encoded entity); gori's own export ships the wire bytes, which decode.
          lying_ce = content_coding_lies?(headers, body, truncated, wire_chunked)
          kept_cl, stripped = response_fields(b, headers, drop_te: !both && !wire_chunked,
            drop_ce: lying_ce, drop_cl: lying_ce && !both)
          # Invent a Content-Length only when we stripped a lying Transfer-Encoding (decoded
          # body under a chunked header) or a length that measured a lying Content-Encoding, so
          # framing still matches the stored bytes. Never invent one for a source that stated no
          # framing at all — close-delimited, bodyless 304/204, and HTTP/2 DATA-framed heads
          # must stay without a fabricated CL (P7 / export→import fixed point). Incoming CL and
          # true chunked bodies are kept.
          if body && !kept_cl && !wire_chunked && stripped
            b << "Content-Length: " << body.size << "\r\n"
          end
          b << "\r\n"
        end.to_slice
      end

      # Write the response's header lines minus the dropped ones. {a Content-Length was kept,
      # a framing line (Transfer-Encoding or Content-Length) was stated and is not trusted}.
      private def self.response_fields(b : String::Builder, headers : Headers, drop_te : Bool,
                                       drop_ce : Bool, drop_cl : Bool) : {Bool, Bool}
        kept_cl = false
        stripped = false
        headers.each do |k, v|
          te = transfer_encoding?(k)
          cl = k.compare("content-length", case_insensitive: true) == 0
          stripped = true if te || (cl && drop_cl)
          next if (te && drop_te) || (cl && drop_cl) || (drop_ce && content_encoding?(k))
          kept_cl ||= cl
          b << k << ": " << v << "\r\n"
        end
        {kept_cl, stripped}
      end

      private def self.content_encoding?(name : String) : Bool
        name.compare("content-encoding", case_insensitive: true) == 0
      end

      # Does `body` fail to decode under the `Content-Encoding` the headers state? Only a hard
      # decode error counts: an unsupported or not-built-in coding, or a stream that merely
      # stops early, is not proof the body was never encoded. A 1 KiB probe is enough to fail.
      private def self.content_coding_lies?(headers : Headers, body : Bytes?, truncated : Bool,
                                            wire_chunked : Bool) : Bool
        return false if body.nil? || truncated || headers.none? { |(k, _)| content_encoding?(k) }
        probe = String.build do |b|
          b << "HTTP/1.1 200\r\n"
          headers.each { |k, v| b << k << ": " << v << "\r\n" if content_encoding?(k) }
          b << "Transfer-Encoding: chunked\r\n" if wire_chunked
          b << "\r\n"
        end
        _, note, _ = Proxy::Codec::ContentDecode.decode_full(probe.to_slice, body, 1024)
        !!note.try(&.split(" · ").last.starts_with?("decode error"))
      end

      # `source` defaults to `Import` because that is what this builder is FOR — every parser in
      # this module reads a file someone else captured. It is still a parameter, because the
      # builder has one caller from outside the module (`Discover::Persist`, which synthesizes a
      # pair for a finding it fetched itself) and a crawl that filed itself under `import` would
      # be answering "did gori send this?" wrongly. The hard gate is one layer down:
      # `Store::CapturedRequest` takes `source` with NO default at all.
      def self.pending_request(created_at : Int64, url : String, method : String = "GET",
                               headers : Headers = Headers.new,
                               body : Bytes? = nil, http_version : String = "HTTP/1.1",
                               declared_body_size : Int64? = nil,
                               frame_body : Bool = true,
                               source : FlowSource::Kind = FlowSource::Kind::Import,
                               source_surface : FlowSource::Surface? = nil,
                               source_ref : String? = nil,
                               request_head_override : Bytes? = nil,
                               userinfo_auth : Bool = true) : FlowPair
        scheme, host, port, target = endpoint(url)
        if userinfo_auth && source.import? && request_head_override.nil?
          headers = with_userinfo_auth(url, headers)
        end
        stored, trunc, size = capped(body, declared_body_size)
        head = request_head_override || request_head(method, target, http_version, scheme, host, port, headers, body,
          trunc ? size : nil, trunc, frame_body)
        method, target = request_line_columns(request_head_override, method, target)
        # The `flows.method` COLUMN keeps the source's case too, matching live capture:
        # `FlowMapper.request` passes `req.method` straight through, and the consumers that
        # need a canonical form upcase at the comparison (`Authorize::Passive`, QL's
        # `upper(method) = ?`). Upcasing here made the two ingest paths disagree about the
        # same message and folded a method-case ACL bypass — `get /admin`, RFC 9110 §9.1
        # makes the method case-SENSITIVE — into the GET rows of every list view, which is
        # the finding itself. The start line already carried the case; the column, which is
        # what History renders, did not.
        req = Store::CapturedRequest.new(
          created_at: created_at, scheme: scheme, host: host, port: port,
          method: method, target: target, http_version: http_version,
          head: head, body: stored, body_truncated: trunc, body_size: size,
          source: source, source_surface: source_surface, source_ref: source_ref)
        FlowPair.new(req, nil)
      end

      # A request TEMPLATE whose URL carries `user:pass@` gets the Basic `Authorization` curl
      # would send for it, unless the source stated one (#1690): `import --curl` already did,
      # `--urls` dropped the credentials without a word. Only for an import's pending request —
      # a recorded exchange is what was sent (a HAR passes `userinfo_auth: false` even for an
      # entry with no response), and a Discover stub is a URL gori never authed.
      # The `@` test keeps the second parse off every URL that has no userinfo.
      private def self.with_userinfo_auth(url : String, headers : Headers) : Headers
        return headers unless url.includes?('@')
        return headers if headers.any? { |(k, _)| k.compare("authorization", case_insensitive: true) == 0 }
        auth = Repeater::UrlRequest.basic_auth(URI.parse(normalize_url(url))) || return headers
        headers + [{"Authorization", auth}]
      end

      # {method, target} columns for a stored head: off a raw override's own request line when
      # it frames (as `Import::Raw` does), else the given ones. Re-deriving the target from the
      # URL broke gori's own HAR round trip: an absolute-form `http://legacy.demo.test/status`
      # came back `/status`, and `OPTIONS *` came back `/*`. A malformed line keeps the URL's:
      # its split is not a target, and the export wrote the URL from the original column.
      private def self.request_line_columns(head : Bytes?, method : String, target : String) : {String, String}
        return {method, target} if head.nil? || head.empty?
        req = Proxy::Codec::Http1.parse_request_head(head)
        req.malformed? ? {method, target} : {req.method, req.target}
      end

      def self.complete_flow(created_at : Int64, url : String, method : String,
                             req_headers : Headers,
                             req_body : Bytes?, http_version : String,
                             status : Int32, reason : String,
                             resp_headers : Headers,
                             resp_body : Bytes?, content_type : String?,
                             duration_us : Int64?,
                             declared_req_body_size : Int64? = nil,
                             declared_resp_body_size : Int64? = nil,
                             connect_protocol : String? = nil,
                             resp_http_version : String? = nil,
                             frame_body : Bool = true,
                             source : FlowSource::Kind = FlowSource::Kind::Import,
                             source_surface : FlowSource::Surface? = nil,
                             source_ref : String? = nil,
                             request_head_override : Bytes? = nil,
                             response_head_override : Bytes? = nil) : FlowPair
        scheme, host, port, target = endpoint(url)
        req_stored, req_trunc, req_size = capped(req_body, declared_req_body_size)
        req_head = request_head_override || request_head(method, target, http_version, scheme, host, port, req_headers, req_body,
          req_trunc ? req_size : nil, req_trunc, frame_body)
        method, target = request_line_columns(request_head_override, method, target)
        # The RFC 8441 `:protocol` the importer recovered, when it could (V16). Threaded rather
        # than lifted off `req_head` here, so the decision about whether a given format's bytes
        # may be believed stays with the importer that read them — see `Import::Har`.
        req = Store::CapturedRequest.new(
          created_at: created_at, scheme: scheme, host: host, port: port,
          method: method, target: target, http_version: http_version,
          head: req_head, body: req_stored, body_truncated: req_trunc, body_size: req_size,
          connect_protocol: connect_protocol,
          source: source, source_surface: source_surface, source_ref: source_ref)
        # `response_head` keeps an incoming Content-Length verbatim, so a truncated response
        # already re-serializes with the origin's true length. A raw override is used only when
        # the source format carries a complete head. The response builder does need to KNOW the
        # body was cut short, though, or a capped chunked response
        # loses its Transfer-Encoding (`wire_chunked?`), so cap first and tell it.
        resp_stored, resp_trunc, resp_size = capped(resp_body, declared_resp_body_size)
        # The RESPONSE's own version when the source recorded one, falling back to the
        # request's. `Export::Har` writes `resp.version` for exactly this reason — an origin
        # answering HTTP/1.0 to an HTTP/1.1 request — and only half that round trip existed:
        # the reader reconstructed the status line from the REQUEST version, so gori read its
        # own export back with the response head rewritten, and 1.0 vs 1.1 is semantically
        # load-bearing (no default keep-alive). It also split the status line against the
        # phrase beside it, since `Import::Har` already decides "h2 has no reason phrase" off
        # the response's version: a HTTP/1.1 request answered over h2 came back as
        # `HTTP/1.1 200` with no phrase — the reason-less status line that is supposed to mean
        # the origin really sent one.
        resp_head = response_head_override || response_head(resp_http_version || http_version, status, reason,
          resp_headers, resp_body, resp_trunc)
        # Read off the head actually stored: `response_head` drops a coding the body disproves.
        content_encoding = Proxy::Codec::Http1.parse_response_head(resp_head).headers.get?("content-encoding")
        resp = Store::CapturedResponse.new(
          flow_id: 0, status: status, reason: reason.presence, content_type: content_type,
          content_encoding: content_encoding,
          head: resp_head, body: resp_stored, body_truncated: resp_trunc, body_size: resp_size,
          duration_us: duration_us, state: Store::FlowState::Complete)
        FlowPair.new(req, resp)
      end
    end
  end
end
