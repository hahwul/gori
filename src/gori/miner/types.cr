require "./likely_values"
require "../request_macro/lane" # RequestMacro::Spec / Tally — a run's macro and what it reports

module Gori
  # The parameter-mining engine ("Param Miner"): discovers hidden/unlinked
  # parameters a server accepts but that aren't in the captured request. It stuffs a
  # BATCH of candidate names (each with a unique canary value) into a location in ONE
  # request, diffs the response against a calibrated baseline, then BINARY-SEARCHES
  # the batch to isolate the responsible name — far cheaper than one name per request.
  #
  # Headless and self-contained: the ENGINE depends only on the Repeater send engines (via
  # the reused Fuzz::Sender/Backend), the body decoder, and Fuzz::ContentLength — never on
  # Store or the TUI. `Miner::Plan`, the run builder above it, does reach Store types
  # (through Outbound / HostOverrides). The one engine drives the TUI Miner tab,
  # `gori run mine`, and the MCP mine_* tools.
  module Miner
    # Where candidate names are injected. Enum order is also the display order in the
    # config overlay.
    enum Location
      Query
      Form
      Multipart
      Json
      Headers
      Cookies

      def label : String
        to_s.underscore
      end

      # The location a CLI/MCP token names (lenient: case/whitespace-insensitive).
      def self.parse?(token : String) : Location?
        case token.downcase.strip
        when "query", "q"             then Query
        when "form", "body", "f"      then Form
        when "multipart", "mp"        then Multipart
        when "json", "j"              then Json
        when "header", "headers", "h" then Headers
        when "cookie", "cookies", "c" then Cookies
        end
      end
    end

    # Why a name was flagged. Reflection is self-identifying (its canary echoed); the
    # rest are metric diffs isolated by bisection.
    enum Evidence
      Reflection
      Status
      Length
      Words
      Lines
      # The request gets NO answer while the name is in it (a timeout, a dropped connection)
      # and an answer as soon as it is not — see `Engine#isolate_error`.
      Error
      # The response gains or loses a HEADER, sets another cookie or changes a constant header's
      # value, while its status and body stay put.
      ResponseHeaders
      # The value sent under this name is in the target afterwards, seen by a GET of the same
      # URL (`Miner::ReadBack`). Only for a request that writes.
      Stored
      # The page SAYS something else (`Miner::Content`), at a size no different from its own churn.
      Content

      def label : String
        to_s.underscore
      end
    end

    enum Confidence
      Confirmed # reproduced alone AND baseline stable AND location not reflection-only
      Tentative # signal seen but confirm inconclusive / baseline unstable

      def label : String
        confirmed? ? "confirmed" : "tentative"
      end
    end

    # When a background mine posts to the notification center on completion.
    # Persisted/config tokens: "when-found", "off", "always" (see #token / .parse?).
    enum NotifyMode
      WhenFound # default — only when at least one parameter was discovered
      Off       # never post a completion notification
      Always    # always post, even when zero parameters were found

      def label : String
        to_s.underscore.tr("_", " ")
      end

      # Canonical persisted token (round-trips through JSON config).
      def token : String
        to_s.underscore.tr("_", "-")
      end

      # True when a finished mine should post to the notification center.
      def posts_notification?(found : Int32, error : Bool = false) : Bool
        return false if off?
        return true if error
        return false if when_found? && found == 0
        true
      end

      def self.parse?(token : String) : NotifyMode?
        norm = token.downcase.strip.gsub(/[\s_]+/, "-")
        case norm
        when "when-found", "whenfound", "found" then WhenFound
        when "off", "none", "no"                then Off
        when "always", "on", "all"              then Always
        end
      end
    end

    # One discovered parameter.
    record Finding,
      name : String,
      location : Location,
      evidence : Evidence,
      confidence : Confidence,
      canary : String?, # the value that reflected (nil for metric-based)
      status : Int32?,  # observed response status when isolated
      delta : Int64,    # observed length delta vs baseline (0 for pure reflection)
      # The gRPC CALL's outcome (`grpc-status`/`grpc-message` trailers) off the confirming
      # round's response head — the h2 `:status` above is 200 for every gRPC response, so
      # without this a mine against a target that denies every candidate looked identical to
      # one that allowed them all. nil for any non-gRPC target (see `Fuzz::GrpcVerdict`).
      grpc_status : Int32? = nil,
      grpc_message : String? = nil,
      # The value it was found with, unless that was a random one (`Config#values`).
      value : String? = nil do
      # The name as a list shows it, with the value it takes: `debug=1`.
      def label : String
        value ? "#{name}=#{value}" : name
      end
    end

    # Live counters. `names_done/names_total` is the stable progress bar; `sent` is the
    # real request count (always larger — bucketing + bisection + confirmation). A name counts once
    # for the random value and once more for each of `Config#values` it is sent with.
    record Progress,
      names_total : Int64,
      names_done : Int64,
      sent : Int64,
      found : Int32,
      errors : Int64,
      # The run's request-time macro (#1350): how often its steps ran, how many failed, and how
      # many probes that cost. nil for a run with no macro. `sent` already includes the steps'
      # requests — they are charged to the same budget — so this is the breakdown, not an addend.
      request_macro : Gori::RequestMacro::Tally? = nil,
      # Names counted in `names_done` whose probe never produced a verdict: the bucket's send
      # failed (a timeout, a rate limit that outlasted its retries) or nothing could be injected.
      # `names_done` includes them so the bar stays monotonic; this is what keeps a run that
      # lost a bucket from reading as one that tested every name.
      names_untested : Int64 = 0_i64,
      # How many values the names are sent with, the random one included.
      passes : Int32 = 1 do
      # What `names_total` counts, in a word.
      def unit : String
        passes > 1 ? "checks" : "names"
      end

      # …and what one that is left was not.
      def asked : String
        passes > 1 ? "made" : "tested"
      end
    end

    # Engine → consumer events. A union of records (matches Fuzz's pattern so a
    # Channel(Event) carries them without boxing). Progress is droppable (latest wins);
    # Baseline/Finding/Done/Error are never dropped.
    # `warning` names a condition that DOWNGRADES this run's findings (the status varied, the
    # endpoint echoes any input, a location had to be muted); `note` only reports how the run
    # had to be calibrated — a location mined against a same-width control is a healthy mine,
    # and every surface renders `warning` as a warning.
    record BaselineEvent, stable : Bool, warning : String?, note : String? = nil
    record FindingEvent, finding : Finding
    record ProgressEvent, progress : Progress
    record DoneEvent, progress : Progress, stopped : Bool
    record ErrorEvent, message : String

    alias Event = BaselineEvent | FindingEvent | ProgressEvent | DoneEvent | ErrorEvent

    # What a switch is most often turned on with: `debug=1` answers a random value like the untouched
    # page.
    SWITCH_VALUES = ["1", "true"]
    # The values a name is sent with after its random one, unless the operator says otherwise.
    DEFAULT_VALUES = SWITCH_VALUES + [LikelyValues::TOKEN]

    # `Config#values` from a surface's list, of which `none` by itself is the empty one. A `String`
    # is a comma list; the entries of an array are taken as they are.
    def self.parse_values(given : Array(String) | String) : Array(String)
      values = given.is_a?(String) ? given.split(',').map(&.strip) : given
      values = values.reject(&.empty?).uniq!
      values.size == 1 && values[0].compare("none", case_insensitive: true) == 0 ? [] of String : values
    end

    # What a run that FINISHED with nothing found cannot see, said once by every surface: a
    # parameter that only acts on a value it was not sent with reads as absent. `values` are the
    # ones that went out and `skipped` where they did not (`Engine#values_sent`, `#values_skipped`).
    # Where every location refuses any name (`refused`), no value would have shown more.
    def self.nothing_found_note(values : Array(String), skipped : Array(Location) = [] of Location, *, refused : Bool = false) : String
      return "the target refuses any name that is added, so only one whose value came back in the refusal would have shown" if refused
      return "each name was sent with a random value, so a parameter that only reacts to a specific " \
             "one (debug=1, admin=true) does not show. To check, mine again with such values" if values.empty?
      where = skipped.empty? ? "" : " (not at #{skipped.map(&.label).join(", ")})"
      other = case values_after(values).first
              when "1", "true"         then "debug=1"
              when LikelyValues::TOKEN then "role=admin"
              when "0"                 then "ads=0"
              else                          "tab=billing"
              end
      "each name was sent with a random value and then with #{spell_values(values)}#{where}, so a parameter that only reacts to " \
      "another one (#{other}) does not show. To check, mine again with such a value"
    end

    # …and the values to do it with.
    def self.values_after(sent : Array(String)) : Array(String)
      left = DEFAULT_VALUES - sent
      return left unless left.empty?
      sent.includes?("0") ? ["admin"] : ["0", "false"]
    end

    # Fixed-length canary so no canary can be a substring of another (which would
    # wrongly attribute a reflection). "gq" + 8 lower-hex chars — all URL/JSON/header/cookie
    # safe, so it survives any location's encoding verbatim and reflects unchanged.
    module Canary
      LEN = 10 # "gq" + 8 hex

      def self.fresh : String
        "gq#{Random::Secure.hex(4)}"
      end

      # ── recognising a canary in captured bytes ──────────────────────────────────────
      # The token SHAPE is a correctness-linked invariant, not a cosmetic one: `Fingerprint`
      # decides reflection by whether a canary appears in the response, and `Inject` locates the
      # JSON spans a send seam must protect by the same tokens. If those two ever disagreed about
      # what a canary looks like, one would mint what the other cannot find. So the shape lives
      # HERE, beside `fresh` that mints it, and both scanners call it — no second definition to
      # drift from this one.

      # The 8 bytes at `from` are all lower-hex (0-9 a-f) — a `gq`+8-hex canary's tail. `from`+8
      # must be in bounds; every caller holds `i <= size - LEN`. `any_case` takes A-F as well.
      def self.hex_tail?(bytes : Bytes, from : Int32, any_case : Bool = false) : Bool
        i = 0
        while i < LEN - 2
          b = bytes.unsafe_fetch(from + i)
          b |= 0x20_u8 if any_case
          return false unless (b >= 0x30_u8 && b <= 0x39_u8) || (b >= 0x61_u8 && b <= 0x66_u8)
          i += 1
        end
        true
      end

      # Is `s` exactly a canary — `gq` + 8 lower-hex, `LEN` bytes and no more?
      def self.shaped?(s : String) : Bool
        return false unless s.bytesize == LEN
        b = s.to_slice
        b.unsafe_fetch(0) == 0x67_u8 && b.unsafe_fetch(1) == 0x71_u8 && hex_tail?(b, 2)
      end

      # Yield the start offset of every `gq`+8-hex canary token in `bytes`. `Slice(UInt8)#index`
      # is memchr, so the bytes BETWEEN candidate `g`s are skipped by libc a word at a time
      # rather than one Crystal comparison each — a `g` is ~2% of ordinary text, so the walk that
      # matters is the memchr, not this loop. No canary is a substring of another (fixed length)
      # and no lower-hex byte is `g`, so tokens never overlap and each start is yielded once.
      def self.each_token(bytes : Bytes, & : Int32 ->) : Nil
        return if bytes.size < LEN
        last = bytes.size - LEN
        i = 0
        while i <= last
          break unless found = bytes.index(0x67_u8, i)
          break if found > last
          i = found
          yield i if bytes.unsafe_fetch(i + 1) == 0x71_u8 && hex_tail?(bytes, i + 2)
          i += 1
        end
      end

      # The same for a canary the page upper-cased or capitalised (`GQ12AB…`, `Gq12ab…`): a
      # currency or country code comes back that way. `each_token` finds the one that was sent.
      def self.each_recased_token(bytes : Bytes, & : Int32 ->) : Nil
        return if bytes.size < LEN
        last = bytes.size - LEN
        i = 0
        while (found = bytes.index(0x47_u8, i)) && found <= last
          yield found if bytes.unsafe_fetch(found + 1) | 0x20 == 0x71_u8 && hex_tail?(bytes, found + 2, any_case: true)
          i = found + 1
        end
      end

      # `n` canaries from ONE CSPRNG draw. `fresh` costs a `getrandom` syscall per call, and
      # the miner mints one canary per candidate NAME — a bucket is 64 by default and up to
      # 1024 (`Config#bucket`), so a single bucket send was up to 1024 syscalls before a byte
      # went on the wire. Still `Random::Secure`, deliberately: a guessable canary produces a
      # false reflection, which is a correctness property of the miner and not a knob.
      def self.fresh_batch(n : Int32) : Array(String)
        return [] of String if n <= 0
        raw = Random::Secure.random_bytes(4 * n)
        Array(String).new(n) { |i| "gq#{raw[i * 4, 4].hexstring}" }
      end

      # Random names that almost certainly do not exist — for the per-location
      # baseline control (does the app react to ANY unknown param here?) and for the padding
      # that keeps every probe of the run the same width as that control.
      #
      # `len` is the name's total byte length, because the control has to be able to say what
      # a page does about the LENGTH of the names it is handed as distinct from how many of
      # them there were (`Baseline::Reference#echo`). Odd lengths get one extra hex digit and
      # are then trimmed, so the name is always exactly `len` bytes of two letters + lower hex.
      # The letters are any two, because a page that lists what it was sent in alphabetical order
      # has to put these names where it would put real ones: all behind the last row, they would
      # not show that a name moves every row below it. Not `g` first, which a canary begins with.
      #
      # `n` of them, GUARANTEED DISTINCT, from one CSPRNG draw. The names must be distinct: a
      # control bucket that carries the same name twice is one parameter NARROWER than the
      # probes measured against it, so on a page that reacts to how many parameters it was
      # handed, every single probe then shows the extra row and the whole wordlist bisects to
      # nothing (at the control length of 8 bytes — 3 random hex digits — a 128-wide bucket
      # collides 0.05% of the time, a 1024-wide one 2.85%). And one draw, not `n`: a padded
      # confirm round mints up to `bucket_size` of these BEFORE a byte goes on the wire, which
      # is the same `getrandom`-per-name cost `fresh_batch` exists to avoid.
      #
      # The last `INDEX_DIGITS` hex digits carry the index, so distinctness is by construction
      # rather than by luck. A name too short to hold them (len < 6) falls back to random and
      # is unique only by chance — no caller asks for one.
      INDEX_DIGITS = 3

      BOGUS_LEAD = "abcdefhijklmnopqrstuvwxyz"

      def self.bogus_batch(n : Int32, len : Int32) : Array(String)
        return [] of String if n <= 0
        size = len.clamp(3, 128)
        hex = (size - 1) // 2
        raw = Random::Secure.random_bytes(hex * n)
        lead = Random::Secure.random_bytes(2 * n)
        Array(String).new(n) do |i|
          name = "#{BOGUS_LEAD[lead[2 * i] % BOGUS_LEAD.size]}#{BOGUS_LEAD[lead[2 * i + 1] % BOGUS_LEAD.size]}#{raw[i * hex, hex].hexstring}"[0, size]
          next name if size < 2 + INDEX_DIGITS + 1
          "#{name[0, size - INDEX_DIGITS]}#{(i % 4096).to_s(16).rjust(INDEX_DIGITS, '0')}"
        end
      end

      # The same made-up name without a digit in it.
      def self.lettered(name : String) : String
        name.tr("0123456789", "ghijklmnop")
      end

      # Fewest letters and digits `like` makes up: `s` must not come out as another real name.
      LIKE_MIN = 4

      # A made-up name of the same shape as `name` (`pageSize` as `kqzxRtwm`), so that whatever a
      # page does to names of that length and make-up it does to both. What stands before the first
      # separator is kept: a target that takes any `x-…` takes this one too.
      def self.like(name : String) : String
        made_up(name.to_slice, family(name.to_slice))
      end

      # `bytes` with everything from `from` on made up.
      private def self.made_up(bytes : Bytes, from : Int32) : String
        shape = bytes[from..]
        short = {LIKE_MIN - shape.count(&.unsafe_chr.ascii_alphanumeric?), 0}.max
        raw = Random::Secure.random_bytes(short + shape.size)
        String.build(bytes.size + short) do |io|
          io.write(bytes[0, from])
          short.times { |i| io.write_byte(0x61_u8 + raw[i] % 26) }
          shape.each_with_index { |b, i| io.write_byte(redrawn(b, raw[short + i])) }
        end
      end

      # What `near` ends a word with, behind another letter than the word has there: few do.
      RARE = "jkqvxz"

      # One that also stands beside `name` in alphabetical order, begins with the same letters and is as
      # long (`pageSize` as `patxRtwm`): a page that sorts what it was sent, cuts it or groups it does the
      # same to both. It parts from `name` in the first word that `like` would make up, for a target
      # that takes any `x-forwarded-…`. Of a name as short as `id` it keeps the first letter, and
      # nothing of one with a `[`: what stands before that is a parameter by itself.
      def self.near(name : String) : String
        bytes = name.to_slice
        from = family(bytes)
        return made_up(bytes, from) if name.includes?('[') || !letter?(bytes[from]? || 0_u8)
        cut, last = word_tail(bytes, from)
        return made_up(bytes, from + 1) if cut == from
        raw = Random::Secure.random_bytes(bytes.size)
        String.build(bytes.size) do |io|
          bytes.each_with_index do |b, i|
            io.write_byte(
              case i
              when .<(cut) then b
              when cut     then beside(b, raw[i])
              when last    then RARE.byte_at(raw[i] % RARE.bytesize) & (b | 0xdf_u8)
              else              redrawn(b, raw[i])
              end)
          end
        end
      end

      # How much of `name` says what family it is of: up to its first separator.
      private def self.family(name : Bytes) : Int32
        from = name.index { |b| separator?(b) }.try(&.succ) || 0
        from == name.size ? 0 : from
      end

      # Where the last two letters are of the word at `from`, and of those behind it while it has fewer
      # than three. The same place twice when there are none.
      private def self.word_tail(name : Bytes, from : Int32) : {Int32, Int32}
        cut = last = from
        letters = 0
        (from...name.size).each do |i|
          b = name[i]
          break if letters > 2 && (separator?(b) || (0x41 <= b <= 0x5a && !(0x41 <= name[i - 1] <= 0x5a)))
          next unless letter?(b)
          cut, last = last, i
          letters += 1
        end
        letters > 2 ? {cut, last} : {from, from}
      end

      # One of the letters up to two places from `letter` in the alphabet.
      private def self.beside(letter : UInt8, drawn : UInt8) : UInt8
        step = {-2, -1, 1, 2}[drawn % 4]
        place = (letter & 0x1f).to_i
        place += (1..26).includes?(place + step) ? step : -2 * step
        (letter & 0xe0) | place.to_u8
      end

      private def self.letter?(b : UInt8) : Bool
        0x61 <= (b | 0x20) <= 0x7a
      end

      private def self.separator?(b : UInt8) : Bool
        b === '-' || b === '_' || b === '.' || b === ':'
      end

      # Another letter for a letter and another digit for a digit.
      private def self.redrawn(b : UInt8, drawn : UInt8) : UInt8
        case b
        when 0x61..0x7a then 0x61_u8 + drawn % 26
        when 0x41..0x5a then 0x41_u8 + drawn % 26
        when 0x30..0x39 then 0x30_u8 + drawn % 10
        else                 b
        end
      end
    end

    # All knobs for a run. A mutable class (the TUI config overlay binds one instance);
    # the engine only reads it.
    class Config
      property locations : Array(Location)
      property bucket_size : Hash(Location, Int32)
      property concurrency : Int32
      property rps : Float64?
      property throttle_ms : Int32?
      property timeout : Time::Span?
      # When to stop reading an event-stream response (#1631); nil reads it to the idle timeout.
      property sse : Repeater::StreamBound?
      property retries : Int32
      property retry_pause : Time::Span
      property stability_rounds : Int32 # baseline resends to learn tolerance
      property confirm_rounds : Int32   # isolate re-tests before Confirmed
      property max_requests : Int64?    # hard cap on total sends
      property user_wordlist : String?
      # Names to test FIRST, ahead of the built-in list and the user file — the parameter
      # inventory's neighbour names (#1231: seen on this host's other endpoints, absent from
      # this one). First so a `max_requests`-capped run spends its budget on the likeliest
      # guesses. Merged and de-duplicated by `Plan.build`, like the user file.
      property seed_names = [] of String
      # Values to send every name with that a random one did not find, one full pass for each: a
      # switch that only acts on its own (`debug=1`) shows no other way. nil leaves it to the
      # request (`values_for`), empty is none.
      property values : Array(String)?
      # The operator's per-request transform HOOK (#818/#846): an argv command that receives
      # the assembled request on stdin and returns the request to actually send on stdout. nil
      # = no hook, the default. This is the miner's answer to a signed API — an app that
      # requires every parameter to carry an HMAC, a signed envelope or a per-request nonce
      # rejects every raw candidate before the miner learns anything, so without a hook it
      # cannot be mined at all. The command is `ProcessHook`-run (no shell, argv exec'd
      # directly), the same primitive the Rewriter/Decoder/Probe seams use (P1). Validated at
      # `Plan.build` so a bad argv is a `PlanError` before the run starts, not a per-worker
      # surprise. See `Miner::HookBackend` for the timeout unit and where the cost lands.
      property hook : String?
      # The run's request-time macro (#1350): Repeater sessions replayed before a probe so a
      # per-request CSRF token or nonce is fresh when the probe resolves its `$BIND.NAME`. The
      # native answer to the rotating-token target the hook above reaches by forking a command.
      # nil is every run that came before. See `Miner::MacroBackend` for what a "request" is
      # here, and `Fuzz::Config#request_macro` — this is the same spec on the same terms.
      property request_macro : Gori::RequestMacro::Spec?
      property notify : NotifyMode
      # Reuse one connection across the run's sends instead of dialing a fresh one per probe —
      # `Repeater::ConnPool` on HTTP/1.1, `Repeater::H2Pool` on h2, both wired in `Plan.build`. ON by default, as it is for the
      # Fuzzer and Discover: a mine is a sweep — baseline calibration, one request per bucket,
      # then a bisection tree and `confirm_rounds` per finding — all at ONE origin, so without
      # pooling every one of those pays a TCP handshake and, on https, a TLS handshake before a
      # payload byte moves. Off is the right answer when the target behaves per-connection
      # (connection-scoped rate limits, a load balancer pinning by connection) or when the
      # keep-alive handling is itself what is being probed. On HTTP/1.1 reuse is still opt-in
      # PER MESSAGE inside the pool — a bucket whose wire body disagrees with its declared
      # length always gets a fresh socket (see `ConnPool.reusable_request?`). h2 needs no such
      # rule: every message is its own stream with its own framed DATA, so a mis-declared
      # length is malformed at the ORIGIN rather than a way to misframe the next probe, and it
      # retires the connection when the peer says so (see `H2Pool.reusable_request?`).
      property? keep_alive : Bool
      # Append a unique cache-busting query parameter (`__gcb=<rand>`) to every probe the run
      # sends — baseline calibration, bucket probes and confirmation rounds alike — so mining a
      # CACHEABLE endpoint neither reads a shared cache's stored response (which would answer a
      # fresh probe with a stale body and wreck the diff) nor writes the probe INTO that cache
      # under a key a real user hits. ON by default: a miner that silently poisons the cache the
      # target's users share is the kind of collateral an authorised test must not leave behind.
      # Off is the escape hatch for an endpoint that keys on `__gcb` (vanishingly rare) or an
      # operator deliberately probing cache behaviour. gori-authored decoration on gori's OWN
      # probe, never operator bytes being replayed (P7) — see `Miner::CachebusterBackend`.
      property? cachebuster : Bool

      # Per-Burp ceilings; query/form are additionally clamped by the URL byte budget
      # in Inject so a stuffed line can't exceed common request-line limits.
      DEFAULT_BUCKETS = Hash(Location, Int32){
        Location::Json      => 256,
        Location::Query     => 128,
        Location::Form      => 128,
        Location::Multipart => 128,
        Location::Headers   => 64,
        Location::Cookies   => 64,
      }

      def initialize(@locations = [Location::Query],
                     @bucket_size = DEFAULT_BUCKETS.dup,
                     @concurrency = 10, @rps = nil, @throttle_ms = nil,
                     @timeout = nil, @retries = 1, @retry_pause = 500.milliseconds,
                     @stability_rounds = 4, @confirm_rounds = 2, @max_requests = nil,
                     @user_wordlist = nil,
                     @hook = nil,
                     @notify = NotifyMode::WhenFound, @keep_alive = true,
                     @request_macro = nil, @sse = Repeater::StreamBound::SWEEP,
                     @cachebuster = true, @values = nil)
      end

      # The extra values a run of `request` sends. Left to the request, a method that writes gets
      # none: `admin=true` could be taken at its word.
      def values_for(request : Bytes) : Array(String)
        chosen = values || (Miner.write_method(request) ? [] of String : DEFAULT_VALUES)
        chosen.reject(&.empty?).uniq!
      end

      def bucket_for(loc : Location) : Int32
        (@bucket_size[loc]? || 64).clamp(1, 1024)
      end

      # The two rounds knobs no surface sets, so a value outside these comes from a foreign
      # session row (an imported archive). Calibration sends `stability_rounds` copies of the
      # baseline in one wave before any candidate, and `confirm_rounds` is per finding, so an
      # unbounded one was hidden load on the target (and a 2^31 probe array). 32 and 16 are
      # 8× the defaults (4 and 2): tolerance has settled long before, and a 16-round confirm
      # already wants 9 agreeing re-tests. 0 confirm rounds is the engine's own "skip" reading.
      STABILITY_ROUNDS = 1..32
      CONFIRM_ROUNDS   = 0..16

      def effective_stability_rounds : Int32
        @stability_rounds.clamp(STABILITY_ROUNDS)
      end

      def effective_confirm_rounds : Int32
        @confirm_rounds.clamp(CONFIRM_ROUNDS)
      end
    end
  end
end
