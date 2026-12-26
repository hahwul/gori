require "json"
require "http/common"
require "./raw_json"
require "./json_path"
require "./repeater/engine"
require "./proxy/codec/content_decode"
require "./utf8"

module Gori
  # How a token is pulled out of a response. Enum order is the display order in the
  # descriptor editor / config overlay.
  #
  # Lived in `Sequencer::` until session bindings (#501) grew a second consumer: an
  # extract rule names the same five ways of finding a value in a response, and a
  # fourth copy of "capture group 1, else the whole match" was exactly what the
  # sequencer's own comment warned against. `Sequencer::ExtractKind` is now an alias
  # for this, so every existing spelling still compiles.
  enum ExtractKind
    Cookie   # a Set-Cookie value by name
    Header   # a named response header value
    Regex    # capture group 1 (else whole match) over the decoded body
    Position # a fixed byte range of the decoded body
    JsonPath # a dotted/bracketed path into a JSON body

    def label : String
      case self
      in Cookie   then "cookie"
      in Header   then "header"
      in Regex    then "regex"
      in Position then "position"
      in JsonPath then "jsonpath"
      end
    end

    def self.parse?(token : String) : ExtractKind?
      case token.downcase.strip
      when "cookie", "c"           then Cookie
      when "header", "h"           then Header
      when "regex", "re", "r"      then Regex
      when "position", "pos", "p"  then Position
      when "jsonpath", "json", "j" then JsonPath
      end
    end

    # Kinds that can only read the body AS TEXT. Crystal's `Regex` raises `ArgumentError` on
    # a subject that is not valid UTF-8 and `JSON.parse` wants one too, so both run over a
    # `#scrub`bed copy of the body — see `TokenExtract.text_lossy?` for what that costs and
    # `Bindings#run` for who has to say so. The other three read BYTES: `Cookie` and `Header`
    # off the parsed head, and `Position` off the decoded entity, whose whole meaning is a
    # byte range.
    def text_only? : Bool
      regex? || json_path?
    end

    # Kinds that read the message's body, whatever its head says.
    def body? : Bool
      text_only? || position?
    end
  end

  # Which half of an exchange a descriptor reads.
  #
  # `ExtractKind` says WHERE in a message the value lives; this says WHICH message. The two
  # were one axis for as long as extraction had a single consumer — the Sequencer and session
  # bindings both observe RESPONSES, so "the response" was implied by the descriptor and never
  # written down. History display columns (#819) are the first consumer that reads the other
  # half: an `X-Request-Id` an operator wants in the list is as often the one their client SENT
  # as the one the origin echoed back.
  #
  # Response stays the FIRST member so a descriptor that never names a side keeps meaning what
  # every stored `extract_rules` row already means.
  enum MessageSide
    Response
    Request

    def label : String
      response? ? "response" : "request"
    end

    def self.parse?(token : String) : MessageSide?
      case token.downcase.strip
      when "response", "resp", "res" then Response
      when "request", "req"          then Request
      end
    end
  end

  # ONE message — head bytes, captured body, and which half of the exchange it is — as the five
  # descriptors read it. The unit `TokenExtract` actually works over; `Repeater::Result` is one
  # way to obtain it and a stored `FlowDetail` is the other (`Gori::DisplayColumns`).
  #
  # A CLASS and not a record: `headers` is parsed lazily and memoised, and the three body-scoped
  # kinds never ask for it at all. A struct would re-parse on every copy, which on the History
  # row loop is once per visible row per frame.
  #
  # `headers` may also be SUPPLIED — the repeater/h2 engines hand over a response object they
  # already parsed (an h2 head is synthesized from HPACK, so the parsed object is the truth and
  # a re-parse of the synthetic bytes is at best redundant).
  class ExtractSubject
    getter head : Bytes
    getter body : Bytes?
    getter side : MessageSide
    # Ceiling on the DECODED entity, for the three body-scoped kinds.
    #
    # Capping the bytes read out of SQLite caps nothing on a compressed body: `Content-Encoding:
    # gzip` over a 512 KiB stored prefix inflates to whatever the ratio gives, and the default is
    # `ContentDecode::MAX_OUT` — 32 MiB, the decompression-bomb ceiling, not a working budget.
    # A caller that only scans a prefix passes its own (Probe passes 64 KiB, History display
    # columns pass theirs), so a large compressed body stops inflating early instead of expanding
    # megabytes only to be truncated. Left at the bomb ceiling for the binding/sequencer path,
    # which reads one response at a time rather than one per visible row.
    getter decode_max : Int32

    # `decoded` / `text` may be SUPPLIED by a caller that already paid for them: the fuzz
    # matcher decodes every response once for its own metrics, and N extractors over that
    # response must not mean N more decodes (#1592). Otherwise both are computed on first use
    # and memoised, so several body-scoped descriptors over one subject share one decode. A
    # supplied `text` must come from `Utf8.text`: a regex reads it with PCRE2's own check off.
    def initialize(@head : Bytes, @body : Bytes?, @side : MessageSide,
                   @headers : Proxy::Codec::HeaderList? = nil,
                   @decode_max : Int32 = Proxy::Codec::ContentDecode::MAX_OUT,
                   *, @decoded : Bytes? = nil, @text : String? = nil)
    end

    def self.response(head : Bytes?, body : Bytes?,
                      decode_max : Int32 = Proxy::Codec::ContentDecode::MAX_OUT) : ExtractSubject
      new(head || Bytes.empty, body, MessageSide::Response, decode_max: decode_max)
    end

    def self.request(head : Bytes?, body : Bytes?,
                     decode_max : Int32 = Proxy::Codec::ContentDecode::MAX_OUT) : ExtractSubject
      new(head || Bytes.empty, body, MessageSide::Request, decode_max: decode_max)
    end

    # The header block, parsed once. An empty head answers an empty list rather than raising:
    # a Pending flow has no response bytes at all, and "no value" is this module's answer to
    # every miss.
    def headers : Proxy::Codec::HeaderList
      @headers ||= parse_headers
    end

    # The decoded entity, byte-exact (gzip/br/zstd handled through the same seam
    # `Fuzz::Matcher` uses, so the two cannot disagree). What every BYTE-scoped reading gets.
    def decoded : Bytes
      @decoded ||= begin
        out, _ = Proxy::Codec::ContentDecode.decode(@head, @body, @decode_max)
        out || @body || Bytes.empty
      end
    end

    # The decoded entity read as TEXT, repaired so `Regex` and `JSON.parse` can run over it.
    # `Utf8.text`, not `String#scrub`: byte-identical output, without charging every valid
    # body a char-by-char walk (681µs against 81µs on 216 KB, see `Gori::Utf8`).
    def text : String
      @text ||= Gori::Utf8.text(decoded)
    end

    # `text` parsed as JSON (`RawJson`), once: N jsonpath extractors over one response were N
    # full parses (8 over a 200 KB body blocked the scheduler ~33 ms per response). nil when it
    # is not JSON, which a document cut short is not: the parser would read all of it to say so.
    def json : JSON::Any?
      return @json if @json_done
      @json_done = true
      return nil if cut_short?(decoded)
      @json = begin
        RawJson.parse(text)
      rescue JSON::ParseException
        nil
      end
    end

    @json : JSON::Any? = nil
    @json_done = false

    # An object or array whose last byte does not close it.
    private def cut_short?(bytes : Bytes) : Bool
      closing = case bytes.find { |b| !AsciiBytes.whitespace?(b) }
                when 0x7b_u8 then 0x7d_u8 # {}
                when 0x5b_u8 then 0x5d_u8 # []
                else              return false
                end
      bytes[bytes.rindex! { |b| !AsciiBytes.whitespace?(b) }] != closing
    end

    private def parse_headers : Proxy::Codec::HeaderList
      return Proxy::Codec::HeaderList.new if @head.empty?
      if @side.request?
        Proxy::Codec::Http1.parse_request_head(@head).headers
      else
        Proxy::Codec::Http1.parse_response_head(@head).headers
      end
    end
  end

  # Where the token lives in a response. One `selector` string is reused per kind
  # (cookie name | header name | regex source | jsonpath expr); Position uses the
  # ints (a half-open byte range over the DECODED body).
  record TokenLoc,
    kind : ExtractKind,
    selector : String = "",
    pos_start : Int32 = 0,
    pos_end : Int32 = 0 do
    def label : String
      case kind
      in ExtractKind::Cookie   then "cookie #{selector.inspect}"
      in ExtractKind::Header   then "header #{selector}"
      in ExtractKind::Regex    then "regex /#{selector}/"
      in ExtractKind::Position then "body[#{pos_start}...#{pos_end}]"
      in ExtractKind::JsonPath then "jsonpath #{selector}"
      end
    end

    def self.cookie(name : String) : TokenLoc
      new(ExtractKind::Cookie, name)
    end
  end

  # Pulls one token out of a response per the TokenLoc descriptor. Body-based kinds
  # (Regex/Position/JsonPath) run over the DECODED body (gzip/br handled), reusing the
  # same decode seam as Fuzz::Matcher so the two can't disagree; head-based kinds
  # (Cookie/Header) read the parsed response headers. Every extractor returns nil on a
  # miss (no match / out of range / no such header) rather than raising, so one bad
  # descriptor yields empty samples instead of killing the collection fiber.
  #
  # Two consumers: the Sequencer's live-replay collection (`Sequencer::Extract` is an
  # alias for this module) and session-binding extract rules (`Gori::Bindings`).
  module TokenExtract
    # Why `selector` can never extract anything for `kind`, or nil. Every extractor answers a
    # miss as nil, so a regex that does not compile or a path `JsonPath` refuses would be saved
    # fine and then bind nothing forever, with no message anywhere.
    def self.selector_error(kind : ExtractKind, selector : String) : String?
      return nil if kind.position?
      return "a #{kind.label} descriptor needs a selector" if selector.empty?
      if kind.json_path?
        steps = JsonPath.parse(selector)
        return steps.is_a?(String) ? "jsonpath: #{steps}" : nil
      end
      return nil unless kind.regex?
      # The compile its runners use (the Sequencer engine, extract rules): a pattern that
      # compiles bare but cannot carry the match budget must be refused here too.
      SafeRegexp.budgeted(selector)
      nil
    rescue ex : ArgumentError | Regex::Error
      "regex #{selector.inspect} does not compile: #{ex.message}"
    end

    # `re` is the token regex compiled ONCE by the engine (see Engine#run_live); when given
    # it is reused per response instead of recompiling the pattern every sample.
    def self.extract(raw : Repeater::Result, loc : TokenLoc, re : Regex? = nil) : String?
      return nil unless raw.error.nil?
      resp = raw.response
      # A head-based kind reads the response object the ENGINE parsed rather than a re-parse of
      # `raw.head` — an h2 head is synthesized from HPACK, so the parsed object is the truth —
      # and a nil one means there is no response to read a header off at all.
      return nil if resp.nil? && (loc.kind.cookie? || loc.kind.header?)
      extract(ExtractSubject.new(raw.head, raw.body, MessageSide::Response, resp.try(&.headers)),
        loc, re)
    end

    # The same five descriptors over ONE message, whichever half of the exchange it is. Every
    # `Repeater::Result` reading above funnels through here, so a display column (#819) and a
    # session binding cannot disagree about what `header:x-request-id` means.
    def self.extract(subject : ExtractSubject, loc : TokenLoc, re : Regex? = nil) : String?
      case loc.kind
      in ExtractKind::Cookie   then cookie(subject, loc.selector)
      in ExtractKind::Header   then header(subject, loc.selector)
      in ExtractKind::Regex    then regex(subject, loc.selector, re)
      in ExtractKind::Position then position(subject, loc.pos_start, loc.pos_end)
      in ExtractKind::JsonPath then json_path(subject, loc.selector)
      end
    end

    # The same, over either half. On a REQUEST the cookie jar is the `Cookie` header's
    # `; `-separated pairs (RFC 6265 §5.4), not `Set-Cookie` — the two spellings are the same
    # question asked of the two directions, and reading a request for `Set-Cookie` would answer
    # nil for every flow a browser ever sent.
    def self.cookie(subject : ExtractSubject, name : String) : String?
      return nil if name.empty?
      if subject.side.request?
        subject.headers.get_all("cookie").each do |jar|
          jar.split(';').each do |pair|
            eq = pair.index('=')
            next unless eq
            return pair[(eq + 1)..].strip if pair[0...eq].strip == name
          end
        end
        return nil
      end
      set_cookie_jar(subject.headers)[name]?
    end

    # What a client's cookie jar holds after applying every `Set-Cookie` field IN ORDER, as
    # name → value (attributes dropped), in the order each name was first kept.
    #
    # The FIRST field for a name used to win. Session regeneration routinely clears and then
    # re-sets in one response — `sid=deleted; Max-Age=0` followed by `sid=<new>` — so every
    # reader bound the tombstone: `$BIND.SID` sent `deleted` and the Sequencer rated a fresh
    # 128-bit token CRITICAL on 30 identical samples (#1206). RFC 6265 §5.3 has a later cookie
    # replace an earlier one of the same name, and one that is already expired (`Max-Age` <= 0,
    # or an `Expires` in the past with no `Max-Age`, §5.3 step 3) removes it rather than setting
    # anything, so a trailing deletion leaves the name out of the jar entirely. Domain and path
    # are not modelled: a response is read as one client on one origin would receive it.
    #
    # "Already expired" is judged against the response's own `Date`, not the clock: these readers
    # also run over STORED flows (display columns, `session from-flow`), and a cookie captured
    # with an `Expires` thirty minutes out must not vanish from the same flow half an hour later.
    # Only a response with no readable `Date` falls back to now.
    def self.set_cookie_jar(headers : Proxy::Codec::HeaderList) : Hash(String, String)
      jar = {} of String => String
      sent_at = headers.get?("date").try { |d| http_date?(d) } || Time.utc
      headers.get_all("set-cookie").each do |sc|
        parts = sc.split(';')
        pair = parts.first
        eq = pair.index('=') || next
        name = pair[0...eq].strip
        next if name.empty?
        if expired_set_cookie?(parts, sent_at)
          jar.delete(name)
        else
          jar[name] = pair[(eq + 1)..].strip
        end
      end
      jar
    end

    # §5.2.2: `Max-Age` outranks `Expires`; a delta that is not `-`? followed by digits only is
    # ignored (`+0`, `soon`), and a non-positive one expires at once. Read as text rather than
    # an Int64 so an overflowing delta is a long-lived cookie, not an ignored attribute.
    private def self.expired_set_cookie?(parts : Array(String), sent_at : Time) : Bool
      max_age_expired = nil.as(Bool?)
      expires = nil.as(Time?)
      parts.each_with_index do |attr, i|
        next if i == 0
        eq = attr.index('=') || next
        v = attr[(eq + 1)..].strip
        case attr[0...eq].strip.downcase
        when "max-age"
          digits = v.lchop('-')
          next if digits.empty? || !digits.each_char.all?(&.ascii_number?)
          max_age_expired = v.starts_with?('-') || digits.each_char.all?('0')
        when "expires"
          http_date?(v).try { |t| expires = t }
        end
      end
      unless max_age_expired.nil?
        return max_age_expired
      end
      if ex = expires
        return ex <= sent_at
      end
      false
    end

    # An origin-written HTTP date (`Date`, a cookie's `Expires`), or nil when it cannot be read.
    #
    # `HTTP.parse_time` rescues only `Time::Format::Error`, so a well-formed but impossible date
    # still raises: `ArgumentError` on `31 Feb`, day 00, hour 25 or year 0000, a bare `Exception`
    # on a five-digit year, `InvalidTimezoneOffsetError` on `+9999`. The origin controls these
    # bytes, and a raise here took down every reader of a stored flow (session from-flow, History
    # cookie columns, Sequencer samples). RFC 6265 §5.2.1 ignores an `Expires` that fails to
    # parse, and `set_cookie_jar` already treats a missing `Date` as now.
    def self.http_date?(value : String) : Time?
      HTTP.parse_time(value)
    rescue
      nil
    end

    # A named response header value (case-insensitive lookup, last-wins per HeaderList).
    def self.header(raw : Repeater::Result, name : String) : String?
      return nil if name.empty?
      raw.response.try(&.headers.get?(name))
    end

    def self.header(subject : ExtractSubject, name : String) : String?
      return nil if name.empty?
      subject.headers.get?(name)
    end

    def self.regex(subject : ExtractSubject, pattern : String, re : Regex? = nil) : String?
      regex!(subject, pattern, re)
    rescue ArgumentError | Regex::Error
      nil
    end

    # `regex`, raising where the pattern could not be asked (it ran out of its budget) rather
    # than answering a miss, for a caller that keeps the answer.
    def self.regex!(subject : ExtractSubject, pattern : String, re : Regex? = nil) : String?
      return nil if pattern.empty?
      re ||= Gori::SafeRegexp.budgeted(pattern)
      text = subject.text
      return nil if text.empty?
      # `match_at_byte_index`: `Regex#match` converts a char index first, a whole-body count.
      # `ExtractSubject#text` is valid UTF-8 already, and PCRE2 would check all of it again.
      md = Gori::SafeRegexp.within_budget(pattern, text.bytesize) do
        re.match_at_byte_index(text, 0, Regex::MatchOptions::NO_UTF_CHECK)
      end
      return nil unless md
      md[1]? || md[0]
    end

    def self.position(subject : ExtractSubject, a : Int32, b : Int32) : String?
      body = subject.decoded
      lo = a.clamp(0, body.size)
      hi = b.clamp(0, body.size)
      return nil if hi <= lo
      String.new(body[lo...hi])
    end

    def self.json_path(subject : ExtractSubject, path : String) : String?
      steps = JsonPath.parse(path)
      return nil if steps.is_a?(String)
      # `RawJson`: a number past Int64 anywhere in the body no longer hides the one asked for,
      # and one asked for comes back as its own digits (#1200). A non-string leaf is the
      # value's own text (`raw_at`), never the tree written back out, which would quote such a
      # number inside a container. A boolean and an integer have one spelling (`-0` aside), so
      # neither needs a second read of the body.
      return nil unless (tree = subject.json) && (node = JsonPath.resolve(tree, steps))
      case value = node.raw
      when String then value
      when Nil    then nil
      when Bool   then value.to_s
      else
        value.is_a?(Int64) && value != 0 ? value.to_s : JsonPath.raw_at(subject.text, steps)
      end
    rescue JSON::ParseException
      nil
    end

    # First Set-Cookie name → a Cookie descriptor; else a token-ish response header;
    # else nil for the operator to fill in. Used when seeding live-replay from a flow.
    def self.autodetect(raw : Repeater::Result) : TokenLoc?
      cookies = candidate_cookies(raw)
      return TokenLoc.cookie(cookies.first) unless cookies.empty?
      TOKENISH_HEADERS.each do |h|
        if v = header(raw, h)
          return TokenLoc.new(ExtractKind::Header, h) unless v.empty?
        end
      end
      nil
    end

    TOKENISH_HEADERS = ["authorization", "x-csrf-token", "x-xsrf-token", "csrf-token", "x-auth-token", "x-session-token"]

    # The cookie names a response sets, in wire order (feeds the descriptor picker).
    def self.candidate_cookies(raw : Repeater::Result) : Array(String)
      resp = raw.response
      return [] of String unless resp
      names = [] of String
      resp.headers.get_all("set-cookie").each do |sc|
        pair = sc.split(';', 2).first
        eq = pair.index('=')
        next unless eq
        name = pair[0...eq].strip
        names << name unless name.empty? || names.includes?(name)
      end
      names
    end

    # Response header names (feeds the descriptor picker for the Header kind).
    def self.candidate_headers(raw : Repeater::Result) : Array(String)
      resp = raw.response
      return [] of String unless resp
      names = [] of String
      resp.headers.each do |h|
        names << h.name unless names.includes?(h.name)
      end
      names
    end

    # Whether reading this response's body as TEXT changes its bytes — i.e. the decoded entity
    # is not valid UTF-8, so a `text_only?` descriptor necessarily ran over a `#scrub`bed copy
    # in which every invalid byte became U+FFFD. The value such a descriptor returns is then
    # NOT what the origin sent, and a caller that BINDS it has to say so rather than bind
    # different bytes silently.
    #
    # `valid_encoding?` and not a scrub-and-compare: 9 µs against 130 µs on a valid 40 KB body,
    # and this is asked once per response a rule has already claimed.
    def self.text_lossy?(raw : Repeater::Result) : Bool
      text_lossy?(ExtractSubject.response(raw.head, raw.body))
    end

    def self.text_lossy?(subject : ExtractSubject) : Bool
      !String.new(subject.decoded).valid_encoding?
    end
  end
end
