require "../proxy/codec/content_decode"
require "../ascii_bytes"
require "../utf8"
require "../llm_call"
require "./shape"

module Gori::Fuzz
  # One response body as `Matcher` reads it: decoded, counted, and with whatever else a row asked
  # of it kept, so the same bytes in the next response are not read again.
  class ResponsePage
    getter wire : Bytes?
    getter body : Bytes
    getter words : Int32
    getter lines : Int32
    @text : String? = nil
    @reply : String? = nil
    @reply_read = false
    @reading : UInt64? = nil
    @unmasked : Shape::BodyKey? = nil
    @answers = [] of {Regex | SampleAgreement, Bool}
    @extracted = {} of Int32 => String?
    @repeated = false

    def initialize(raw : Repeater::Result)
      @head = raw.head
      @wire = raw.body
      @body = ResponsePage.decode(raw)
      @words, @lines = Matcher.count_metrics(@body)
    end

    # Cap the INFLATE at the same ceiling the capture read already enforces. Left at
    # `ContentDecode`'s 32 MiB default this was the one decode site in the active engines
    # with no cap of its own (discover passes `MAX_BODY`, every probe rule passes
    # `BODY_CAP`), so a hostile target answering every request `Content-Encoding: gzip`
    # could inflate an 8 MiB capture toward 32 MiB per in-flight worker — and `--concurrency`
    # goes to `MAX_CONCURRENCY` = 1000, which is tens of GB of transient allocation and an
    # OOM kill no worker-loop rescue can catch. Pinning it to `CAPTURE_READ_MAX` removes the
    # decompression AMPLIFICATION without inventing a truncation policy: the raw body is
    # already bounded there, so no response that fits the capture can have its length,
    # word/line counts or regex text changed by this cap.
    def self.decode(raw : Repeater::Result) : Bytes
      decoded, _ = Proxy::Codec::ContentDecode.decode(raw.head, raw.body, Proxy::Codec::Body::CAPTURE_READ_MAX)
      decoded || raw.body || Bytes.empty
    end

    def length : Int64
      @body.size.to_i64
    end

    # `Gori::Utf8.text`, not `String.new(body).scrub`: the scrub is mandatory (PCRE2 raises on
    # an invalid byte rather than not matching) but `String#scrub` charges every VALID body a
    # full character-by-character decode to be told there was nothing to repair — 681µs against
    # 81µs on a 216 KB body, once per response, on every run that sets `--mr`/`--fr`/`--extract`/`--extractor`.
    def text : String
      @text ||= Gori::Utf8.text(@body)
    end

    # A streamed LLM reply reassembled (`Matcher#regex_pass?`), nil for any other response.
    def reply : String?
      unless @reply_read
        @reply_read = true
        @reply = Gori::LlmCall.stream_reply(@head, @body).try { |text| Gori::Utf8.subject(text) }
      end
      @reply
    end

    # The block's answer about this page on behalf of `asker`, asked once. nil is a match that
    # ran out of its budget: the next response to hold these bytes asks again.
    def answer(asker : Regex | SampleAgreement, & : -> Bool?) : Bool?
      @answers.each { |(asked, hit)| return hit if asked.same?(asker) }
      hit = yield
      @answers << {asker, hit} unless hit.nil?
      hit
    end

    # What the run's extractor `i` reads in this body, asked once per page. A block that raises
    # (a pattern out of its budget) is asked again by the next response to hold these bytes.
    def extracted(i : Int32, & : -> String?) : String?
      @extracted.fetch(i) { @extracted[i] = yield }
    end

    # `Shape.body_keys` over this page. Of a page seen before, only whether a needle can be
    # masked in it is looked up, which a search for the needle's bytes settles for nearly every
    # payload a page does not echo.
    def keys(needles : Array(Bytes)) : {Shape::BodyKey, Shape::BodyKey}
      if @repeated && (plain = @unmasked)
        seen = Shape.window(@body)
        return {plain, plain} if needles.none? { |n| AsciiBytes.index(seen, n) }
      end
      keys = Shape.body_keys(@body, needles)
      @unmasked = keys[1]
      keys
    end

    # Whether `raw` holds these bytes under headers that read them the same way.
    def holds?(raw : Repeater::Result) : Bool
      mine = @wire
      other = raw.body
      return false unless mine && other && mine.size == other.size && mine == other
      return false unless reading == ResponsePage.reading(raw.head)
      @repeated = true
    end

    # What this page keeps alive.
    def held_bytes : Int64
      wire = @wire
      size = wire ? wire.size.to_i64 : 0_i64
      size += @body.size unless wire && wire.to_unsafe == @body.to_unsafe
      size + (@text.try(&.bytesize) || 0)
    end

    private def reading : UInt64
      @reading ||= ResponsePage.reading(@head)
    end

    READING_FIELDS = {"-encoding".to_slice, "content-type".to_slice}

    # The header lines the reading of a body depends on, as a hash: its codings, and the type
    # that makes it an event stream. Whole lines, so nothing here has to parse a header the way
    # `ContentDecode` does.
    def self.reading(head : Bytes) : UInt64
      h = Shape.name_hash(Bytes.empty)
      at = 0
      while at < head.size
        stop = head.index(0x0a_u8, at) || head.size
        line = head[at, stop - at]
        if READING_FIELDS.any? { |name| AsciiBytes.contains_ci?(line, name) }
          h = h &* 31 &+ Shape.name_hash(line)
        end
        at = stop + 1
      end
      h
    end
  end

  # The last few bodies a run read. A sweep gets one answer over and over (the login error, the
  # 404 page), and decoding, counting and fingerprinting it was most of what a row cost.
  class ResponsePages
    KEEP = 4
    # A larger page is read and let go: past it, four of them are more memory than the time is worth.
    PAGE_MAX = 2 * 1024 * 1024

    def initialize
      @pages = [] of ResponsePage
    end

    def of(raw : Repeater::Result) : ResponsePage
      if at = @pages.index(&.holds?(raw))
        page = @pages[at]
        @pages.unshift(@pages.delete_at(at)) if at > 0
        return page
      end
      page = ResponsePage.new(raw)
      if raw.body && page.held_bytes <= PAGE_MAX
        @pages.unshift(page)
        @pages.pop if @pages.size > KEEP
      end
      page
    end

    def clear : Nil
      @pages.clear
    end
  end
end
