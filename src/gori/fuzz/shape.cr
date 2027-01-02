require "html"
require "json"
require "uri"
require "../ascii_bytes"

module Gori
  module Fuzz
    # A compact RESPONSE-SHAPE fingerprint (issue #1351): two responses share a shape when an
    # operator reading them would call them "the same answer", whatever payload produced them.
    # It is what `Fuzz::Clusters` groups a run's rows by, so a 10,000-row sweep reads as the
    # handful of distinct answers it actually got.
    #
    # Computed ONCE, in `Matcher#build`, over the body that call already decoded (P6: never a
    # second decode) and bounded to the body's first `BODY_UNITS` normalized units. The key is
    # the response's outcome rather than its bytes:
    #
    #   * the outcome class — a response, or a failed send folded to a coarse `error_class`
    #     (raw error text names hosts, ports and timings, and would split every row);
    #   * status, gRPC status, the truncation flags, and (folded in by `Result#with_ws`) the
    #     WebSocket close code — each its own key part, so an error, a truncated body, a denied
    #     call or a policy close never reads as an ordinary short response;
    #   * the SET of response header names minus the ones that vary per response or with body
    #     size (`VOLATILE_HEADERS`), plus the normalized `Location` and `Content-Type` values;
    #   * the decoded body with the job's OWN payload bytes masked (so a reflected payload does
    #     not make every row its own shape) — as sent, and HTML-, percent- and JSON-escaped —
    #     digit runs, hex-ish and long random tokens collapsed, and whitespace runs folded.
    #
    # Deliberately NOT in the key: `length`, `words` and `lines`. A reflected payload moves all
    # three by its own size, which is exactly the split the masking exists to prevent — the
    # cluster reports their RANGE instead.
    #
    # FNV-1a 64 rather than `#hash`: Crystal's hasher is seeded per process, and this id is
    # persisted (`fuzz_results.shape`) and read back when a saved run is regrouped — always
    # against ids of the same run, never another's. `VERSION` is folded into every key, so a
    # bump changes every id rather than silently merging old rows with new ones.
    module Shape
      VERSION = 3_u8

      # How much of the decoded body the signature reads: its first `BODY_UNITS` NORMALIZED
      # units — a masked payload, a folded value, a word, a whitespace run or one punctuation
      # byte each count one — and never more than `BODY_RAW_MAX` raw bytes.
      #
      # Units, not bytes, because the cut has to land on the same CONTENT in two responses
      # that differ only by the payload they echo: a search page that echoes its query at the
      # top moves every later byte by the payload's length, so a raw-byte window ended at a
      # different place in the page for every payload (and split the one cluster it exists
      # to form). Whether the body continued past the window is folded in as one bit.
      #
      # `BODY_RAW_MAX` is the cost bound: the normalization is ~1.3 ns/byte on token-dense HTML
      # (`bench/fuzz_shape_bench.cr`), so a whole 8 MiB capture would cost milliseconds per
      # response. Only a body of long unbroken tokens reaches it before `BODY_UNITS`.
      BODY_UNITS   = 16_384
      BODY_RAW_MAX = 256 * 1024
      # A payload shorter than this is not masked: masking every `a` in a body would make two
      # identical bodies hash differently for the payloads `a` and `b`.
      MIN_NEEDLE   = 3
      private HTML_SPECIAL = StaticArray['&'.ord.to_u8, '<'.ord.to_u8, '>'.ord.to_u8, '"'.ord.to_u8, '\''.ord.to_u8]
      private JSON_SPECIAL = StaticArray['"'.ord.to_u8, '\\'.ord.to_u8, '<'.ord.to_u8, '>'.ord.to_u8, '&'.ord.to_u8]

      # Shared and never mutated: the default of `compute`, so a caller without a job pays no
      # allocation for it.
      NO_NEEDLES  = [] of Bytes
      MAX_NEEDLES = 32
      # A token (a run of ASCII letters and digits) that mixes in a digit and is at least this
      # long, or is all-hex with a digit, is an id/nonce/hash and collapses to one marker.
      TOKEN_MIN = 8
      # A letter-only token this long is a base64 or random blob, unless it reads as a name
      # (`name?`).
      LONG_TOKEN = 24
      # The random text of a base64 or base64url value (a nonce, a JWT, a csrf token) runs on
      # across the `+ / - _` in it, so those are judged as one run: at least this long, and no
      # longer than a token gets. Past that it is content, and compared as such.
      BLOB_MIN  =   20
      BLOB_MAX  = 2048
      private UUID_SIZE =   36

      private FNV_OFFSET = 0xcbf29ce484222325_u64
      private FNV_PRIME  =      0x100000001b3_u64

      # Markers folded in place of a masked span, mixed as two bytes behind a 0xff lead. A
      # literal 0xff body byte is mixed as 0xff 0x00, so no body can spell a marker.
      #
      # A number, an id-like token and a masked payload all fold to the SAME `MARK_VALUE`: a
      # random hex id is sometimes all digits (`1201083555725435` beside `5397ae9c4b977308`),
      # and an echoed id is masked at `420` but too short to mask at `42`. One marker per kind
      # split exactly those rows off into their own shape.
      private MARK_VALUE = 0x02_u8
      private MARK_SPACE = 0x04_u8

      # Header names whose PRESENCE varies per response, per cache state or with body size, and
      # so say nothing about which answer this was. Values of every header are excluded anyway.
      VOLATILE_HEADERS = %w[
        date age expires last-modified etag content-length transfer-encoding content-encoding
        connection keep-alive vary x-request-id x-correlation-id request-id x-amzn-requestid
        x-amz-request-id x-amz-id-2 x-amz-cf-id x-amz-cf-pop cf-ray cf-cache-status x-cache
        x-cache-hits x-served-by x-timer x-runtime x-response-time server-timing traceparent
        tracestate x-trace-id x-b3-traceid x-varnish via report-to nel
      ]

      private VOLATILE_HASHES   = VOLATILE_HEADERS.map { |n| name_hash(n.to_slice) }.to_set
      private LOCATION_HASH     = name_hash("location".to_slice)
      private CONTENT_TYPE_HASH = name_hash("content-type".to_slice)

      # The coarse class of a failed send. Raw error text quotes the host, port, a byte count or
      # a duration, so keying on it would give every row its own cluster.
      enum ErrorClass : UInt8
        Blocked
        Budget
        RedirectRefused
        Timeout
        Refused
        Dns
        Tls
        Reset
        Malformed
        Other

        def label : String
          to_s.underscore
        end
      end

      # Which words in a failed send's text put it in which class, checked in this order (a
      # "timed out" TLS handshake is a timeout, a "connection refused" one is refused).
      private ERROR_WORDS = [
        {ErrorClass::Blocked, {"blocked by"}},
        {ErrorClass::Budget, {"cap reached", "request budget"}},
        {ErrorClass::Timeout, {"timed out", "timeout"}},
        {ErrorClass::Refused, {"refused"}},
        {ErrorClass::Dns, {"resolve", "getaddrinfo", "name or service", "nodename", "dns"}},
        {ErrorClass::Tls, {"tls", "ssl", "certificate", "handshake"}},
        {ErrorClass::Reset, {"reset", "broken pipe", "closed", "eof", "no response"}},
        {ErrorClass::Malformed, {"malformed", "unparseable", "invalid"}},
      ]

      # Matched on wording, not on `Outbound.permanent_refusal?` / `CappedBackend::CAP_ERROR`:
      # this file is required by `Matcher`, which benches build without `Outbound` (it pulls in
      # the Store). `spec/fuzz/shape_spec.cr` pins both constants to their classes, so a reword
      # of either fails there rather than quietly reclassifying.
      def self.error_class(error : String?) : ErrorClass?
        return nil unless error
        return ErrorClass::RedirectRefused if error.starts_with?(REDIRECT_HOP_REFUSED)
        # A candidate the request-time macro did not send. Ahead of ERROR_WORDS: the sentence
        # embeds the step's own failure ("connection refused", "timed out"), and that must not
        # file an unsent row under a network class. The prefix is `RequestMacro::ERROR_PREFIX`;
        # this file cannot require that module (Matcher benches build without the store).
        # `spec/fuzz/shape_spec.cr` pins the two together.
        return ErrorClass::Other if error.starts_with?("macro:")
        e = error.downcase
        ERROR_WORDS.each do |(klass, words)|
          return klass if words.any? { |w| e.includes?(w) }
        end
        ErrorClass::Other
      end

      # The needles `compute` masks: each payload as generated, the bytes it was spliced into the
      # request as (a `¦chain` transforms them), and its HTML-escaped and percent-encoded forms
      # when those differ — the three ways a page usually echoes what it was sent. Slices of
      # buffers the job already holds, except the two encoded variants.
      def self.needles(job : Job) : Array(Bytes)
        list = Array(Bytes).new(job.payloads.size + job.payload_spans.size)
        # The position a sniper row varied goes first, in every spelling: the others hold the
        # template's values, which every row of the run has. In position order, a request with
        # more than `MAX_NEEDLES` of them left the one echo that differs per row unmasked.
        if pos = job.position
          job.payloads[pos]?.try { |payload| add_needle(list, payload.to_slice) }
          job.payload_spans[pos]?.try { |span| add_span_needle(list, job.bytes, span) }
          job.payloads[pos]?.try { |payload| add_escaped_needles(list, payload) }
        end
        # The bytes themselves next, so a many-position job that reaches `MAX_NEEDLES` drops an
        # escaped variant rather than what actually went on the wire.
        job.payloads.each { |payload| add_needle(list, payload.to_slice) }
        # A span is `{start, end}`, the shape `Template#render_spans` builds, not Crystal's
        # `(start, count)` slice: reading it as a count masked the payload plus whatever followed
        # it, and dropped any position in the back half of the request outright (#1422).
        job.payload_spans.each { |span| add_span_needle(list, job.bytes, span) }
        job.ws_frames.try &.each do |frame|
          frame.payload_spans.each { |span| add_span_needle(list, frame.payload, span) }
        end
        job.payloads.each_with_index { |payload, k| add_escaped_needles(list, payload) unless k == pos }
        # Longest first, so a payload and the longer escaped form containing it mask as one span.
        list.sort! { |a, b| b.size <=> a.size }
        list
      end

      # Built only when they can differ and there is room for them: the common payload is plain
      # text, and string allocations per response to learn that would be the fingerprint's whole
      # garbage.
      private def self.add_escaped_needles(list : Array(Bytes), payload : String) : Nil
        return if list.size >= MAX_NEEDLES || payload.bytesize < MIN_NEEDLE || !payload.valid_encoding?
        add_html_needles(list, payload)
        add_needle(list, URI.encode_www_form(payload, space_to_plus: false).to_slice) unless payload.to_slice.all? { |b| URI.unreserved?(b) }
        add_json_needles(list, payload)
      end

      # An HTML page echoes `<>&` one way and a quote several: `HTML.escape` writes `&#39;` and
      # `&quot;`, PHP's htmlspecialchars `&#039;`, Python's `html.escape` `&#x27;`, Go's
      # html/template `&#34;`, and XML-minded servers `&apos;`. A SQLi or XSS list puts a quote
      # in nearly every payload, so masking one spelling left every other server's echo split
      # into one cluster per payload.
      private def self.add_html_needles(list : Array(Bytes), payload : String) : Nil
        return unless payload.to_slice.any? { |b| HTML_SPECIAL.includes?(b) }
        base = HTML.escape(payload)
        add_needle(list, base.to_slice)
        return unless payload.includes?('\'') || payload.includes?('"')
        HTML_QUOTE_SPELLINGS.each do |(single, double)|
          add_needle(list, base.gsub("&#39;", single).gsub("&quot;", double).to_slice)
        end
      end

      # {`'`, `"`} as the servers above write them, beside `HTML.escape`'s own.
      private HTML_QUOTE_SPELLINGS = [{"&#039;", "&quot;"}, {"&#x27;", "&quot;"}, {"&#39;", "&#34;"}, {"&apos;", "&quot;"}]

      # A JSON API echoes a payload inside a string literal: `"` as `\"`, a control byte as
      # `\n`/`\u0001`, and — Go's `encoding/json`, among others — `<`, `>` and `&` as `\u003c`,
      # `\u003e` and `\u0026`. Both spellings, built only for a payload that has such a byte.
      private def self.add_json_needles(list : Array(Bytes), payload : String) : Nil
        return unless payload.to_slice.any? { |b| b < 0x20 || JSON_SPECIAL.includes?(b) }
        std = payload.to_json[1...-1]
        add_needle(list, std.to_slice) unless std == payload
        go = std.gsub('<', "\\u003c").gsub('>', "\\u003e").gsub('&', "\\u0026")
        add_needle(list, go.to_slice) unless go == std
      end

      private def self.add_span_needle(list : Array(Bytes), bytes : Bytes, span : {Int32, Int32}) : Nil
        start, stop = span
        add_needle(list, bytes[start, stop - start]) if 0 <= start < stop <= bytes.size
      end

      private def self.add_needle(list : Array(Bytes), bytes : Bytes) : Nil
        return if bytes.size < MIN_NEEDLE || list.size >= MAX_NEEDLES
        return if list.any? { |n| n == bytes }
        list << bytes
      end

      # `Matcher.count_metrics` over `body` with every needle occurrence counted as ONE
      # non-space byte: {length, words, lines} of the response as it would read had it echoed a
      # one-byte payload. `words`/`lines` are the caller's `count_metrics` of the same body, so
      # only the occurrences are walked. Needles are tried where `fold` tries them (wherever
      # a normalized unit can start, never inside a letter/digit token), so `--ac` and the shape
      # key agree on what counts as an echo. Whole body, no unit cap: these are compared.
      def self.masked_metrics(body : Bytes, needles : Array(Bytes), words : Int32,
                              lines : Int32) : {Int64, Int32, Int32}
        length = body.size.to_i64
        limit = body.size
        # Candidates by `memchr` on each needle's first byte (a payload's encoded forms mostly
        # share one): a byte-at-a-time walk of a 175 KB page cost more than the rest of `build`.
        firsts = needles.compact_map(&.first?).uniq!
        nexts = firsts.map { |fb| body.index(fb) || limit }
        prev_end = -1
        # The word the byte after the last occurrence no longer starts (it follows the mask now),
        # settled at the next occurrence unless that one begins right there and counts it itself.
        pending = 0
        i = 0
        loop do
          nexts.each_with_index { |n, j| nexts[j] = body.index(firsts[j], i) || limit if n < i }
          break if (i = nexts.min? || limit) >= limit
          unless len = echo_at(body, i, needles)
            i += 1
            next
          end
          stop = i + len
          words -= pending unless i == prev_end
          dw, nl = masked_counts(body, i, stop, i == prev_end)
          words += dw
          lines -= nl
          pending = starts_word?(body, stop) ? 1 : 0
          length -= len - 1
          prev_end = stop
          i = stop
        end
        {length, words - pending, lines}
      end

      # The needle occurrence at `i`, tried where `fold` tries one: where a unit can start.
      private def self.echo_at(body : Bytes, i : Int32, needles : Array(Bytes)) : Int32?
        cls = CLASS.to_unsafe
        return nil unless i == 0 || cls[body.unsafe_fetch(i - 1)] < C_DIGIT || cls[body.unsafe_fetch(i)] < C_DIGIT
        needle_at(body, i, body.size, needles)
      end

      # {word delta, newlines removed} when `body[i...stop]` becomes one non-space byte. The
      # byte after it is `masked_metrics`' `pending`; `after_mask` is an occurrence that begins
      # where the previous one ended, so what precedes it is a mask, not a space.
      private def self.masked_counts(body : Bytes, i : Int32, stop : Int32, after_mask : Bool) : {Int32, Int32}
        dw = 0
        nl = 0
        (i...stop).each do |k|
          c = body.unsafe_fetch(k)
          dw -= 1 if starts_word?(body, k)
          nl += 1 if c == 0x0a_u8
        end
        dw += 1 unless after_mask || (i > 0 && !space?(body.unsafe_fetch(i - 1)))
        {dw, nl}
      end

      # Whether the byte at `k` starts a word as `Matcher.count_metrics` counts them.
      private def self.starts_word?(body : Bytes, k : Int32) : Bool
        k < body.size && !space?(body.unsafe_fetch(k)) && (k == 0 || space?(body.unsafe_fetch(k - 1)))
      end

      # The fingerprint of one response. `body` is the DECODED body `Matcher#build` holds;
      # `head` the raw response head (status line + headers), empty for a failed send.
      # `unit_cap` is for a caller that has already capped the body and must compare all of it
      # (the probe traversal rule asks whether two pages are the same file, not the same answer).
      def self.compute(status : Int32?, grpc_status : Int32?, error : String?, incomplete : Bool,
                       timed_out : Bool, head : Bytes, body : Bytes,
                       needles : Array(Bytes) = NO_NEEDLES, unit_cap : Int32 = BODY_UNITS) : Int64
        key = status ? body_key(body, needles, unit_cap) : NO_BODY
        digest(status, grpc_status, error, incomplete, timed_out, head, key, needles)[0]
      end

      # {masked, unmasked}: the fingerprint of one response, and the one it has with nothing
      # masked. The two are equal when no needle occurred, and only a response that held one
      # pays the second pass. `Ids` turns the pair into the row's shape.
      def self.keys(status : Int32?, grpc_status : Int32?, error : String?, incomplete : Bool,
                    timed_out : Bool, head : Bytes, body : Bytes, needles : Array(Bytes)) : {Int64, Int64}
        keys(status, grpc_status, error, incomplete, timed_out, head,
          status ? body_keys(body, needles) : {NO_BODY, NO_BODY}, needles)
      end

      # `keys` over a body that was already read (`ResponsePage#keys`).
      def self.keys(status : Int32?, grpc_status : Int32?, error : String?, incomplete : Bool,
                    timed_out : Bool, head : Bytes, body : {BodyKey, BodyKey}, needles : Array(Bytes)) : {Int64, Int64}
        masked, hit = digest(status, grpc_status, error, incomplete, timed_out, head, body[0], needles)
        return {masked, masked} unless hit || body[0].hit
        {masked, digest(status, grpc_status, error, incomplete, timed_out, head, body[1], NO_NEEDLES)[0]}
      end

      # The body's part of a fingerprint: its digest, whether the window reached the body's end,
      # and whether a needle was masked in it.
      record BodyKey, value : UInt64, whole : Bool, hit : Bool do
        # Whether both read the same normalized text, to the end.
        def same_text?(other : BodyKey) : Bool
          whole && other.whole && value == other.value
        end
      end

      # A failed send's: it has no body to read.
      NO_BODY = BodyKey.new(0_u64, true, false)

      def self.body_key(body : Bytes, needles : Array(Bytes) = NO_NEEDLES, unit_cap : Int32 = BODY_UNITS) : BodyKey
        cut(fold(window(body), needles, unit_cap) { }, body)
      end

      # {masked, unmasked}, as `keys`.
      def self.body_keys(body : Bytes, needles : Array(Bytes)) : {BodyKey, BodyKey}
        masked = body_key(body, needles)
        {masked, masked.hit ? body_key(body) : masked}
      end

      # `key`, which read the `window` of `body`.
      protected def self.cut(key : BodyKey, body : Bytes) : BodyKey
        body.size > BODY_RAW_MAX ? key.copy_with(whole: false) : key
      end

      # What of `body` a key reads.
      def self.window(body : Bytes) : Bytes
        body.size > BODY_RAW_MAX ? body[0, BODY_RAW_MAX] : body
      end

      # The offset and size of each number and id-like token `body_key` folds, in order: the
      # spans of a page that a response may fill with a value of its own.
      def self.each_value(body : Bytes, needles : Array(Bytes), & : Int32, Int32 ->) : Nil
        fold(window(body), needles, BODY_UNITS) { |at, size| yield at, size }
      end

      # The fingerprint, and whether a needle was masked in the head.
      private def self.digest(status : Int32?, grpc_status : Int32?, error : String?, incomplete : Bool,
                              timed_out : Bool, head : Bytes, body : BodyKey, needles : Array(Bytes)) : {Int64, Bool}
        hit = false
        h = FNV_OFFSET
        h = mix(h, VERSION)
        h = mix(h, status ? 'R'.ord.to_u8 : 'E'.ord.to_u8)
        h = mix_i32(h, status || -1)
        h = mix(h, error_class(error).try(&.value) || 0xff_u8)
        h = mix(h, (incomplete ? 1_u8 : 0_u8) | (timed_out ? 2_u8 : 0_u8))
        h = mix_i32(h, grpc_status || -1)
        # A failed send has no response to describe; its class above is the whole shape.
        if status
          h, hit = mix_head(h, head, needles)
          h = mix(h, 'B'.ord.to_u8)
          h = mix_u64(h, body.value)
          h = mix(h, body.whole ? 1_u8 : 0_u8)
        end
        {h.to_i64!, hit}
      end

      # One run's shape ids, given out from each response's `keys` pair.
      #
      # The masked key alone cannot tell an echo from a word the page always had: the payload
      # `admin` masks the static "admin" of a page that echoes nothing, and that one row became
      # the rarest cluster of a run whose every response was byte-identical. So a row joins the
      # rows whose response was the same UNMASKED before it joins the ones that echo alike.
      #
      # Two rows share an id only when their unmasked keys are equal, or their masked keys are.
      # It is never transitive: with "Welcome admin" for the payload `admin`, for `foo` (a
      # fallback) and "Welcome guest" for `guest`, the first is the same response as the second
      # and the same echo as the third, and the second and third are different answers. So a
      # cluster stays all one response or all one echo, and the row that would break that starts
      # another. Which of the two the first row lands in depends on the order rows arrive.
      #
      # Holds one entry per id, at most `MAX`; past that a new response keeps its masked key.
      # Not fiber-safe by itself: `id` never yields, which is all a single-threaded run needs.
      class Ids
        MAX = 4096

        private class Group
          getter id : Int64
          getter masked : Int64
          # Every member had the same unmasked key / the same masked key. One always holds.
          property? one_response = true
          property? one_echo = true

          def initialize(@id, @masked)
          end
        end

        def initialize(@max : Int32 = MAX)
          @by_response = {} of Int64 => Group
          @by_echo = {} of Int64 => Group
          @size = 0
        end

        def id(masked : Int64, unmasked : Int64) : Int64
          if (g = @by_response[unmasked]?) && g.one_response?
            g.one_echo = false unless g.masked == masked
            return g.id
          end
          alike = @by_echo[masked]?
          if alike && alike.one_echo?
            alike.one_response = false
            return alike.id
          end
          # `alike` holds one response under several payloads now, so its id is not this echo's.
          id = alike ? Shape.next_id(alike.id) : masked
          return id if @size >= @max
          @size += 1
          @by_response[unmasked] = @by_echo[masked] = Group.new(id, masked)
          id
        end
      end

      # :nodoc:
      def self.next_id(id : Int64) : Int64
        mix(id.to_u64!, '+'.ord.to_u8).to_i64!
      end

      # Fold a WebSocket session's close code in. Applied by `Result#with_ws`, the one seam that
      # holds both the built row and the session outcome.
      def self.with_ws(shape : Int64?, close_code : Int32?, frames_in : Int32?) : Int64?
        return shape unless shape
        return shape if close_code.nil? && frames_in.nil?
        h = mix(shape.to_u64!, 'W'.ord.to_u8)
        mix_i32(h, close_code || -1).to_i64!
      end

      # The key for a row saved before shapes were recorded (a NULL `fuzz_results.shape`): only
      # the outcome and metric columns survive, so it is an approximation, and a distinct key
      # space (the high bit of the version byte) so it can never equal a real shape.
      def self.approximate(status : Int32?, grpc_status : Int32?, error : String?,
                           incomplete : Bool, timed_out : Bool, ws_close_code : Int32?,
                           words : Int32, lines : Int32) : Int64
        h = FNV_OFFSET
        h = mix(h, VERSION | 0x80_u8)
        h = mix_i32(h, status || -1)
        h = mix(h, error_class(error).try(&.value) || 0xff_u8)
        h = mix(h, (incomplete ? 1_u8 : 0_u8) | (timed_out ? 2_u8 : 0_u8))
        h = mix_i32(h, grpc_status || -1)
        h = mix_i32(h, ws_close_code || -1)
        h = mix_i32(h, words)
        h = mix_i32(h, lines)
        h.to_i64!
      end

      # The printed form of an id: 16 lowercase hex digits. The one spelling every surface uses.
      def self.hex(shape : Int64) : String
        shape.to_u64!.to_s(16).rjust(16, '0')
      end

      def self.parse_hex?(text : String) : Int64?
        t = text.strip.downcase
        return nil unless t.size == 16 && t.each_char.all?(&.hex?)
        t.to_u64(16).to_i64!
      rescue ArgumentError
        nil
      end

      # Header NAMES as a set (order-insensitive, duplicates once), minus the volatile ones,
      # plus the normalized values of the two headers whose value IS the answer's shape.
      private def self.mix_head(h : UInt64, head : Bytes, needles : Array(Bytes)) : {UInt64, Bool}
        seen = StaticArray(UInt64, 64).new(0_u64)
        count = 0
        location = Bytes.empty
        content_type = Bytes.empty
        start = 0
        first = true
        n = head.size
        while start < n
          stop = start
          while stop < n && head[stop] != 0x0a_u8
            stop += 1
          end
          line = head[start, stop - start]
          start = stop + 1
          if first
            first = false # the status line: its code is mixed on its own, the reason is prose
            next
          end
          colon = line.index(':'.ord.to_u8)
          next unless colon && colon > 0
          name = line[0, colon]
          nh = name_hash(name)
          next if VOLATILE_HASHES.includes?(nh)
          if nh == LOCATION_HASH
            location = trim(line[colon + 1, line.size - colon - 1])
          elsif nh == CONTENT_TYPE_HASH
            content_type = trim(line[colon + 1, line.size - colon - 1])
          end
          next if count >= seen.size || seen.to_slice[0, count].includes?(nh)
          seen[count] = nh
          count += 1
        end
        names = seen.to_slice[0, count]
        names.sort!
        h = mix(h, 'H'.ord.to_u8)
        names.each { |v| h = mix_u64(h, v) }
        in_location = fold(location, needles, Int32::MAX) { }
        h = mix_u64(mix(h, 'L'.ord.to_u8), in_location.value)
        in_type = fold(content_type, needles, Int32::MAX) { }
        h = mix_u64(mix(h, 'C'.ord.to_u8), in_type.value)
        {h, in_location.hit | in_type.hit}
      end

      # One pass over `bytes`: payload spans, digit runs, id-like tokens and
      # whitespace runs each fold to a marker; every other byte folds as itself. The normalized
      # stream goes through a `Sink`, which packs it eight bytes to a step — this runs over
      # up to `BODY_UNITS` units of every response. The key says whether it read to the end of
      # `bytes` (rather than stopping at `unit_cap`) and whether a needle was masked. Yields the
      # offset and size of each number or token it folded.
      #
      # `guide` is told where the pass stands after each kept word, and may move it on past
      # bytes whose folding is known (`PageFolds`).
      protected def self.fold(bytes : Bytes, needles : Array(Bytes), unit_cap : Int32, guide = Unguided.new, & : Int32, Int32 ->) : BodyKey
        limit = bytes.size
        units = 0
        hit = false
        first = NeedleBytes.new(needles)
        sink = Sink.new
        cls = CLASS.to_unsafe
        blobs = Blobs.new(bytes, limit, needles)
        i = 0
        i, units, sink = guide.advance(i, units, sink)
        while i < limit
          break if units >= unit_cap
          units += 1 # every branch below folds exactly one unit
          b = bytes.unsafe_fetch(i)
          c = cls[b]
          # Before the needle, which may stand inside the run.
          blob_stop = c >= C_JOIN ? blobs.stop_at(i) : 0
          if first.includes?(b) && (len = needle_at(bytes, i, limit, needles))
            sink.mark(MARK_VALUE)
            hit = true
            i += len
          elsif blob_stop > i
            sink.mark(MARK_VALUE)
            yield i, blob_stop - i
            i = blob_stop
          elsif c >= C_DIGIT
            j, kind, word = scan_token(bytes, i, limit, cls)
            if kind == 0_u8
              sink.word(word)
              # Not inside a run `blobs` has judged: what it knows of the rest is not in the sink.
              j, units, sink = guide.advance(j, units, sink) unless j < blobs.judged
            else
              sink.mark(kind)
              yield i, j - i
            end
            i = j
          elsif c == C_SPACE
            sink.mark(MARK_SPACE)
            i = space_end(bytes, i, limit, cls)
          else
            b == 0xff_u8 ? sink.mark(0x00_u8) : sink.put(b)
            i += 1
          end
        end
        guide.stopped(i)
        BodyKey.new(sink.finish, i >= limit, hit)
      end

      private def self.space_end(bytes : Bytes, i : Int32, limit : Int32, cls : Pointer(UInt8)) : Int32
        while i < limit && cls[bytes.unsafe_fetch(i)] == C_SPACE
          i += 1
        end
        i
      end

      # The `guide` of a pass that reads all of it.
      private struct Unguided
        @[AlwaysInline]
        def advance(i : Int32, units : Int32, sink : Sink) : {Int32, Int32, Sink}
          {i, units, sink}
        end

        def stopped(at : Int32) : Nil
        end
      end

      # The bytes a needle starts with.
      private struct NeedleBytes
        def initialize(needles : Array(Bytes))
          @bits = StaticArray(UInt64, 4).new(0_u64)
          needles.each do |needle|
            next if needle.empty?
            b = needle.unsafe_fetch(0)
            @bits.to_unsafe[b >> 6] |= 1_u64 << (b & 63)
          end
        end

        @[AlwaysInline]
        def includes?(b : UInt8) : Bool
          @bits.to_unsafe[b >> 6] & (1_u64 << (b & 63)) != 0
        end
      end

      # Byte classes for `fold`, one load per byte. Ordered so `>= C_DIGIT` is "part of a
      # token".
      private C_OTHER  = 0_u8
      private C_SPACE  = 1_u8
      private C_JOIN   = 2_u8 # what base64 and base64url hold beside letters and digits
      private C_DIGIT  = 3_u8
      private C_HEX    = 4_u8 # a-f / A-F
      private C_LETTER = 5_u8 # every other ASCII letter

      # A heap `Bytes`, not a StaticArray: `fold` holds its pointer, and a StaticArray
      # constant is a value — its `to_unsafe` would point into a temporary copy.
      private CLASS = begin
        t = Bytes.new(256, C_OTHER)
        {0x20, 0x09, 0x0a, 0x0d}.each { |b| t[b] = C_SPACE }
        "+/-_".each_byte { |b| t[b] = C_JOIN }
        ('0'.ord..'9'.ord).each { |b| t[b] = C_DIGIT }
        ('a'.ord..'z'.ord).each { |b| t[b] = C_LETTER }
        ('A'.ord..'Z'.ord).each { |b| t[b] = C_LETTER }
        ('a'.ord..'f'.ord).each { |b| t[b] = C_HEX }
        ('A'.ord..'F'.ord).each { |b| t[b] = C_HEX }
        t
      end

      # The normalized-text accumulator: eight bytes a step, each step one term of a polynomial
      # in `BASE`. So the hash of a text is put together from those of its parts, and a stretch
      # whose steps are known is added without reading it again (`splice`). A term is scrambled
      # first, or two words that differ in one bit would cancel against their neighbours.
      # Deterministic, never seeded.
      private struct Sink
        BASE  = 0x9e3779b97f4a7c15_u64
        SPICE = 0xd6e8feb86659fd93_u64

        getter hash = 0_u64
        getter steps = 0

        def initialize
          @acc = 0_u64
          @n = 0
        end

        @[AlwaysInline]
        def put(b : UInt8) : Nil
          @acc |= b.to_u64 << (@n << 3)
          @n += 1
          step if @n == 8
        end

        @[AlwaysInline]
        def mark(m : UInt8) : Nil
          put(0xff_u8)
          put(m)
        end

        # A whole word's hash as one step. The pending partial word is closed first (with its
        # count), so `td<` and `<td` cannot fold the same bytes in the same place.
        def word(w : UInt64) : Nil
          if @n > 0
            @acc |= @n.to_u64 << 59
            step
          end
          @acc = w | 1_u64 << 63
          step
        end

        # Take the steps another pass made between `from` and `to`. Both passes stand right after
        # a word, where no partial word is pending.
        def splice(from : PageMark, to : PageMark) : Nil
          power = 1_u64
          square = BASE
          left = to.steps - from.steps
          while left > 0
            power &*= square if left.odd?
            square &*= square
            left >>= 1
          end
          @hash = (@hash &- from.hash) &* power &+ to.hash
          @steps += to.steps - from.steps
        end

        # The trailing partial word carries its byte count, so `ab` and `ab\0` differ.
        def finish : UInt64
          @acc |= @n.to_u64 << 59
          step
          h = @hash ^ @steps
          h = (h ^ (h >> 32)) &* SPICE
          h = (h ^ (h >> 29)) &* BASE
          h ^ (h >> 32)
        end

        private def step : Nil
          term = @acc &* SPICE
          @hash = @hash &* BASE &+ (term ^ (term >> 32))
          @steps += 1
          @acc = 0_u64
          @n = 0
        end
      end

      # :nodoc:
      # Where a pass stood right after a kept word at `at`: the units folded and the sink's state.
      record PageMark, at : Int32, units : Int32, steps : Int32, hash : UInt64

      # One pass over the token at `i`: where it ends, and either the marker it folds to
      # (`MARK_VALUE`) or 0 with the hash of its normalized form — so a kept word costs one
      # sink step rather than one per letter.
      private def self.scan_token(bytes : Bytes, i : Int32, limit : Int32,
                                  cls : Pointer(UInt8)) : {Int32, UInt8, UInt64}
        j = i
        digit = false
        alpha = false
        hex = true
        in_digits = false
        t = 0x9ae16a3b2f90404f_u64
        while j < limit
          ch = bytes.unsafe_fetch(j)
          k = cls[ch]
          break if k < C_DIGIT
          if k == C_DIGIT
            digit = true
            # a digit run inside a word (`v2`, `item12`) folds like a bare number does
            t = t &* 31 &+ 0x100 unless in_digits
            in_digits = true
          else
            alpha = true
            hex &&= k == C_HEX
            in_digits = false
            t = t &* 31 &+ ch
          end
          j += 1
        end
        size = j - i
        return {j, MARK_VALUE, 0_u64} unless alpha
        if digit ? size >= TOKEN_MIN || (hex && size >= 4) : size >= LONG_TOKEN && !name?(bytes[i, size])
          return {j, MARK_VALUE, 0_u64}
        end
        {j, 0_u8, t ^ size.to_u64}
      end

      # The base64-like values of one body, asked for in its order.
      private struct Blobs
        @cls : Pointer(UInt8)
        @at = 0
        @stop = 0
        # How far the runs already judged go.
        getter judged = 0

        def initialize(@bytes : Bytes, @limit : Int32, @needles : Array(Bytes))
          @cls = CLASS.to_unsafe
        end

        # Where the value that starts at `i` ends, or 0. Only a run that is still going `BLOB_MIN`
        # bytes on can hold one, and it is judged once. Most words end before that, and three more
        # bytes between tell so without walking to the end of the word.
        @[AlwaysInline]
        def stop_at(i : Int32) : Int32
          if i >= @judged && i + BLOB_MIN <= @limit && joined?(i + BLOB_MIN - 1) &&
             joined?(i + 9) && joined?(i + 14) && joined?(i + 5)
            @at, @stop, @judged = find(i)
          end
          i == @at ? @stop : 0
        end

        @[AlwaysInline]
        private def joined?(at : Int32) : Bool
          @cls[@bytes.unsafe_fetch(at)] >= C_JOIN
        end

        # {where it starts, where it ends, where its run ends} of the value in the run of letters,
        # digits and `+ / - _` at `i`; {0, 0, run end} when there is none. The words around it are
        # not part of it: `/reset/<token>` and `/login/<token>` are two answers.
        private def find(i : Int32) : {Int32, Int32, Int32}
          run_end, likely = scan_run(i)
          none = {0, 0, run_end}
          return none unless likely
          run = @bytes[i, run_end - i]
          padded = padding?(run_end)
          found = !padded && Shape.path?(run) ? Shape.each_segment(run) { |at, stop| Shape.blob_in(run, at, stop) } : Shape.blob_in(run, 0, run.size)
          return none unless found
          at, stop = found
          # An echoed payload is masked by itself, whatever stands beside it in the run.
          return none if @needles.any? { |needle| masked?(needle, i + at, i + stop) }
          stop += i
          2.times { stop += 1 if padding?(stop) } if padded && stop == run_end
          {i + at, stop, {stop, run_end}.max}
        end

        # Where the run at `i` ends, and whether it is worth a look: the names of a page are in
        # lower case, and neither a random text nor a uuid.
        private def scan_run(i : Int32) : {Int32, Bool}
          run_end = i
          upper = false
          dashes = 0
          while run_end < @limit && (c = @cls[b = @bytes.unsafe_fetch(run_end)]) >= C_JOIN
            upper ||= c >= C_HEX && b & 0x20 == 0
            dashes += 1 if b == '-'.ord
            run_end += 1
          end
          size = run_end - i
          {run_end, size <= BLOB_MAX && (upper || (dashes >= 4 && size >= UUID_SIZE))}
        end

        # Whether `needle` is masked between the two, and does not merely occur: `400` in a uuid
        # that ends `...446655440000` is the page's own.
        private def masked?(needle : Bytes, from : Int32, to : Int32) : Bool
          while at = AsciiBytes.index(@bytes[0, to], needle, from)
            return true if Shape.whole_word?(@bytes, at, needle)
            from = at + 1
          end
          false
        end

        private def padding?(at : Int32) : Bool
          at < @limit && @bytes.unsafe_fetch(at) == '='.ord
        end
      end

      # Yields {start, end} of each stretch of `run` between slashes until the block answers one.
      protected def self.each_segment(run : Bytes, & : Int32, Int32 -> T?) : T? forall T
        at = 0
        while at <= run.size
          stop = run.index('/'.ord.to_u8, at) || run.size
          if found = yield at, stop
            return found
          end
          at = stop + 1
        end
      end

      # Whether the slashes of `run` divide the names of a path and are not base64's own: one of
      # those holds a word only by chance. Behind a leading slash a name may be short (`/u/`).
      protected def self.path?(run : Bytes) : Bool
        return false if run.includes?('+'.ord.to_u8) || !run.includes?('/'.ord.to_u8)
        rooted = run.unsafe_fetch(0) == '/'.ord
        !each_segment(run) do |at, stop|
          size = stop - at
          true if size < 3 ? rooted && size > 0 : word?(run[at, size])
        end.nil?
      end

      # {start, end} of the value in `run[at...stop]` without the words beside it.
      protected def self.blob_in(run : Bytes, at : Int32, stop : Int32) : {Int32, Int32}?
        at = past_words(run, at, stop)
        stop = before_words(run, at, stop)
        return nil if stop - at < BLOB_MIN
        text = run[at, stop - at]
        {at, stop} if random?(text) || uuid?(text)
      end

      # Five letters of one case are a word: fewer turn up at the end of a random run too often.
      private WORD_MIN = 5

      private def self.past_words(run : Bytes, at : Int32, stop : Int32) : Int32
        cls = CLASS.to_unsafe
        while stop - at >= BLOB_MIN
          from = cls[run.unsafe_fetch(at)] == C_JOIN ? at + 1 : at
          to = from
          while to < stop && cls[run.unsafe_fetch(to)] >= C_DIGIT
            to += 1
          end
          break unless to < stop && (to == from || (to - from >= WORD_MIN && word?(run[from, to - from])))
          at = to
        end
        at
      end

      private def self.before_words(run : Bytes, at : Int32, stop : Int32) : Int32
        cls = CLASS.to_unsafe
        while stop - at >= BLOB_MIN
          from = stop
          while from > at && cls[run.unsafe_fetch(from - 1)] >= C_DIGIT
            from -= 1
          end
          break unless from > at && stop - from >= WORD_MIN && word?(run[from, stop - from])
          stop = from - 1
        end
        stop
      end

      # Whether one piece of a run is a word rather than a stretch of random text: letters in one
      # case, a capital first or not.
      private def self.word?(piece : Bytes) : Bool
        lower = piece.unsafe_fetch(piece.size - 1).unsafe_chr.ascii_lowercase?
        piece.each_with_index do |b, k|
          c = b.unsafe_chr
          return false unless c.ascii_letter? && (c.ascii_lowercase? == lower || (k == 0 && lower))
        end
        true
      end

      # One uuid in seventeen has a group of four without a digit, which piece by piece is a word.
      private def self.uuid?(text : Bytes) : Bool
        text = text[1..] if text.unsafe_fetch(0) == '/'.ord
        text.size == UUID_SIZE && text.each_with_index.all? do |b, k|
          k.in?(8, 13, 18, 23) ? b == '-'.ord : b.unsafe_chr.hex?
        end
      end

      # Whether `text` reads as random: both cases, and changing between upper case, lower case
      # and digits as often as chance has it (0.62 of the time in base64). `LoginFormButton2`
      # changes at a third of its letters. Without a digit, which one nonce in forty has not, it
      # takes more. A hex id has one case and is `scan_token`'s, piece by piece.
      private def self.random?(text : Bytes) : Bool
        mix = Mix.new
        text.each { |b| mix.add(b) }
        mix.random?
      end

      # Whether a long run of letters is a name someone wrote. `UserNotConfirmedException` and
      # `UsernameNotFoundException` are two answers, and folded they were one.
      private def self.name?(letters : Bytes) : Bool
        mix = Mix.new
        letters.each { |b| mix.add(b) }
        mix.name?
      end

      # How letters and digits alternate in a text, and in each piece of it between joiners.
      private struct Mix
        LOWER = 1
        UPPER = 2
        DIGIT = 4
        # A piece this long holds both cases, or it is no part of a random text: `requestId-<hex>`
        # changes as often as chance on some draws, and would then fold whole on one page and
        # piece by piece on the next.
        ONE_CASED = 8
        # A piece this long is judged by itself: beside `csrfToken_`, the letters of the label
        # made a name of one token in four.
        ALONE = 12
        # Of base64 every 32nd character joins two pieces. A text with more than one piece for this
        # many letters is a path or a code of short words, which change case as often as chance:
        # `/Error/Err_No_Usr_Id_For_Key`.
        PIECE = 5

        # The counts of one piece, or of all of them.
        private struct Count
          property kinds = 0
          property size = 0
          property pairs = 0
          property changes = 0
          property worded = 0 # letters in a row of three and more lower-case ones, as in a name

          # Names say so by their letters: near half of them stand in a row, in a random text
          # one in seven.
          def worded? : Bool
            worded * 20 >= size * 9
          end

          # For one of `LONG_TOKEN` letters and more. A name of short words changes case as often
          # as a random text, and is told by the letters in a row: of random texts this long one
          # or two in a hundred read as a name.
          def name? : Bool
            mixed? && worded * 20 >= size * 11 && !changing?(10)
          end

          def changing?(share : Int32) : Bool
            changes * 20 >= pairs * share
          end

          def mixed? : Bool
            kinds & 3 == 3
          end

          def add(piece : Count) : Nil
            @kinds |= piece.kinds
            @size += piece.size
            @pairs += piece.pairs
            @changes += piece.changes
            @worded += piece.worded
          end
        end

        @all = Count.new
        @piece = Count.new
        @pieces = 0
        @last = 0
        @run = 0 # the lower-case letters just read in a row
        @one_cased = false
        @alone = false

        def add(b : UInt8) : Nil
          c = b.unsafe_chr
          kind = c.ascii_lowercase? ? LOWER : c.ascii_uppercase? ? UPPER : c.ascii_number? ? DIGIT : 0
          kind == LOWER ? (@run += 1) : end_run
          if kind == 0
            end_piece
          else
            @piece.size += 1
            @piece.kinds |= kind
            count_pair(kind) if @last != 0
          end
          @last = kind
        end

        # `Auth2-Errors-UserNotFound` changes at two of five, as a short random text may.
        def random? : Bool
          end_run
          end_piece
          return false if @one_cased || !@all.mixed?
          return true if @alone
          return false if @pieces * PIECE > @all.size
          @all.changing?(@all.kinds & DIGIT == 0 || @all.worded? ? 10 : 7)
        end

        # For a text of letters alone, which is one piece.
        def name? : Bool
          end_run
          @piece.name?
        end

        private def count_pair(kind : Int32) : Nil
          @piece.pairs += 1
          @piece.changes += 1 if kind != @last
        end

        private def end_run : Nil
          @piece.worded += @run if @run >= 3
          @run = 0
        end

        private def end_piece : Nil
          @one_cased ||= @piece.size >= ONE_CASED && !@piece.mixed?
          @alone ||= alone?
          @all.add(@piece)
          @pieces += 1 if @piece.size > 0
          @piece = Count.new
        end

        private def alone? : Bool
          return false if @piece.size < ALONE || !@piece.mixed?
          return !@piece.name? if @piece.size >= LONG_TOKEN
          @piece.kinds & DIGIT != 0 && !@piece.worded? && @piece.changing?(7)
        end
      end

      # Whether `token` (one run of letters and digits) folds to a value: a number, an id, a hash.
      def self.value?(token : Bytes) : Bool
        stop, kind, _ = scan_token(token, 0, token.size, CLASS.to_unsafe)
        kind == MARK_VALUE && stop == token.size
      end

      # A needle matches as a whole word only: a payload edge that is a letter or digit must not
      # run on into one, or `admin` masks inside `administrator` and `100` inside `1000` — the
      # page's own text, which then hashes differently per payload.
      private def self.needle_at(bytes : Bytes, i : Int32, limit : Int32, needles : Array(Bytes)) : Int32?
        needles.each do |nd|
          next if nd.empty? || i + nd.size > limit
          return nd.size if AsciiBytes.at?(bytes, i, nd) && whole_word?(bytes, i, nd)
        end
        nil
      end

      protected def self.whole_word?(bytes : Bytes, at : Int32, needle : Bytes) : Bool
        cls = CLASS.to_unsafe
        stop = at + needle.size
        return false if at > 0 && cls[needle[0]] >= C_DIGIT && cls[bytes[at - 1]] >= C_DIGIT
        !(stop < bytes.size && cls[needle[-1]] >= C_DIGIT && cls[bytes[stop]] >= C_DIGIT)
      end

      private def self.trim(bytes : Bytes) : Bytes
        s = 0
        e = bytes.size
        while s < e && space?(bytes.unsafe_fetch(s))
          s += 1
        end
        while e > s && space?(bytes.unsafe_fetch(e - 1))
          e -= 1
        end
        bytes[s, e - s]
      end

      # Whether a header (by its `name_hash`) says nothing about which answer this was.
      def self.volatile_header?(name : UInt64) : Bool
        VOLATILE_HASHES.includes?(name)
      end

      # :nodoc:
      def self.name_hash(name : Bytes) : UInt64
        h = FNV_OFFSET
        s = 0
        e = name.size
        while s < e && space?(name.unsafe_fetch(s))
          s += 1
        end
        while e > s && space?(name.unsafe_fetch(e - 1))
          e -= 1
        end
        (s...e).each do |k|
          b = name.unsafe_fetch(k)
          b += 32 if b >= 'A'.ord && b <= 'Z'.ord
          h = mix(h, b)
        end
        h
      end

      @[AlwaysInline]
      private def self.space?(b : UInt8) : Bool
        b == 0x20_u8 || b == 0x09_u8 || b == 0x0a_u8 || b == 0x0d_u8
      end

      @[AlwaysInline]
      private def self.mix(h : UInt64, b : UInt8) : UInt64
        (h ^ b) &* FNV_PRIME
      end

      private def self.mix_i32(h : UInt64, v : Int32) : UInt64
        u = v.to_u32!
        4.times { |k| h = mix(h, ((u >> (8 * k)) & 0xff).to_u8) }
        h
      end

      private def self.mix_u64(h : UInt64, v : UInt64) : UInt64
        8.times { |k| h = mix(h, ((v >> (8 * k)) & 0xff).to_u8) }
        h
      end
    end
  end
end
