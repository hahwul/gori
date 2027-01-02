require "../proxy/codec/content_decode"
require "../proxy/h2/grpc"
require "../intercept_filter"
require "../repeater/engine"
require "../ascii_bytes"
require "../utf8"
require "../llm_call"
require "./shape"
require "./response_page"
require "./sample_facts"
require "./raw_echo"
require "./extractor"

module Gori::Fuzz
  # gRPC facts a fuzz run needs off raw wire bytes: the CALL's outcome (which for gRPC is
  # never the h2 `:status` — that is 200 by definition — but the `grpc-status` /
  # `grpc-message` trailers the Assembler merges into the response head, or, for grpc-web,
  # the TRAILER frame inside the body), and whether an OUTGOING request's body still frames
  # as gRPC after a payload was spliced into it.
  #
  # Both answers already existed one surface away — `run show --format json`, MCP `get_flow`,
  # the Repeater head and the TUI transcript all read them off a STORED flow through
  # `Proxy::H2::Grpc` — and the fuzz result row was the one place they were thrown away. So
  # this is a projection over the same `Grpc` primitives, not a second parser: a sweep against
  # an origin that answers `grpc-status: 7 PERMISSION_DENIED` to every call used to be
  # byte-identical to one against an origin that allowed them all.
  module GrpcVerdict
    # Lowercase needles for the allocation-free pre-checks. `String.new(head)` is only paid
    # by a response that really carries a gRPC status, so a non-gRPC sweep costs one byte
    # scan per response and nothing else.
    STATUS_NEEDLE = "grpc-status".to_slice
    # The other place a call's outcome can be: grpc-web declares itself in the content-type
    # and then ships its trailers INSIDE the body. Scanned for before the body is looked at,
    # so an ordinary HTTP response still costs one allocation-free pass and nothing else.
    WEB_NEEDLE = "grpc-web".to_slice

    # `{grpc-status, grpc-message}` for a response, or `{nil, nil}` when it carries no gRPC
    # status at all (an ordinary HTTP response, or a gRPC one whose origin sent no trailer —
    # the TUI calls that last case out as `⚠ no grpc-status trailer`).
    #
    # LAST value wins, matching `Codec::Message#get?`'s `reverse_each`: the trailers are
    # merged in after the initial HEADERS block, and the gRPC rule is that the trailer is the
    # call's real status — an origin that "promotes" a `grpc-status: 0` into the head must not
    # be able to hide the 7 it actually sent.
    #
    # `body` is REQUIRED, and is not a widening of an otherwise head-only reader: for grpc-web
    # the body is the ONLY place the outcome exists. Native gRPC ends a call in HTTP/2
    # trailers, which reach every reader here already merged into the head; grpc-web is
    # HTTP/1-shaped and carries the same two keys as an in-band TRAILER frame. So a grpc-web
    # sweep against an origin that answered `grpc-status: 7 PERMISSION_DENIED` to every call
    # was byte-identical to one against an origin that allowed them all — the exact failure
    # this module was written to remove, one transport over. No default argument: a caller
    # that has a response has its body too, and a default is how a surface goes on quietly
    # answering the old way.
    def self.response(head : Bytes?, body : Bytes?) : {Int32?, String?}
      return {nil, nil} unless head
      if AsciiBytes.contains_ci?(head, STATUS_NEEDLE)
        code = nil.as(Int32?)
        msg = nil.as(String?)
        # scrub: a head is wire bytes and a hostile `grpc-message` is not guaranteed to be
        # valid UTF-8 — best-effort parsing, never a raise on the result path.
        String.new(head).scrub.each_line do |raw|
          line = raw.rstrip
          next unless idx = line.index(':')
          value = line[(idx + 1)..].strip
          case line[0, idx].strip.downcase
          when "grpc-status"  then code = Proxy::H2::Grpc.parse_status(value)
          when "grpc-message" then msg = value.presence
          end
        end
        # The head answered. A Trailers-Only grpc-web response lands here too, which is why
        # this wins over the body rather than the other way round.
        return {code, msg} if code
      end
      return {nil, nil} unless body && AsciiBytes.contains_ci?(head, WEB_NEEDLE)
      Proxy::H2::Grpc.trailer_status(Gori::MediaType.of(head), body)
    end

    # `response` over a WIRE body — one still carrying its `Content-Encoding`, as a
    # `Repeater::Result` and a stored flow do. grpc-web's outcome is a frame INSIDE the body,
    # and an origin is free to gzip that body like any other, so reading the trailer frame off
    # the coded octets finds nothing and a denied call reads as one with no status at all. The
    # decode is paid only past every cheap answer: a head that already carries the status, a
    # response that is not grpc-web.
    def self.response_wire(head : Bytes?, body : Bytes?) : {Int32?, String?}
      verdict = response(head, nil)
      return verdict if verdict[0] || body.nil? || !head || !AsciiBytes.contains_ci?(head, WEB_NEEDLE)
      Proxy::H2::Grpc.wire_trailer_status(head, body)
    end

    # Does this REQUEST declare a gRPC content-type? Read once per run off the template's
    # baseline rendering, never per request.
    def self.grpc_request?(request : Bytes) : Bool
      Proxy::H2::Grpc.grpc?(header(request, "content-type"))
    end

    # The declared content-type STRING, for a caller that needs more than the two predicates
    # around it. `Fuzz::GrpcFieldTemplate` has three refusals to tell apart — not gRPC at all,
    # gRPC but grpc-web-TEXT, gRPC but already mis-framed — and they carry different remedies,
    # so answering them from one boolean would name the wrong fix. Read once per plan, like
    # everything else here.
    def self.content_type(request : Bytes) : String?
      header(request, "content-type")
    end

    # Tail bytes of the request body that are NOT a complete gRPC frame — `Grpc.scan`'s
    # residual, i.e. "a length prefix claiming more than arrived". 0 for a body that frames
    # cleanly and for a request with no body at all.
    def self.residual(request : Bytes) : Int32
      body = body(request)
      return 0 unless body && !body.empty?
      # `scan_body`: grpc-web-text carries its frames base64-encoded, so scanning the raw
      # bytes reports a residual for a perfectly well-framed request — which made
      # `framed_template?` false and turned the whole gRPC verdict OFF for every grpc-web-text
      # sweep, silently.
      Proxy::H2::Grpc.scan_body(header(request, "content-type"), body)[1]
    end

    # A template whose gRPC framing a payload can INVALIDATE: it declares a gRPC
    # content-type and its seed body frames cleanly. A seed that was already mis-framed is
    # the operator's own deliberate parser test (see `Grpc.scan`'s comment), so a run over it
    # has nothing to report.
    def self.framed_template?(request : Bytes) : Bool
      grpc_request?(request) && residual(request) == 0
    end

    # A template this run may RE-length-prefix under `reframe_grpc`: `framed_template?` (a
    # gRPC content-type over a seed body that frames CLEANLY) minus grpc-web-TEXT, whose
    # frames are base64 on the wire — see `Grpc.reframe_body`.
    #
    # The clean-seed half is not a leftover of the warning's logic, it is the same argument in
    # the other direction: a seed that was ALREADY mis-framed is the operator's own parser
    # test, so "recompute the prefix after a payload changes the message" has nothing to
    # recompute there and would only DESTROY the test. Read ONCE per run — see
    # `Generator#initialize`.
    def self.reframable_template?(request : Bytes) : Bool
      framed_template?(request) && !Proxy::H2::Grpc.web_text?(header(request, "content-type"))
    end

    # A rendered request with its gRPC length prefix recomputed over the body it actually
    # carries, or the request UNCHANGED when there is nothing unambiguous to do (see
    # `Grpc.reframe`). Only ever called on a run whose template `reframable_template?`
    # accepted, so the content-type re-read is the only per-request head scan it adds.
    #
    # SIZE-PRESERVING, which is why `Generator#emit` can run it after `ContentLength.sync_at`
    # without moving a single payload span and without invalidating the Content-Length that
    # pass just wrote.
    def self.reframe(request : Bytes) : Bytes
      body = body(request)
      return request unless body && !body.empty?
      framed = Proxy::H2::Grpc.reframe_body(header(request, "content-type"), body)
      return request unless framed
      reframed = request.dup
      framed.copy_to(reframed[request.size - body.size, body.size])
      reframed
    end

    # The body slice of a raw request, or nil when there is no head/body boundary. Same
    # LFLF-or-CRLFCRLF rule as `Env.head_body_separator` — a bare-LF head is a desync
    # primitive the fuzzer deliberately crafts, and it still has a body.
    def self.body(request : Bytes) : Bytes?
      sep, width = boundary(request)
      return nil unless sep
      start = sep + width
      start >= request.size ? Bytes.empty : request[start, request.size - start]
    end

    # First value of a header field in the request head, or nil. Only ever called once per
    # run, so it takes the simple String path rather than a byte scan.
    private def self.header(request : Bytes, name : String) : String?
      sep, _ = boundary(request)
      head = sep ? request[0, sep] : request
      String.new(head).scrub.each_line do |raw|
        line = raw.rstrip
        next unless idx = line.index(':')
        return line[(idx + 1)..].strip if line[0, idx].strip.downcase == name
      end
      nil
    end

    private def self.boundary(bytes : Bytes) : {Int32?, Int32}
      i = 0
      while i + 1 < bytes.size
        return {i, 2} if bytes[i] == 0x0a_u8 && bytes[i + 1] == 0x0a_u8
        if i + 3 < bytes.size && bytes[i] == 0x0d_u8 && bytes[i + 1] == 0x0a_u8 &&
           bytes[i + 2] == 0x0d_u8 && bytes[i + 3] == 0x0a_u8
          return {i, 4}
        end
        i += 1
      end
      {nil, 0}
    end
  end

  # Decoded-response metrics for one send.
  record Metrics,
    status : Int32?,
    length : Int64,
    words : Int32,
    lines : Int32,
    duration_us : Int64

  # One auto-calibration sample: the metrics of a synthetic (nonce-payloaded) baseline
  # response, tagged with how much payload text was injected across every marked
  # position for THAT sample. `payload_len` is what lets Matcher.reflects_length?
  # tell "this target's response length legitimately tracks payload length" (reflection)
  # apart from "this target's response length is just noisy" (needs a wider sample set).
  # `passes` is whether the sample itself met the run's match dimensions (`Matcher#sample`):
  # only such a sample may call a row noise, see `Matcher#noise?`.
  # `position` is the sniper position the sample filled, nil when it filled every position.
  # `masked` is {length, words} with the sample's nonce masked (`Shape.masked_metrics`).
  # `body` is the decoded page, kept when it is markup (`Matcher#keep_sample_body`): what the
  # page says without any payload, which `RawEcho` holds an echo against.
  # `facts` is what the answer says beside its size, held only until the set is assigned
  # (`SampleAgreement`). `grpc_status` is the call's outcome, which `metrics` cannot tell: every
  # gRPC response is a 200.
  record BaselineSample, metrics : Metrics, payload_len : Int32, passes : Bool = true,
    position : Int32? = nil, masked : {Int64, Int32}? = nil, body : Bytes? = nil,
    facts : SampleFacts? = nil, grpc_status : Int32? = nil do
    def outcome : Outcome
      {metrics.status, grpc_status}
    end
  end

  # The HTTP status and the gRPC one. Calibration never compares across two of these.
  alias Outcome = {Int32?, Int32?}

  # Apply one `stop_on` term to a condition matcher, returning an error SENTENCE or nil — the
  # one home for the `DIM:SPEC` grammar the CLI (`--stop-on`) and the TUI Advanced row share
  # (MCP names its dimensions as a JSON object and builds the matcher directly). A leading `!`
  # makes the term a FILTER, so `!regex:Invalid password` stops when the body no longer carries
  # it — the matcher's own way of expressing "missing". The SPEC keeps every colon after the
  # first, so a regex may contain them. It never raises and never aborts: a value-level typo
  # (`status:2OO`) parses lenient here and is caught by `Matcher#spec_error`, exactly as a
  # `--mc 2OO` is; only a bad DIMENSION or an uncompilable regex is reported here.
  # The non-regex `stop_on` dimensions, each as {set-match, set-filter, get-match, get-filter}
  # — ONE table, so a dimension added here is both settable and refused when repeated; a
  # table rather than a `case` so `apply_stop_term` stays one lookup, not one branch per
  # dimension.
  # `regex` is not here: it compiles its value, which the plain string setters do not.
  STOP_DIMENSIONS = {
    "status" => {->(m : Matcher, v : String) { m.match_status = v }, ->(m : Matcher, v : String) { m.filter_status = v },
                 ->(m : Matcher) { m.match_status }, ->(m : Matcher) { m.filter_status }},
    "grpc" => {->(m : Matcher, v : String) { m.match_grpc = v }, ->(m : Matcher, v : String) { m.filter_grpc = v },
               ->(m : Matcher) { m.match_grpc }, ->(m : Matcher) { m.filter_grpc }},
    "size" => {->(m : Matcher, v : String) { m.match_size = v }, ->(m : Matcher, v : String) { m.filter_size = v },
               ->(m : Matcher) { m.match_size }, ->(m : Matcher) { m.filter_size }},
    "words" => {->(m : Matcher, v : String) { m.match_words = v }, ->(m : Matcher, v : String) { m.filter_words = v },
                ->(m : Matcher) { m.match_words }, ->(m : Matcher) { m.filter_words }},
    "lines" => {->(m : Matcher, v : String) { m.match_lines = v }, ->(m : Matcher, v : String) { m.filter_lines = v },
                ->(m : Matcher) { m.match_lines }, ->(m : Matcher) { m.filter_lines }},
    "time" => {->(m : Matcher, v : String) { m.match_time = v }, ->(m : Matcher, v : String) { m.filter_time = v },
               ->(m : Matcher) { m.match_time }, ->(m : Matcher) { m.filter_time }},
    "header" => {->(m : Matcher, v : String) { m.match_header = v }, ->(m : Matcher, v : String) { m.filter_header = v },
                 ->(m : Matcher) { m.match_header }, ->(m : Matcher) { m.filter_header }},
  }

  def self.apply_stop_term(spec : String, m : Matcher) : String?
    neg = spec.starts_with?('!')
    dim, sep, val = (neg ? spec[1..] : spec).partition(':')
    return "stop_on term #{spec.inspect}: use DIM:SPEC (e.g. regex:admin, status:200, !regex:Invalid password)" if sep.empty?
    return "stop_on term #{spec.inspect}: empty value" if val.blank?
    key = dim.strip.downcase
    return apply_stop_regex(m, val, neg) if key == "regex"
    setters = STOP_DIMENSIONS[key]?
    unless setters
      return "stop_on term #{spec.inspect}: unknown dimension #{dim.inspect} " \
             "(status|grpc|size|words|lines|time|header|regex, optionally !-negated)"
    end
    return stop_term_repeated(spec, key) if stop_term_set?(m, key, neg)
    (neg ? setters[1] : setters[0]).call(m, val)
    nil
  end

  private def self.apply_stop_regex(m : Matcher, val : String, neg : Bool) : String?
    return stop_term_repeated(val, "regex") if (neg ? m.filter_regex : m.match_regex)
    re = (Regex.new(val) rescue nil)
    return "stop_on regex #{val.inspect} is not a valid regular expression" unless re
    neg ? (m.filter_regex = re) : (m.match_regex = re)
    nil
  end

  # A second term on the same side of the same dimension used to REPLACE the first:
  # `--stop-on status:500 --stop-on status:302` kept only 302, and a 500 never stopped the run.
  # Terms of different dimensions AND, so a repeat is refused rather than guessed at.
  private def self.stop_term_set?(m : Matcher, key : String, neg : Bool) : Bool
    return false unless dim = STOP_DIMENSIONS[key]?
    current = (neg ? dim[3] : dim[2]).call(m)
    !current.nil? && !current.blank?
  end

  private def self.stop_term_repeated(spec : String, key : String) : String
    hint = case key
           when "regex"  then "join them into one pattern (a|b)"
           when "header" then "a header term is one substring; use regex:(a|b) for either"
           else               "list the values in one term (#{key}:500,302)"
           end
    "stop_on term #{spec.inspect}: #{key} is already set by an earlier term — #{hint}"
  end

  # Decides whether a response is "interesting" and extracts a value from it.
  # A result is MATCHED when every active matcher dimension passes AND no filter dimension
  # passes, as in ffuf/Burp. Auto-calibration differs from ffuf's `-ac`, whose derived filters
  # drop explicit matches too: here a row is calibration noise only when it looks like a sample
  # that ALSO met the match dimensions (see `noise?`). Each dimension is a comma-list spec
  # supporting exact (`200`), range (`200-299`), comparator (`>=400`), and — for
  # status — class (`2xx`). Metrics are computed over the DECODED body (gzip/br/…),
  # falling back to the raw body when a codec isn't built in.
  class Matcher
    # Each match/filter spec string is set ONCE (CLI run.cr / TUI fuzzer_view.cr / MCP
    # tools.cr) and then evaluated on EVERY response. Keep the raw string (the TUI reads it
    # back verbatim for the config screen + JSON persist) but precompile it into a parsed
    # term list, so the per-response hot path does zero split/strip/to_i64 work and allocates
    # nothing. Recompiled on assignment, so a mid-run TUI re-apply stays correct. A spec
    # with no term in it (nil, blank, commas alone) compiles to nil ⇒ treated as absent (the
    # `default` is returned) — so a match dimension stays "unconstrained"
    # rather than flipping to "reject everything".
    macro num_spec(name)
      getter {{ name.id }} : String?
      @{{ name.id }}_c : Array(NumTerm)?

      def {{ name.id }}=(v : String?)
        @{{ name.id }} = v
        @{{ name.id }}_c = v.try { |spec| Predicate.compile_num(spec) }
      end
    end

    macro status_spec(name)
      getter {{ name.id }} : String?
      @{{ name.id }}_c : Array(StatusTerm)?

      def {{ name.id }}=(v : String?)
        @{{ name.id }} = v
        @{{ name.id }}_c = v.try { |spec| Predicate.compile_status(spec) }
      end
    end

    status_spec match_status
    status_spec filter_status
    # gRPC call status (`grpc-status`), the dimension the h2 `:status` cannot express: for a
    # gRPC target EVERY response is 200, so `--mc`/`--fc` — and every downstream reading of
    # `status` — cannot separate a granted call from `7 PERMISSION_DENIED`. Compiled as a
    # NUMERIC spec rather than a status one (`2xx` classes are meaningless for a gRPC code,
    # while `7`, `>0` and `1-16` are exactly the useful forms). Absent = unconstrained, so a
    # non-gRPC run is unaffected.
    num_spec match_grpc
    num_spec filter_grpc
    num_spec match_size
    num_spec filter_size
    num_spec match_words
    num_spec filter_words
    num_spec match_lines
    num_spec filter_lines
    # Round-trip time in MILLISECONDS, the dimension every other one here is blind to: a
    # time-based blind injection (`' OR SLEEP(5)--`, `; ping -c 10 127.0.0.1`, a `pg_sleep`)
    # answers with the SAME status, the same byte length, the same words and the same body as
    # the payload that did nothing. The only thing it changes is how long the origin took, and
    # `Metrics`/`Result` have carried `duration_us` since the Fuzzer landed while no surface
    # could name it — so the one payload class whose whole signal is timing was the one class
    # a run could not express.
    #
    # MILLISECONDS rather than the stored microseconds because that is the unit the operator
    # thinks and types in (`--mt '>=5000'` for a 5-second sleep, the same unit MCP's
    # `timeout_ms` already uses); microseconds would make every useful threshold a
    # seven-digit number. Compiled as a NUMERIC spec, so ranges (`4500-6000`) and comparators
    # (`>=5000`) both work — the two shapes a timing threshold actually wants.
    #
    # A timing dimension is noisy by nature (a shared origin, a slow hop, one unlucky GC
    # pause), so it is a matcher, not a verdict: `--mt` narrows a sweep to the rows worth
    # re-sending by hand, exactly as `--ms` does. Nothing here calls a slow response a finding.
    num_spec match_time
    num_spec filter_time

    # The surfaces hand over the operator's own `Regex` (its `source` is what the TUI saves),
    # and the per-response match runs a `SafeRegexp.budgeted` twin under `within_budget` (P6):
    # PCRE2's match limit resets at every start position, so one `--mr` over a body could hold
    # the scheduler thread for seconds on every response. A pattern that cannot carry the
    # budget keeps running bare, as it did before.
    getter match_regex : Regex?
    getter filter_regex : Regex?
    @match_budgeted : Regex?
    @filter_budgeted : Regex?

    def match_regex=(re : Regex?)
      @match_regex = re
      @match_budgeted = re.try { |r| Gori::SafeRegexp.budgeted(r.source) rescue r }
    end

    def filter_regex=(re : Regex?)
      @filter_regex = re
      @filter_budgeted = re.try { |r| Gori::SafeRegexp.budgeted(r.source) rescue r }
    end

    # Substring over the response head. Cache the lowercased needle ONCE on assignment
    # (like the num_spec/status_spec setters) so the per-response check neither re-lowercases
    # the needle nor materializes a downcased head String — it byte-scans the raw head.
    #
    # ONE macro for the two, and `filter_header` exists at all because a HEADER dimension with
    # only a matcher half was the odd one out: every other dimension here (status, grpc, size,
    # words, lines, regex) carries both, `fuzz_conditions` on MCP feeds `match` and `filter`
    # off the SAME parsed shape, and a `filter: {header: …}` that quietly did nothing is the
    # silent-ignore this file spends its comments avoiding. The response head is also where
    # the noise lives on a real sweep — a `Set-Cookie` on every WAF challenge, an
    # `X-Cache: HIT` — so filtering on it is the more useful half of the pair, not the
    # decorative one.
    macro header_spec(name)
      getter {{ name.id }} : String?
      @{{ name.id }}_lc : Bytes?

      def {{ name.id }}=(v : String?)
        @{{ name.id }} = v
        @{{ name.id }}_lc = (v && !v.empty?) ? v.downcase.to_slice : nil
      end
    end

    header_spec match_header
    header_spec filter_header

    # The run's named extractors (#1592), in column order; the old single `extract` regex is
    # extractor 0 (`Extractor.legacy`). Their regexes are compiled ONCE here, budgeted, never
    # per response.
    getter extractors = [] of Extractor
    @extract_res = [] of Regex?
    @extract_text = false

    def extractors=(list : Array(Extractor))
      @extractors = list
      # A pattern that will not carry the budget is refused by `Extractor.parse`; nil here is
      # the backstop, and `TokenExtract.regex` answers it with a nil cell.
      @extract_res = list.map { |e| e.loc.kind.regex? ? (Gori::SafeRegexp.budgeted(e.loc.selector) rescue nil) : nil }
      @extract_text = list.any?(&.loc.kind.text_only?)
      @pages.clear # their values are the previous list's
    end

    # One calibration set and what is derived from it, computed when the set is assigned and
    # never on the per-response path: `echoes`, what the samples agree on, and the
    # half-widths of the baseline bands (see `Matcher.tolerance`), all 0 for one sample.
    struct Calibration
      getter samples : Array(BaselineSample)
      # How many times the target's page repeats the payload, 0 when its length does not follow
      # the payload's (see `Matcher.echoes`).
      getter echoes : Int32
      getter len_tol : Int64
      getter word_tol : Int64
      getter line_tol : Int64
      getter masked_len_tol : Int64
      getter masked_word_tol : Int64
      # How far a length without its `echoes` may be from a sample's: not at all when the
      # samples agree. Once they do not, the full `LEN_JITTER_FLOOR`, since a target counts as
      # echoing only when its samples stayed within `LENGTH_TOLERANCE` of each other, which says
      # little about the next hundred rows.
      getter echo_tol : Int64
      # The samples that may call a row noise, and what they agree on.
      getter vetoes : Hash(Outcome, Array(BaselineSample))
      getter agreements : Hash(Outcome, SampleAgreement)

      # `pools` is what the run's sets said together (`SampleAgreement::Pool`).
      def initialize(samples : Array(BaselineSample), pools : Hash(Outcome, SampleAgreement::Pool)? = nil)
        @samples = samples.map(&.copy_with(facts: nil))
        @vetoes = @samples.select(&.passes).group_by(&.outcome)
        @echoes = Matcher.echoes(samples)
        @len_tol = Matcher.tolerance(samples.map(&.metrics.length), LEN_JITTER_FLOOR)
        @word_tol = Matcher.tolerance(samples.map(&.metrics.words.to_i64), COUNT_JITTER_FLOOR)
        @line_tol = Matcher.tolerance(samples.map(&.metrics.lines.to_i64), COUNT_JITTER_FLOOR)
        masked = samples.compact_map(&.masked)
        @masked_len_tol = Matcher.tolerance(masked.map(&.[0]), LEN_JITTER_FLOOR)
        @masked_word_tol = Matcher.tolerance(masked.map(&.[1].to_i64), COUNT_JITTER_FLOOR)
        @echo_tol = samples.map { |b| bare_length(b) }.uniq!.size == 1 ? 0_i64 : LEN_JITTER_FLOOR
        @agreements = {} of Outcome => SampleAgreement
        Matcher.by_outcome(samples).each do |outcome, alike|
          pool = pools.try(&.[outcome]?) || SampleAgreement::Pool.new([alike])
          SampleAgreement.of(alike, pool).try { |a| @agreements[outcome] = a }
        end
      end

      # The length of the sample's page with every echo of its payload gone.
      def bare_length(sample : BaselineSample) : Int64
        sample.metrics.length - @echoes.to_i64 * sample.payload_len
      end
    end

    # The calibration sets (see Engine#calibrate_baseline), keyed by the sniper position their
    # samples filled, or nil for samples that filled every position. A sniper row is compared
    # with its own position's samples only: a 403 sampled with a nonce in the CSRF position says
    # nothing about a 403 on another one. No set = no calibration collected (auto-calibration
    # off, or every calibration send failed), which `noise?` treats as off.
    @calibrations = {} of Int32? => Calibration
    property? auto_calibrate : Bool
    property keep_bodies : Symbol # :none | :matched | :all

    # A SEPARATE match/filter predicate whose match ENDS the run — the `stop_on` condition
    # (issue #1240), independent of this matcher's own dimensions. A run can `--mc 200` while
    # it stops on `--stop-on 'regex:Welcome admin'`, or on `--stop-on '!regex:Invalid
    # password'` (the body no longer contains it) — the latter is a filter_regex with no match
    # spec, exactly as `Matcher` already expresses "missing".
    #
    # It is a `Matcher`, not a second parser, so its grammar and its `spec_error` are this
    # file's; but it is NEVER built from its own decode. `Matcher#build` asks its `decide` about
    # the SAME page it read for the run's own verdict — a second decode per response would
    # double the hot path (P6). nil = no stop condition, which is every run that came before.
    property stop_condition : Matcher? = nil

    # The template is a gRPC request whose SEED body frames cleanly (set once by
    # `Fuzz::Plan.build` — see `GrpcVerdict.framed_template?`). While it is on, every rendered
    # request is re-scanned and the ones a payload left MIS-framed are counted below.
    #
    # gori does not touch the bytes either way (P7: the operator's payload goes out verbatim),
    # but it resyncs `Content-Length` by default and says so loudly, while the gRPC 5-byte
    # length prefix — the same kind of declaration — got neither the resync nor a word: a
    # sweep whose payloads change the message length puts a prefix claiming the OLD length on
    # the wire, a real gRPC server rejects it, and gori reported `3 sent · 0 errors`. So the
    # verdict is computed and named ONCE per run instead of changing what leaves the machine.
    property? grpc_template : Bool = false
    # Rendered requests scanned (the denominator of the notice) and how many of them left the
    # length prefix stale, plus the first `Grpc.framing_error` sentence. Zero on every
    # non-gRPC run, so no surface grows a line it did not have.
    getter grpc_requests : Int64 = 0_i64
    getter grpc_stale : Int64 = 0_i64
    getter grpc_stale_reason : String? = nil
    # Rows the origin answered as a rate limit (`Fuzz::Progress#limited`). Counted here because
    # `build` is the one place every row's raw response passes.
    getter limited : Int64 = 0_i64
    # Rows that passed the run's own rules and that `--ac` dropped as the target's noise, and
    # rows it would have dropped but for the payload's own markup in them (`RawEcho`).
    getter calibrated_out : Int64 = 0_i64
    getter raw_echoes : Int64 = 0_i64
    @shape_ids = Shape::Ids.new
    @pages = ResponsePages.new
    @sample_bytes = 0

    def initialize(@keep_bodies : Symbol = :matched, @auto_calibrate : Bool = false)
    end

    # The copy a run owns (`Fuzz::Plan.build`). The TUI's CONFIG and ADVANCED cards keep
    # writing the matcher they were handed, so a run that shared it changed what it matched
    # and stopped on while it ran. The copy also keeps what a run writes (the calibration
    # baseline, the gRPC counters) off the form's instance.
    #
    # `dup` is shallow. Each spec setter swaps in a freshly compiled value, a `Regex` does not
    # change, and the arrays are copied below. So no later edit to the original reaches the copy.
    def snapshot : Matcher
      copy = dup
      copy.snapshot_owned!
      copy
    end

    protected def snapshot_owned! : Nil
      @extractors = @extractors.dup
      @extract_res = @extract_res.dup
      @calibrations = @calibrations.dup
      @stop_condition = @stop_condition.try(&.snapshot)
      @shape_ids = Shape::Ids.new
      @pages = ResponsePages.new
    end

    # Every calibration sample, in the order the sets were assigned.
    def baseline : Array(BaselineSample)
      @calibrations.values.flat_map(&.samples)
    end

    def baseline=(samples : Array(BaselineSample)) : Nil
      sets = samples.group_by(&.position)
      said = {} of Outcome => Array(Array(SampleFacts))
      sets.each_value do |set|
        Matcher.by_outcome(set).each { |outcome, alike| (said[outcome] ||= [] of Array(SampleFacts)) << alike }
      end
      pools = said.transform_values { |alike| SampleAgreement::Pool.new(alike) }
      @calibrations = sets.transform_values { |set| Calibration.new(set, pools) }
    end

    # What the samples that may call a row noise said, by their outcome.
    def self.by_outcome(samples : Array(BaselineSample)) : Hash(Outcome, Array(SampleFacts))
      samples.select(&.passes).group_by(&.outcome).transform_values(&.compact_map(&.facts))
    end

    # The all-position calibration set's derived values (see `Calibration`).
    def reflects_length? : Bool
      @calibrations[nil]?.try(&.echoes) == 1
    end

    def len_tol : Int64
      @calibrations[nil]?.try(&.len_tol) || 0_i64
    end

    def word_tol : Int64
      @calibrations[nil]?.try(&.word_tol) || 0_i64
    end

    def line_tol : Int64
      @calibrations[nil]?.try(&.line_tol) || 0_i64
    end

    # A generous per-pair slack (bytes) for the length-tracks-payload check below — covers
    # HTML-entity re-encoding of a few nonce characters, off-by-one wrapper text, etc.
    # without being wide enough to misclassify genuinely-noisy (non-reflecting) targets.
    LENGTH_TOLERANCE = 4_i64

    # ── the baseline's own jitter ────────────────────────────────────────────
    #
    # `baseline_matches?` used to compare EXACTLY (`length == b.length && words == b.words`),
    # which answers the discrete case perfectly and the continuous one not at all. A target
    # that embeds anything per-response — a request id, a rendering time, a CSRF token, a
    # cache-age — has no finite set of shapes for six samples to enumerate, so every sampled
    # length was a length no sweep response would ever hit again, `--ac` suppressed NOTHING,
    # and the operator got a page of false positives from the flag whose whole job is to
    # remove them. (The rotating-banner case the multi-sample baseline fixed is the OTHER
    # failure; both are real and they want different answers.)
    #
    # So a sample is now a small BAND rather than a point, and the band's width is the
    # variability the target ITSELF demonstrated across the calibration samples — never a
    # constant this file invented. Two properties follow, and they are the reason it is safe:
    #
    #   * A target whose samples were byte-identical gets width 0, i.e. exact equality —
    #     bit-for-bit the old behaviour, on every stable target there is.
    #   * A target that jittered by N bytes gets width ≤ N. gori can only ever suppress a
    #     response the target's own noise could have produced.
    #
    # Two statistics, and BOTH are deliberately robust to one odd sample, because a
    # calibration set of six against a live target reliably contains one: a cached error page,
    # an A/B variant, a debug dump.
    #
    #   * the width is the LARGEST GAP between consecutive sorted samples, not the full
    #     min-to-max spread. Since a response is compared against EVERY sample, the bands only
    #     have to bridge the gaps BETWEEN them for their union to cover the target's noise —
    #     and the full spread is a wildly wrong number when the samples are multi-modal.
    #   * the cap's scale is the sample in the MIDDLE, not the largest. `2% of the biggest
    #     sample` reads a single 200 KB outlier among five 5 KB pages as licence for a 4 KB
    #     band around every one of them, which is precisely the over-suppression this whole
    #     mechanism must not do.
    #
    # The cap is there because "observed spread" is the right measure of jitter and the wrong
    # measure of ROTATION: samples of 100 and 250 bytes are 150 apart, and widening each band
    # by 150 merges two distinct shapes into one blanket that swallows every anomaly between
    # them. Jitter is small and absolute (a nonce, a timestamp, a few bytes); a rotation is
    # large and structural. STATUS is compared exactly at every width, so no tolerance here can
    # calibrate away a seeded 500.
    JITTER_CAP_DIVISOR = 50_i64 # 2% of the middle sample
    LEN_JITTER_FLOOR   = 16_i64 # bytes — a request id / timestamp / token is smaller than this
    COUNT_JITTER_FLOOR =  2_i64 # words and lines: a reflected nonce moves these by ~1

    # The half-width of a baseline band for one metric, from that metric's values across the
    # calibration samples. 0 (exact match) for a single sample and for a metric that did not
    # move — see the block above for the two statistics and why each is the robust one.
    def self.tolerance(values : Array(Int64), floor : Int64) : Int64
      return 0_i64 if values.size < 2
      sorted = values.sort
      gap = 0_i64
      sorted.each_cons_pair { |a, b| gap = b - a if b - a > gap }
      return 0_i64 if gap <= 0
      # Lower-middle rather than a mean of the two middles: it is a sample the target actually
      # produced, and it needs no tie-breaking rule on an even count.
      middle = sorted[(sorted.size - 1) // 2]
      Math.min(gap, Math.max(floor, middle // JITTER_CAP_DIVISOR))
    end

    # Whether the target puts the payload back into its page once (`echoes`).
    def self.reflects_length?(samples : Array(BaselineSample)) : Bool
      echoes(samples) == 1
    end

    # How many bytes the response grows by per payload byte: 1 for a page that quotes the
    # payload once, 2 for one that also puts it back in the search box, 0 for one whose length
    # does not follow the payload's.
    #
    # The calibration samples send STAGGERED payload lengths (see
    # `Generator#calibration_requests`) to tell this. On such a target no finite set of samples
    # holds the length of the next payload's page (100/100 false positives with a single-sample
    # baseline), so its rows are asked whether the echo accounts for their size instead
    # (`echo_accounts?`). Without the count, the samples of a page that echoes twice looked like
    # a target whose length jitters by twice their step, and that band hid anything the page had
    # to add.
    #
    # Conservative by design: EVERY pair with a different payload length must agree, or this is
    # 0 and length stays in the comparison. A target that just happens to be noisy must never be
    # misread as echoing. A partial echo (the target cuts or escapes the payload, so growth is
    # not a whole multiple) also reads as 0: the masked comparison and the exact one decide.
    def self.echoes(samples : Array(BaselineSample)) : Int32
      return 0 if samples.empty?
      # The two furthest apart, so a few bytes of jitter do not change the count.
      least, most = samples.minmax_by(&.payload_len)
      times = grown(least, most).try { |dl, dp| (dl / dp).round.to_i64 }
      return 0 unless times && times.in?(1..ECHOES_MAX)
      steady = samples.each_combination(2).all? do |(a, b)|
        grown(a, b).try { |dl, dp| (dl - times * dp).abs <= LENGTH_TOLERANCE } != false
      end
      steady ? times.to_i : 0
    end

    # By how many bytes the page and its payload grew from `a` to `b`, nil for two payloads of
    # one length.
    private def self.grown(a : BaselineSample, b : BaselineSample) : {Int64, Int64}?
      dp = (b.payload_len - a.payload_len).to_i64
      {b.metrics.length - a.metrics.length, dp} unless dp == 0
    end

    ECHOES_MAX = 16_i64

    # Build the metrics for a raw send WITHOUT deciding match (used to seed the
    # baseline from the unmodified request).
    def metrics(raw : Repeater::Result) : Metrics
      body = ResponsePage.decode(raw)
      words, lines = Matcher.count_metrics(body)
      Metrics.new(raw.response.try(&.status), body.size.to_i64, words, lines, raw.duration_us)
    end

    # One calibration sample: its metrics, and whether it met this run's match dimensions.
    # `echoed` is the payload it sent, as its page may give it back.
    def sample(raw : Repeater::Result, payload_len : Int32, position : Int32? = nil,
               needles : Array(Bytes) = Shape::NO_NEEDLES, echoed : Array(Bytes) = needles) : BaselineSample
      page = @pages.of(raw)
      status = raw.response.try(&.status)
      grpc_status, _ = GrpcVerdict.response(raw.head, page.body)
      passes = matchers_pass?(raw, status, grpc_status, page, elapsed_ms(raw))
      masked_length, masked_words, _ = Shape.masked_metrics(page.body, needles, page.words, page.lines)
      masked = {masked_length, masked_words}
      facts = SampleFacts.new(raw.head, page, needles, page.keys(needles), masked, echoed) if passes
      BaselineSample.new(Metrics.new(status, page.length, page.words, page.lines, raw.duration_us), payload_len,
        passes, position, masked, keep_sample_body(raw, page.body), facts, grpc_status)
    end

    # The most sample bytes a run holds, and the most of one page. Sniper positions take turns
    # (`Generator#calibration_requests`), so a run of many positions keeps one page of each
    # before a second of any. A sample without its page only makes `RawEcho` keep a row it
    # could have called static.
    SAMPLE_BYTES_MAX = 16 * 1024 * 1024
    SAMPLE_BODY_MAX  = 2 * 1024 * 1024

    private def keep_sample_body(raw : Repeater::Result, body : Bytes) : Bytes?
      return nil unless RawEcho.markup?(raw.head, body)
      size = Math.min(body.size, SAMPLE_BODY_MAX)
      return nil if size > SAMPLE_BYTES_MAX - @sample_bytes
      @sample_bytes += size
      # A copy when cut, so the rest of a large page is not held with it.
      size == body.size ? body : body[0, size].dup
    end

    # Drop the sample pages when the run is over: a finished engine is held for as long as its
    # job or tab is.
    def release_samples : Nil
      @pages.clear
      @calibrations = @calibrations.transform_values { |c| Calibration.new(c.samples.map(&.copy_with(body: nil))) }
    end

    # An answer the run's match rule names by its own code (`--mc 429`) is the finding, not a
    # payload that went untested. A class or range that happens to cover it (`4xx`, `200-499`)
    # is not such a rule: its limited rows match and are still worth re-running.
    private def note_limited(raw : Repeater::Result) : Nil
      return unless raw.rate_limited?
      return if raw.response.try { |r| @match_status_c.try(&.any?(&.exactly?(r.status))) }
      @limited += 1
    end

    # `resent_count` is the number of CONFIG-retry re-sends `Engine#run_one` made after a
    # network error (0 unless `--retries` fired); it is passed in because the retry loop lives
    # in the engine, not here — this is the one build site for every Fuzz::Result, so the count
    # has to arrive as an argument. `timed_out` rides straight off the Repeater result, the twin
    # of the already-carried `incomplete?`: the engine observed both and, until now, dropped one.
    def build(job : Job, raw : Repeater::Result, resent_count : Int32 = 0) : Result
      # The OUTGOING request, before anything is said about the response: a payload that
      # changed the gRPC message length leaves the 5-byte prefix declaring the old one.
      note_grpc_framing(job.bytes) if @grpc_template
      note_limited(raw)
      # Decoded and counted once, whichever of the readers below asks (P6), and not again for a
      # body the run has just read.
      page = @pages.of(raw)
      status = raw.response.try(&.status)
      # The call's real outcome for a gRPC target — `status` is 200 for every gRPC response
      # there is. Nil (and free) for any other response: see `GrpcVerdict.response`. The
      # CONTENT-DECODED body, because grpc-web keeps the outcome in a frame inside it and an
      # origin is free to gzip that body like any other.
      grpc_status, grpc_message = GrpcVerdict.response(raw.head, page.body)
      elapsed = elapsed_ms(raw)
      extracts = extract_values(raw, page)
      # The job's payload as the response may echo it: masked by `--ac`'s second comparison and
      # by the shape key. A failed send has no body to mask, so its needles are never built.
      needles = status ? Shape.needles(job) : Shape::NO_NEEDLES
      keys = status ? page.keys(needles) : {Shape::NO_BODY, Shape::NO_BODY}
      matched = decide(raw, status, grpc_status, page, elapsed) &&
                !noise?(job, raw, {status, grpc_status}, page, needles, keys)
      # The SEPARATE stop condition, on the very page just read (never a second decode). nil for
      # every run without `stop_on`, so the common path is unchanged.
      stop_hit = @stop_condition.try(&.decide(raw, status, grpc_status, page, elapsed)) || false
      # A stop row's bytes are retained even under `keep_bodies: :matched`: it is the row that
      # ended the run, and dropping its request/response would leave the operator the verdict
      # with no evidence for it.
      keep = keep?(matched) || stop_hit
      # The response-shape key `Fuzz::Clusters` groups by (#1351), on this same decode and
      # before the bytes below are dropped by the retention policy.
      shape = @shape_ids.id(*Shape.keys(status, grpc_status, raw.error, raw.incomplete?,
        raw.timed_out?, raw.head, keys, needles))

      Result.new(
        index: job.index, payloads: job.payloads, position: job.position,
        status: status, length: page.length, words: page.words, lines: page.lines,
        duration_us: raw.duration_us, error: raw.error, matched: matched,
        incomplete: raw.incomplete?, extracted: extracts.try(&.first?),
        # The page's own copy of the bytes: rows with the same answer hold it once.
        head: keep ? present(raw.head) : nil, body: keep ? page.wire : nil,
        request: keep ? present(job.bytes) : nil, retried: raw.retried?,
        wire: keep ? rewritten(raw.wire, job.bytes) : nil,
        chain_error: job.chain_error,
        grpc_status: grpc_status, grpc_message: grpc_message,
        timed_out: raw.timed_out?, resent_count: resent_count, stop_hit: stop_hit,
        shape: shape, extracts: extracts, extractors: @extractors, bounded: raw.bounded || capped(raw))
    end

    private def capped(raw : Repeater::Result) : String?
      return nil unless raw.incomplete? && (body = raw.body)
      Result::CAPPED if body.size >= Proxy::Codec::Body::CAPTURE_READ_MAX
    end

    # The bytes as sent, when the send seam changed the rendered ones (`Result#wire`).
    private def rewritten(wire : Bytes?, rendered : Bytes) : Bytes?
      present(wire) if wire && wire != rendered
    end

    # Count a rendered request whose gRPC framing a payload broke. Only reached while
    # `grpc_template?` is set, so it costs a non-gRPC run nothing. Never rewrites and never
    # refuses — the bytes are the operator's test case; the run merely gets to say so once.
    private def note_grpc_framing(request : Bytes) : Nil
      @grpc_requests += 1
      residual = GrpcVerdict.residual(request)
      return unless residual > 0
      @grpc_stale += 1
      @grpc_stale_reason ||= Proxy::H2::Grpc.framing_error(residual)
    end

    # The round-trip in MILLISECONDS, the unit `--mt`/`--ft` are written in. Truncating
    # division: a spec is a threshold ("slower than 5s"), and rounding 4999.6µs up to 5ms
    # would put a sub-millisecond response on the wrong side of `>=5`.
    private def elapsed_ms(raw : Repeater::Result) : Int64
      raw.duration_us // 1000
    end

    # Whether a row that passed the run's rules is calibration noise for its position. Asked in
    # that order so `calibrated_out` counts what `--ac` alone took away, not rows the run's
    # filters had already refused.
    private def noise?(job : Job, raw : Repeater::Result, outcome : Outcome, page : ResponsePage,
                       needles : Array(Bytes), keys : {Shape::BodyKey, Shape::BodyKey}) : Bool
      return false unless @auto_calibrate && (cal = @calibrations[job.position]? || @calibrations[nil]?)
      return false unless samples = cal.vetoes[outcome]?
      agreed = cal.agreements[outcome]?
      echo = EchoMask.new(page, needles)
      return false unless sized_as_sampled?(cal, samples, job, page, echo) ||
                          agreed.try(&.drifted?(page, needles, keys[0], {echo.length, echo.words}))
      return false if agreed.try(&.differs?(raw.head, page, keys))
      # Every comparison above is built to call an echo noise, and for a payload that carries
      # markup the unescaped echo is the finding.
      if RawEcho.in?(job, raw.head, page.body, cal.samples)
        @raw_echoes += 1
        return false
      end
      @calibrated_out += 1
      true
    end

    # This matcher's verdict on a page already read. PROTECTED, not private: a run's matcher also
    # asks it of its `stop_condition` (another instance) on the single decode `build` paid for —
    # the same answer as if that matcher had built the row itself, without decoding again.
    protected def decide(raw : Repeater::Result, status : Int32?, grpc_status : Int32?,
                         page : ResponsePage, elapsed_ms : Int64) : Bool
      return false unless eligible?(raw)
      matchers_pass?(raw, status, grpc_status, page, elapsed_ms) &&
        !filtered?(raw, status, grpc_status, page, elapsed_ms)
    end

    # A failed send has nothing to match on — no status, no body, no header — so it is not a
    # result, and every dimension but one is being asked about bytes that never arrived.
    #
    # The one is TIME. A payload that pushes the origin past the run's own timeout is the
    # loudest possible time-based signal, and it arrives here as an error with a duration
    # attached: on `--mt '>=5000'` against a 10s timeout, the sleep that WORKED timed out and
    # was discarded, while the sleep that did nothing came back at 40ms and was reported —
    # exactly inverted. So a TIMED-OUT send stays eligible while a match_time spec is set, and
    # nothing else changes: a refused, reset or unreachable send is still not a result, and a
    # run with no `--mt` behaves as it always did.
    #
    # The other dimensions do not need a special case on that path. A timed-out send carries
    # no status and an empty body, so a `--mc`/`--ms`/`--mr` alongside `--mt` fails it on its
    # own terms — "slow AND 200" cannot be satisfied by a response that never came, and it
    # should not be.
    #
    # And a row whose `error` is a REDIRECT HOP's failure. `Engine#follow_redirects` keeps the
    # payload's own 3xx as the response and notes the hop it could not follow on `error` —
    # the status, head and body are all real, so `--mc 302` / `--mr` must see them. Until
    # this branch the note made the row ineligible, and an open-redirect finding whose hop
    # the scope gate refused was reported `302 · error` and NOT matched: the same finding the
    # collapse fix went to the trouble of preserving, thrown away one seam later.
    private def eligible?(raw : Repeater::Result) : Bool
      return true if raw.error.nil?
      return true if raw.response && raw.error.try(&.starts_with?(REDIRECT_HOP_REFUSED))
      raw.timed_out? && !@match_time_c.nil?
    end

    # A response is "noise" when it matches ANY collected baseline sample — not just a
    # single exact snapshot. That's what lets a target that legitimately rotates between
    # a handful of response shapes (a rotating banner, an A/B variant, …) get every
    # sampled shape recognized as noise, instead of only whichever one shape a single
    # lucky/unlucky baseline call happened to catch (the original bug: with one sample,
    # 3 of 4 rotating shapes were reported as false-positive hits).
    #
    # Only a sample that itself met the match dimensions counts. Calibration compares status,
    # length, words and lines; a `--mt` row slower than every sample, or a `--mr`/`--mh`/`--mg`
    # row carrying what no sample carried, differs on the very dimension the operator asked
    # about, and a time-based blind hit is otherwise a copy of the baseline.
    #
    # It is asked about size here. What the answer says is asked next (`SampleAgreement#differs?`),
    # of a row that has a sampled size.
    private def sized_as_sampled?(cal : Calibration, samples : Array(BaselineSample), job : Job,
                                  page : ResponsePage, echo : EchoMask) : Bool
      plain = samples.any? do |b|
        cal.echoes > 0 ? echo_accounts?(cal, b, job, page, echo) : baseline_matches?(cal, b.metrics, page)
      end
      return true if plain
      # Then once more with the echo masked: the row's payload and each sample's nonce count as
      # one byte. A page that echoes `1 OR 1=1` has two words more than one that echoed a
      # one-word nonce, and one that echoes it escaped or cut has no whole count of `echoes`,
      # so the comparison above calls the payload's own words an anomaly. Paid only when that
      # comparison found no match.
      samples.any? do |b|
        next false unless bm = b.masked
        # An echo the mask did not find, in a page known to have one: these are the lengths of
        # the staggered nonces, and the band around them is theirs too.
        next false if cal.echoes > 0 && bm[0] == b.metrics.length
        near?(echo.length, bm[0], cal.masked_len_tol) && near?(echo.words.to_i64, bm[1].to_i64, cal.masked_word_tol)
      end
    end

    # A page's length and words with the payload's echo masked, measured when a comparison first
    # asks for them.
    private class EchoMask
      getter needles : Array(Bytes)
      @measured : {Int64, Int32, Int32}?

      def initialize(@page : ResponsePage, @needles : Array(Bytes))
      end

      def length : Int64
        measured[0]
      end

      def words : Int32
        measured[1]
      end

      private def measured : {Int64, Int32, Int32}
        @measured ||= Shape.masked_metrics(@page.body, @needles, @page.words, @page.lines)
      end
    end

    # The most bytes a server makes of one payload byte that is not a letter or a digit: `"` as
    # `&amp;quot;`.
    ECHO_GROWTH = 10

    # Whether the payload's echo accounts for the row's size on a target that `echoes` it.
    # Dropping the length from that comparison altogether called a one-line JSON answer with any
    # other fields in it noise: it is one word, whatever it says.
    #
    # Masked, the row is as long as the sample. Not so when the payload is also a word of the
    # page, or came back in a spelling `Shape.needles` does not know: upper-cased, stripped of
    # its tags, cut. Then the length has to be one that some form of the payload explains, and
    # the words and lines no more than its own spaces and newlines add.
    private def echo_accounts?(cal : Calibration, b : BaselineSample, job : Job, page : ResponsePage,
                               echo : EchoMask) : Bool
      times = cal.echoes.to_i64
      sent = job.position.try { |pos| job.payloads[pos, 1]? } || job.payloads
      # An echo that comes to nothing (an empty payload, a stripped tag) leaves a word fewer than
      # a nonce does, wherever it stood alone.
      words = times * sent.sum { |payload| payload.count(&.ascii_whitespace?) }
      lines = times * sent.sum(&.count('\n'))
      return false unless (-times - cal.word_tol..words + cal.word_tol).includes?(page.words - b.metrics.words) &&
                          (-cal.line_tol..lines + cal.line_tol).includes?(page.lines - b.metrics.lines)
      return true unless bm = b.masked
      tol = cal.echo_tol
      return true if near?(echo.length, bm[0], tol)
      bare = cal.bare_length(b)
      return true if echo.needles.any? { |n| near?(page.length, bare + times * n.size, tol) }
      return false if sent.size == 1 && echo.length != page.length # echoed as sent: nothing is left to explain
      page.length >= bare - tol && page.length <= bare + tol + times * sent.sum { |payload| echo_room(payload) }
    end

    private def echo_room(payload : String) : Int64
      payload.to_slice.sum(0_i64) { |b| b.unsafe_chr.ascii_alphanumeric? ? 1 : ECHO_GROWTH }
    end

    # Status is always compared exactly, by the caller — a genuine anomaly that flips status
    # (e.g. a seeded 500) must never calibrate out, regardless of body-size heuristics. A target
    # that `echoes` the payload is not asked here: its raw byte length legitimately varies with
    # EVERY distinct payload, so no finite sample set would ever match it (`echo_accounts?`).
    #
    # Each comparison is against that sample's BAND — the value ± the jitter the calibration
    # set itself showed for that metric (see the `JITTER_CAP_DIVISOR` block). Every band is
    # zero-width on a stable target, so this reduces to the exact `==` it replaced.
    private def baseline_matches?(cal : Calibration, b : Metrics, page : ResponsePage) : Bool
      near?(page.length, b.length, cal.len_tol) && near?(page.words.to_i64, b.words.to_i64, cal.word_tol)
    end

    private def near?(value : Int64, sampled : Int64, tolerance : Int64) : Bool
      (value - sampled).abs <= tolerance
    end

    # The first match/filter spec this matcher holds that can NEVER fire, named — or nil when
    # every set spec parses. A surface asks this ONCE, after its own parse and before the
    # first dial, and refuses the run with it.
    #
    # The compiled forms are deliberately lenient: `classify_num` turns `1O00` (a letter O)
    # into `NumKind::Never` and `compile_status` delegates `2OO` to `status_match?`, which
    # answers false for it — so a typo did not raise, it ran the whole sweep and reported
    # `0 matched`, byte-identical to "nothing there". A predicate that cannot be satisfied is
    # not a strict predicate, it is a silent one, and the surfaces own the refusal because
    # only they know the flag (`--ms`) or key (`match.size`) to name.
    def spec_error : String?
      {
        {"status", @match_status, "match"}, {"status", @filter_status, "filter"},
        {"grpc", @match_grpc, "match"}, {"grpc", @filter_grpc, "filter"},
        {"size", @match_size, "match"}, {"size", @filter_size, "filter"},
        {"words", @match_words, "match"}, {"words", @filter_words, "filter"},
        {"lines", @match_lines, "match"}, {"lines", @filter_lines, "filter"},
        {"time", @match_time, "match"}, {"time", @filter_time, "filter"},
      }.each do |(dim, spec, which)|
        next if spec.nil? || spec.blank?
        bad = dim == "status" ? Predicate.invalid_status_term(spec) : Predicate.invalid_num_term(spec)
        next unless bad
        forms = dim == "status" ? "a status, a class (2xx), a range (200-299) or a comparator (>=400)" : "a number, a range (100-200) or a comparator (>=100)"
        return "#{which} #{dim} spec #{spec.inspect}: #{bad.inspect} is not #{forms}"
      end
      # The separate stop condition is validated through the SAME predicate, so a `stop_on`
      # typo (`--stop-on 'size:1O00'`) is refused at the surface exactly as a `--ms` one is,
      # rather than running the whole sweep and never stopping. Its message names `stop`, so
      # the operator knows which of the two predicates the bad term is in.
      return unless stop = @stop_condition
      if err = stop.spec_error
        return "stop #{err}"
      end
      # `status:,` holds no rule, and a condition without one is met by the first answer.
      "stop condition names nothing to stop on" unless stop.constrained?
    end

    # Whether a TIMED-OUT send is a result this matcher can report rather than a failure —
    # i.e. whether `--mt` is set (see `eligible?`). The ENGINE reads it: `run_one` retries a
    # failed send before the matcher ever sees it, so on a `--mt '>=4500' --retries 2` run
    # every payload that actually fired the sleep was sent three times and cost three
    # timeouts of wall clock to report the row it had already earned on the first.
    def timeout_matchable? : Bool
      !@match_time_c.nil?
    end

    # Whether this run's own status rule, or its stop condition's, names `status`. The ENGINE
    # reads it for the same reason: a rate-limited answer is re-sent before the matcher sees
    # it, so `--mc 429` matched nothing and `--stop-on status:429` never stopped.
    def names_status?(status : Int32) : Bool
      @match_status_c.try(&.any?(&.matches?(status))) || @stop_condition.try(&.names_status?(status)) || false
    end

    # True when ANY match/filter dimension is set — the run carries a success/rejection
    # criterion rather than the "everything passes" default. Extractors are deliberately excluded:
    # it grabs a value from each response, it is not a pass/reject predicate. Surfaces read this
    # to decide whether to nudge the operator toward `--mc/--fc` (a race run's `matched` count is
    # only meaningful once a predicate names the success response — see `Engine#matcher_constrained?`).
    def constrained? : Bool
      !(@match_status_c.nil? && @filter_status_c.nil? &&
        @match_grpc_c.nil? && @filter_grpc_c.nil? &&
        @match_size_c.nil? && @filter_size_c.nil? &&
        @match_words_c.nil? && @filter_words_c.nil? &&
        @match_lines_c.nil? && @filter_lines_c.nil? &&
        @match_time_c.nil? && @filter_time_c.nil? &&
        @match_regex.nil? && @filter_regex.nil? &&
        @match_header_lc.nil? && @filter_header_lc.nil?)
    end

    # Does the run judge its responses at all? A rule does, and so does calibration. With
    # neither every response passes, and the matched count says nothing.
    def selective? : Bool
      constrained? || auto_calibrate?
    end

    # Every active matcher dimension must pass.
    private def matchers_pass?(raw : Repeater::Result, status : Int32?, grpc_status : Int32?,
                               page : ResponsePage, elapsed_ms : Int64) : Bool
      status_pass?(@match_status_c, status, default: true) &&
        grpc_pass?(@match_grpc_c, grpc_status, default: true) &&
        num_pass?(@match_size_c, page.length, default: true) &&
        num_pass?(@match_words_c, page.words.to_i64, default: true) &&
        num_pass?(@match_lines_c, page.lines.to_i64, default: true) &&
        num_pass?(@match_time_c, elapsed_ms, default: true) &&
        # header_pass? (an allocation-free byte scan over the short head) before regex_pass?
        # (a PCRE match over the whole body): both are pure predicates, so `&&` short-circuits
        # identically either way, but this order lets a failing --mh skip the body match.
        header_pass?(@match_header_lc, raw, default: true) &&
        regex_pass?(@match_budgeted, page, default: true)
    end

    # Any filter dimension that passes removes the result.
    private def filtered?(raw : Repeater::Result, status : Int32?, grpc_status : Int32?,
                          page : ResponsePage, elapsed_ms : Int64) : Bool
      status_pass?(@filter_status_c, status, default: false) ||
        grpc_pass?(@filter_grpc_c, grpc_status, default: false) ||
        num_pass?(@filter_size_c, page.length, default: false) ||
        num_pass?(@filter_words_c, page.words.to_i64, default: false) ||
        num_pass?(@filter_lines_c, page.lines.to_i64, default: false) ||
        num_pass?(@filter_time_c, elapsed_ms, default: false) ||
        # Before the body regex, for the reason `matchers_pass?` orders them that way: a byte
        # scan over the short head is cheaper than a PCRE match over the whole body, and `||`
        # short-circuits identically either way.
        header_pass?(@filter_header_lc, raw, default: false) ||
        regex_pass?(@filter_budgeted, page, default: false)
    end

    # `matches_at_byte_index?(text, 0)`, not `matches?(text)`. The two run the same PCRE2 match
    # from the same offset, but `matches?` takes a CHARACTER index and converts it — and
    # `String#char_index_to_byte_index` asks `single_byte_optimizable?`, which computes
    # `String#size`, a full UTF-8 character count over the whole body. For the constant 0 that
    # conversion cannot produce anything but 0, and it measured 593 profile samples against 263
    # for the match itself: more than twice the response's regex cost spent deciding that byte 0
    # is byte 0. Same answer, on an empty body too (`char_index_to_byte_index(0)` is 0 there).
    #
    # `reply` is a streamed LLM reply reassembled (#1912): SSE deltas split a word across two
    # events, so it may never appear in the body. The regex is asked of the body, then of the
    # reply on its own, so a pattern anchored on the body (`\z` after `[DONE]`) reads what it
    # always did. nil for every response that is not such a stream, which pays one
    # Content-Type check (bench/fuzz_llm_stream_bench).
    #
    # Asked once per page, and the text is built by the first pattern that reads it: a row the
    # status or the size already refused never pays for one.
    private def regex_pass?(re : Regex?, page : ResponsePage, default : Bool) : Bool
      return default unless re
      page.answer(re) { page_hit?(re, page) } || false
    end

    private def page_hit?(re : Regex, page : ResponsePage) : Bool?
      hit = regex_hit?(re, page.text)
      return hit if hit || !(reply = page.reply)
      late = regex_hit?(re, reply)
      hit.nil? && !late ? nil : late
    end

    # nil: a catastrophic-backtracking user regex (--mr / --fr) raises "match limit exceeded" on
    # a large response body instead of returning false. An un-evaluable pattern is a no-match,
    # so one runaway regex can't kill the fuzz worker fiber on every response.
    #
    # `ResponsePage` hands over valid UTF-8, so PCRE2 is told not to walk the body again.
    private def regex_hit?(re : Regex, text : String) : Bool?
      Gori::SafeRegexp.within_budget(re.source, text.bytesize) do
        re.matches_at_byte_index?(text, 0, Regex::MatchOptions::NO_UTF_CHECK)
      end
    rescue Regex::Error
      nil
    end

    # `default` is what an ABSENT spec answers, exactly as on `status_pass?`/`num_pass?`: a
    # matcher with no needle passes, a filter with no needle never fires.
    private def header_pass?(needle : Bytes?, raw : Repeater::Result, default : Bool) : Bool
      return default unless needle
      # ASCII case-insensitive substring scan over the raw head bytes — no per-response
      # `String.new(raw.head).scrub.downcase` allocation. Header field tokens are ASCII, so
      # this equals the old downcased-substring test for any ASCII/ISO-8859-1 head + needle.
      AsciiBytes.contains_ci?(raw.head, needle)
    end

    # `default` is returned when the spec is absent (compiled == nil, i.e. the raw spec was
    # nil or blank — see the status_spec/num_spec setters): a matcher with no spec passes; a
    # filter with no spec never fires. When a spec IS present but the response has no status,
    # a status dimension can't match (false), mirroring the old behaviour.
    private def status_pass?(compiled : Array(StatusTerm)?, status : Int32?, default : Bool) : Bool
      return default if compiled.nil?
      (s = status) ? compiled.any?(&.matches?(s)) : false
    end

    private def num_pass?(compiled : Array(NumTerm)?, value : Int64, default : Bool) : Bool
      return default if compiled.nil?
      compiled.any?(&.matches?(value))
    end

    # `num_pass?` for the gRPC status, which is ABSENT on every non-gRPC response — so a spec
    # that is present can't match one, exactly as `status_pass?` treats a response with no
    # status. Without a spec the dimension is unconstrained (matcher) / never fires (filter).
    private def grpc_pass?(compiled : Array(NumTerm)?, code : Int32?, default : Bool) : Bool
      return default if compiled.nil?
      (c = code) ? compiled.any?(&.matches?(c.to_i64)) : false
    end

    # One value per extractor, nil for a miss, over ONE subject built from the page (and, when an
    # extractor reads it, the text) `build` already paid for — N extractors never mean N decodes
    # (P6). What reads the body is kept with the page, so a sweep answered by one page extracts
    # from it once. A runaway regex trips its budget and yields a nil cell, not a dead worker.
    private def extract_values(raw : Repeater::Result, page : ResponsePage) : Array(String?)?
      return nil if @extractors.empty?
      subject = Gori::ExtractSubject.new(raw.head, raw.body, Gori::MessageSide::Response,
        raw.response.try(&.headers), decoded: page.body, text: @extract_text ? page.text : "")
      Array(String?).new(@extractors.size) do |i|
        e = @extractors[i]
        next Extractor.cap(Gori::TokenExtract.extract(subject, e.loc)) unless e.loc.kind.body?
        page.extracted(i) { body_value(subject, e, @extract_res[i]) }
      rescue ArgumentError | Regex::Error
        nil
      end
    end

    private def body_value(subject : Gori::ExtractSubject, e : Extractor, re : Regex?) : String?
      return Extractor.cap(Gori::TokenExtract.extract(subject, e.loc)) unless e.loc.kind.regex?
      value = Gori::TokenExtract.regex!(subject, e.loc.selector, re)
      e.legacy? ? value : Extractor.cap(value)
    end

    private def keep?(matched : Bool) : Bool
      case @keep_bodies
      when :all     then true
      when :matched then matched
      else               false
      end
    end

    private def present(head : Bytes) : Bytes?
      head.empty? ? nil : head
    end

    # Word count (whitespace transitions) AND line count (0x0a bytes) over the decoded body
    # in ONE allocation-free pass: a word OPENS where the previous byte was whitespace and this
    # one is not, and the body begins "after whitespace".
    #
    # Written for the vectorizer, because this runs over EVERY response of every run,
    # unconditionally: there is no spec to switch it off the way `--mr` switches the regex on.
    # The state carried from byte to byte is read back from the body instead (`p[k - 1]`), the
    # whitespace test is comparisons rather than a table, and a block's counts fit in a byte, so
    # LLVM turns the inner loop into 16 bytes a step. 29.5µs -> 3.8µs on a 60 KB page, and
    # 152ns -> 36ns on a 325-byte one.
    #
    # Deliberately NOT `Char#whitespace?`: the scan is over raw response bytes, where a UTF-8
    # continuation byte must not be read as a character at all.
    #
    # Public because `Miner::Fingerprint` counts the same way over its own decode.
    def self.count_metrics(body : Bytes) : {Int32, Int32}
      size = body.size
      return {0, 0} if size == 0
      p = body.to_unsafe
      words = (Matcher.space(p[0]) ^ 1_u8).to_i32
      lines = p[0] == 0x0a_u8 ? 1 : 0
      i = 1
      while size &- i >= COUNT_BLOCK
        w = l = 0_u8
        q = p + i
        k = 0
        while k < COUNT_BLOCK
          b = q[k]
          w &+= Matcher.space(q[k &- 1]) & (Matcher.space(b) ^ 1_u8)
          l &+= b == 0x0a_u8 ? 1_u8 : 0_u8
          k &+= 1
        end
        words &+= w.to_i32
        lines &+= l.to_i32
        i &+= COUNT_BLOCK
      end
      while i < size
        b = p[i]
        words &+= (Matcher.space(p[i &- 1]) & (Matcher.space(b) ^ 1_u8)).to_i32
        lines &+= 1 if b == 0x0a_u8
        i &+= 1
      end
      {words, lines}
    end

    # Bytes counted before a block's `UInt8` counters could wrap.
    private COUNT_BLOCK = 240

    # :nodoc:
    # 1 for the four bytes a word is split on (space, tab, LF, CR), 0 for every other.
    @[AlwaysInline]
    def self.space(b : UInt8) : UInt8
      (b == 0x20_u8 ? 1_u8 : 0_u8) | (b == 0x09_u8 ? 1_u8 : 0_u8) |
        (b == 0x0a_u8 ? 1_u8 : 0_u8) | (b == 0x0d_u8 ? 1_u8 : 0_u8)
    end
  end

  # A precompiled numeric predicate term — parsed once from a comma-spec, evaluated per
  # response with plain integer comparisons. Mirrors the old Predicate.term? decision exactly.
  enum NumKind : UInt8
    Exact
    Range
    Ge
    Le
    Gt
    Lt
    Never # a comparator/bare term whose number failed to parse — never matches (was `false`)
  end

  struct NumTerm
    getter kind : NumKind
    getter a : Int64
    getter b : Int64

    def initialize(@kind : NumKind, @a : Int64 = 0_i64, @b : Int64 = 0_i64)
    end

    def matches?(v : Int64) : Bool
      case kind
      in NumKind::Exact then v == a
      in NumKind::Range then v >= a && v <= b
      in NumKind::Ge    then v >= a
      in NumKind::Le    then v <= a
      in NumKind::Gt    then v > a
      in NumKind::Lt    then v < a
      in NumKind::Never then false
      end
    end
  end

  # A precompiled status term: either an inclusive `lo-hi` range, or a raw term delegated to
  # InterceptFilter.status_match? at eval time (exact / `Nxx` class / comparator forms). The
  # comma-split is done ONCE at compile; eval allocates nothing. Ranges keep Int64 bounds so a
  # range wider than Int32 can't overflow (status is small; the compare promotes to Int64).
  struct StatusTerm
    getter a : Int64
    getter b : Int64
    getter raw : String?

    def initialize(@a : Int64, @b : Int64, @raw : String? = nil)
    end

    def self.range(lo : Int64, hi : Int64) : StatusTerm
      new(lo, hi)
    end

    def self.delegate(term : String) : StatusTerm
      new(0_i64, 0_i64, term)
    end

    def matches?(status : Int32) : Bool
      if r = @raw
        InterceptFilter.status_match?(status, r)
      else
        status >= @a && status <= @b
      end
    end

    # Does this term name `status` alone, rather than cover it in a class or a range?
    def exactly?(status : Int32) : Bool
      if r = @raw
        r.lchop('=').to_i? == status
      else
        @a == status && @b == status
      end
    end
  end

  # Parses match/filter spec strings into evaluable terms — the single source of truth for spec
  # PARSING. The Matcher compiles each spec ONCE per run (on assignment) and evaluates the parsed
  # NumTerm/StatusTerm arrays per response, so no string is re-parsed or re-split on the hot path.
  module Predicate
    # Parse a comma-spec into evaluable numeric terms ONCE (mirrors the old per-call term?).
    # Nil for a spec with no term in it.
    def self.compile_num(spec : String) : Array(NumTerm)?
      found = terms(spec)
      found.map { |t| classify_num(t) } unless found.empty?
    end

    # Parse a comma-spec into evaluable status terms ONCE: a `lo-hi` range (inclusive) is
    # matched numerically; every other term delegates to InterceptFilter.status_match?, the
    # SAME decision order the old status_any? used (parse_range first, else class/exact match).
    def self.compile_status(spec : String) : Array(StatusTerm)?
      found = terms(spec)
      return if found.empty?
      found.map do |t|
        if range = parse_range(t)
          StatusTerm.range(range[0], range[1])
        else
          StatusTerm.delegate(t)
        end
      end
    end

    # The first term of a numeric spec that can never match, or nil. The complement of
    # `compile_num`'s leniency — see `Matcher#spec_error`.
    def self.invalid_num_term(spec : String) : String?
      terms(spec).find { |t| empty_range?(t) || classify_num(t).kind.never? }
    end

    # `299-200` holds no number.
    private def self.empty_range?(t : String) : Bool
      (range = parse_range(t)) ? range[0] > range[1] : false
    end

    # The first term of a status spec that can never match, or nil: a range parses, a class
    # is `Nxx`, and anything else must be an integer after an optional comparator — the exact
    # grammar `InterceptFilter.status_match?` evaluates.
    def self.invalid_status_term(spec : String) : String?
      terms(spec).find do |t|
        next empty_range?(t) if parse_range(t)
        rest = t
        {">=", "<=", ">", "<", "="}.each do |op|
          if t.starts_with?(op)
            rest = t[op.size..]
            break
          end
        end
        # `[1-5]xx` — a class no HTTP status can belong to (`6xx`) is as unsatisfiable as a typo.
        !(Utf8.subject(rest).matches?(/\A[1-5]xx\z/) || rest.to_i?)
      end
    end

    private def self.classify_num(t : String) : NumTerm
      {">=", "<=", ">", "<", "="}.each do |op|
        if t.starts_with?(op)
          n = t[op.size..].strip.to_i64?
          return NumTerm.new(NumKind::Never) unless n
          kind = case op
                 when ">=" then NumKind::Ge
                 when "<=" then NumKind::Le
                 when ">"  then NumKind::Gt
                 when "<"  then NumKind::Lt
                 else           NumKind::Exact # "="
                 end
          return NumTerm.new(kind, n)
        end
      end
      if range = parse_range(t)
        return NumTerm.new(NumKind::Range, range[0], range[1])
      end
      (n = t.to_i64?) ? NumTerm.new(NumKind::Exact, n) : NumTerm.new(NumKind::Never)
    end

    private def self.terms(spec : String) : Array(String)
      spec.split(',').map(&.strip).reject(&.empty?)
    end

    private def self.parse_range(t : String) : {Int64, Int64}?
      dash = t.index('-', 1) # not a leading minus
      return nil unless dash
      lo = t[0...dash].to_i64?
      hi = t[(dash + 1)..].to_i64?
      (lo && hi) ? {lo, hi} : nil
    end
  end
end
