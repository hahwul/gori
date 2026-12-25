require "../fuzz/matcher"
require "../fuzz/response_page"
require "../repeater/engine"
require "./content"
require "./listing"

module Gori::Miner
  # A decoded view of one response: metrics + the SET of canary tokens that appear in the
  # decoded body or head, collected in a SINGLE byte-scan (reflection membership is then a
  # hash lookup, not a fresh full-body substring search per candidate).
  # Reuses Fuzz::Metrics (the record) and the Fuzzer's `ResponsePage` — one decode, not two.
  record Probe,
    metrics : Fuzz::Metrics,
    canaries : Set(String),
    # The response's header NAMES, down-cased. Names and not values: a value (Date, a session
    # cookie, a request id) moves on every response, the set of names does not. Two kinds of
    # entry stand beside them (`Fingerprint.header_facts`): `set-cookie:NAME`, which is a name
    # like any other, and `=NAME: VALUE`, which only counts while EVERY response carries it.
    headers : Set(String) = Set(String).new,
    # How often a canary came back, for those that did more than once.
    repeats : Hash(String, Int32) = Hash(String, Int32).new,
    # The body, for calibration to read (`Content.of`). Dropped once it has.
    page : Fuzz::ResponsePage? = nil,
    # What of the location's calibrated text this response moved (`Content#read`).
    moved : Content::Moved = Content::NONE,
    # The candidates it does not name, at a location that names whatever it does not know
    # (`Listing`).
    unlisted : Array(String) = [] of String do
    # Whether `needle` (a `gq`+8-hex canary) was reflected. The ONE place reflection
    # membership is decided — both decide() (candidate detection) and the Baseline echo-API
    # control call this, so the suppression control can't drift from the detection it gates.
    # Old code ran an O(body) `includes?` PER candidate (K = 128–256 per bucket); now the
    # body+head are scanned ONCE into `canaries` and this is an O(1) set lookup.
    def reflects?(needle : String) : Bool
      canaries.includes?(needle)
    end

    # How many times it was.
    def times(needle : String) : Int32
      reflects?(needle) ? repeats[needle]? || 1 : 0
    end
  end

  # Reads a run's responses, each page once: most probes of a page that does not vary get the
  # calibration's own bytes back, and decoding and scanning them again was all a probe cost.
  class Reader
    @pages = Fuzz::ResponsePages.new
    # The canaries of the pages held, by page. Almost always none.
    @found = [] of {Fuzz::ResponsePage, Hash(String, Int32)}

    def probe(raw : Repeater::Result) : Probe
      page = @pages.of(raw)
      Fingerprint.of(raw, page, canaries(page))
    end

    private def canaries(page : Fuzz::ResponsePage) : Hash(String, Int32)
      @found.each { |(held, counts)| return counts if held.same?(page) }
      counts = Fingerprint.canaries(page.body)
      @found.unshift({page, counts}) if page.held_bytes <= Fuzz::ResponsePages::PAGE_MAX
      @found.pop if @found.size > Fuzz::ResponsePages::KEEP
      counts
    end
  end

  module Fingerprint
    # Header names that come and go with the CONNECTION or the body's size, never with a
    # parameter: an origin closing its 100th keep-alive response adds `Connection: close`, and a
    # body crossing a buffer flips `Content-Length` for `Transfer-Encoding`.
    VOLATILE_HEADERS = Set{"connection", "keep-alive", "transfer-encoding", "content-length",
                           "trailer", "upgrade", "date", "age"}

    # Headers whose value a clock or a counter writes. It holds still for the second calibration
    # takes, and is then another one for the rest of the run.
    CLOCKED_HEADERS = Set{"expires", "last-modified", "retry-after"}

    def self.probe(raw : Repeater::Result) : Probe
      page = Fuzz::ResponsePage.new(raw)
      of(raw, page, canaries(page.body))
    end

    # `in_body` are the canaries of the page, which are counted with the head's.
    def self.of(raw : Repeater::Result, page : Fuzz::ResponsePage, in_body : Hash(String, Int32)) : Probe
      metrics = Fuzz::Metrics.new(raw.response.try(&.status), page.length, page.words, page.lines, raw.duration_us)
      counts = canaries(raw.head)
      in_body.each { |canary, n| counts[canary] = (counts[canary]? || 0) + n }
      Probe.new(metrics, counts.keys.to_set, header_facts(raw), counts.select! { |_, n| n > 1 }, page)
    end

    # Every canary token present in `bytes`, and how often. A verbatim canary occurrence
    # lands at its own start offset, so this holds exactly the tokens the old per-canary
    # `includes?` would have matched — same reflected set, same echo-control result. The scan
    # (and the `gq`+8-lower-hex shape it recognises) is `Canary.each_token`, shared with
    # the Probe rules that look for a canary, so they cannot disagree about what one looks like.
    # One the page re-cased is counted under the spelling that was sent.
    def self.canaries(bytes : Bytes) : Hash(String, Int32)
      counts = Hash(String, Int32).new
      add = ->(canary : String) { counts[canary] = (counts[canary]? || 0) + 1 }
      Canary.each_token(bytes) { |i| add.call(String.new(bytes[i, Canary::LEN])) }
      Canary.each_recased_token(bytes) { |i| add.call(String.new(bytes[i, Canary::LEN]).downcase) }
      counts
    end

    # See `Probe#headers`.
    def self.header_facts(raw : Repeater::Result) : Set(String)
      facts = Set(String).new
      return facts unless response = raw.response
      response.headers.each do |header|
        name = header.name.downcase
        next if VOLATILE_HEADERS.includes?(name)
        facts << name
        facts << "=#{name}: #{header.value}" unless CLOCKED_HEADERS.includes?(name)
        facts << "set-cookie:#{cookie_name(header.value)}" if name == "set-cookie"
      end
      facts
    end

    # A header fact that is a value, and says nothing by being new.
    def self.value_fact?(fact : String) : Bool
      fact.starts_with?('=')
    end

    # The cookie's name, with the parts that hold a digit taken out: `csrf_5f3a91c2` is a new
    # name on every response.
    private def self.cookie_name(value : String) : String
      bytes = value.to_slice
      name = bytes[0, bytes.index('='.ord.to_u8) || bytes.size]
      String.build do |io|
        at = 0
        Fuzz::AnswerFacts.each_run(name, name.size) do |_, from, size, digits|
          io.write(name[at, from - at])
          digits ? (io << '#') : io.write(name[from, size])
          at = from + size
        end
        io.write(name[at, name.size - at])
      end.strip
    end
  end
end
