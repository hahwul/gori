require "../proxy/ws/frame"     # Proxy::WS::Shape — the frame shape a WS fuzz job carries
require "../repeater/ws_engine" # WsEngine::DEFAULT_IDLE — the WS transport's own pacing default
require "../request_macro/lane" # RequestMacro::Spec / Tally — a run's macro and what it reports
require "../plural"
require "./shape"
require "./timing"
require "./extractor"

module Gori
  # The fuzzer / intruder engine: takes a base HTTP request with marked positions,
  # substitutes payloads into them, and sends the variations concurrently while
  # collecting per-response metrics. Headless and self-contained — it depends only on
  # the Repeater send engines and the body decoder, never on Store or the TUI, so the
  # same engine drives the TUI Fuzzer tab, `gori run fuzz`, and the MCP fuzz tools.
  module Fuzz
    # The four classic Intruder / Automate attack shapes. With P marked positions and
    # payload set sizes Nᵢ: Sniper = P×N (one position at a time, others = default),
    # BatteringRam = N (same payload in every position), Pitchfork = min(Nᵢ) (one set
    # per position, lockstep), ClusterBomb = ∏Nᵢ (one set per position, every combo).
    enum Mode
      Sniper
      BatteringRam
      Pitchfork
      ClusterBomb

      def label : String
        to_s.underscore.tr("_", "-")
      end

      # One payload set shared across all positions (Sniper/BatteringRam) vs one set
      # per position (Pitchfork/ClusterBomb).
      def per_position? : Bool
        pitchfork? || cluster_bomb?
      end

      # The spelling every gori surface TEACHES for this argument: the `--mode` flag's help and
      # its refusal, the docs' mode tables (EN and KO), and MCP's `fuzz_start` schema `enum`.
      #
      # Deliberately not `label`. `label` is the OUTPUT form — hyphenated, and what
      # `fuzz_results` echoes back — while the docs have spelled the input `batteringram` since
      # before it existed. `parse?` takes either, so the two forms cost a reader nothing; an
      # `enum`, though, is a constraint an MCP client can apply BEFORE the call, so advertising
      # the form nothing documents would block the one an agent learned from the docs.
      def self.names : Array(String)
        %w[sniper batteringram pitchfork clusterbomb]
      end

      # Lenient parse of a CLI/MCP token — ignores case and -/_/space so
      # "cluster-bomb", "ClusterBomb", "clusterbomb" all resolve.
      def self.parse?(token : String) : Mode?
        case token.downcase.delete("-_ ")
        when "sniper"                           then Sniper
        when "batteringram", "battering", "ram" then BatteringRam
        when "pitchfork"                        then Pitchfork
        when "clusterbomb", "cluster", "bomb"   then ClusterBomb
        end
      end
    end

    # What a run is called on every surface and saved under. A race of copies draws from no
    # attack mode, so it is named alone; a grouped sweep is its mode, sent N at a time.
    def self.run_label(mode : Mode, race_count : Int32?, grouped : Bool) : String
      return mode.label unless race_count
      grouped ? "#{mode.label} · #{race_count} at once" : "race ×#{race_count}"
    end

    # The group size a `run_label` names, or nil for a run that is not a grouped sweep. A saved
    # run keeps the label and not the config, and its rows are read in groups again.
    def self.group_size(label : String) : Int32?
      label.match(/ · (\d+) at once\z/).try(&.[1].to_i?).try { |n| n if n > 0 }
    end

    # The group a grouped sweep sent row `index` in, from 1. Groups are cut in index order and
    # only the last can be short.
    def self.group_of(index : Int64, size : Int32) : Int64
      index // size + 1
    end

    # One outbound WebSocket frame as a SURFACE hands it in — before marking and before the
    # template parse. `payload` is marked TEXT and may carry `§…§`, exactly as
    # `PlanOptions#template` does: a Crystal String holds arbitrary bytes and the whole marking
    # layer is byte-oriented (see `Template`), so a BIN frame's payload survives it intact.
    #
    # Deliberately NOT `Store::WsOutMessage`. This module never depends on Store (see
    # `src/gori/fuzz.cr`), and each surface already holds the conversion at its own edge — the
    # CLI reads `ws_messages_for_repeater`, MCP parses its `messages` array.
    record WsMessageSource,
      opcode : Int32,
      payload : String,
      shape : Proxy::WS::Shape = Proxy::WS::Shape::DEFAULT,
      evidence : Bool = false

    # One RENDERED outbound frame of one variation: payloads spliced, spans computed.
    #
    # `payload_spans` are offsets into THIS FRAME's payload, not into the job's handshake — the
    # frames are separate buffers. That is also why the handshake's Content-Length pass must
    # never `shift_spans` these: shifting a frame's spans by a delta computed over a different
    # buffer silently corrupts the one exclusion that keeps a `$TOKEN` payload out of the live
    # session table (`Env.expand_bindings_frame`).
    record WsFrame,
      opcode : Int32,
      payload : Bytes,
      shape : Proxy::WS::Shape,
      evidence : Bool = false,
      payload_spans : Array({Int32, Int32}) = [] of {Int32, Int32}

    # The WebSocket facts of one session that `Repeater::Result` has no field for — and must not
    # grow one for: that struct is shared with every other engine, the same argument
    # `Engine#gate_refused?` makes for keeping the gate's contract in two string constants.
    #
    # `truncated` is NOT carried here: it means "the captured transcript is SHORT of what the
    # server sent", which is precisely `Repeater::Result#incomplete?`, so the adapter maps it
    # there rather than inventing a second spelling. `note` — a handshake accept mismatch, an
    # unconfirmed delivery, a script that stopped early because the peer sent CLOSE — is a
    # per-RUN advisory and rides `Progress#ws_notes`, beside `grpc_stale`.
    record WsOutcome,
      close_code : Int32?,
      # NILABLE, and `0` would be a different claim. A session that never upgraded — a dial
      # failure, a scope-gate refusal, a `max_requests` stop — received no frames because it
      # never opened a socket, which is not the same fact as "the origin answered nothing".
      # `Result#ws_frames_in` documents itself as nil in exactly that case, and every reader
      # tests presence (`if fi = r.ws_frames_in`), so a `0` printed `ws 0 frames` on an errored
      # row and emitted `"ws_frames_in": 0` into JSON and MCP.
      frames_in : Int32?,
      note : String?,
      truncated : String? do
      # The outcome of a session that never happened (a refused or unsupported send).
      def self.failed : WsOutcome
        new(nil, nil, nil, nil)
      end
    end

    # One concrete request to send: `bytes` already has payloads substituted and
    # Content-Length synced. `position` is the fuzzed position for Sniper (nil
    # otherwise). `index` is the monotonic emit order (results stream back out of
    # order, so every row carries it).
    #
    # `payload_spans` are the byte ranges of `bytes` the payloads occupy, in splice order —
    # the one fact that distinguishes the operator's TEST CASE from the template around it
    # once the request is one flat slice. `Fuzz::Sender` skips them when it substitutes
    # session bindings, so a payload of `$TOKEN` is sent as those six characters instead of
    # as the live session credential. Empty for a `Job` a spec or a non-generator caller
    # built by hand, which means "no exclusions" — the pre-existing behaviour.
    #
    # `chain_error` is set when a marked position's inline `¦chain` (a Decoder chain) could
    # not run on THIS payload's bytes — e.g. `shell-escape` on a non-UTF-8 payload, or a
    # `*-decode` on non-alphabet text. The chain resolved fine at template time (an
    # un-resolvable chain is refused up front by `Plan.refuse_unrunnable_chains`), but raised
    # on these specific bytes, so `Template#apply_chains` sent the payload UNTRANSFORMED. That
    # is a different request than the operator declared; the reason rides to the row here so no
    # surface reports it under `0 errors` / `"error":null`. nil = every chain ran (or none).
    record Job,
      index : Int64,
      payloads : Array(String),
      position : Int32?,
      bytes : Bytes,
      payload_spans : Array({Int32, Int32}) = [] of {Int32, Int32},
      chain_error : String? = nil,
      # The rendered outbound frame script, or nil for an ordinary HTTP job. When set, `bytes`
      # is the HANDSHAKE — so `Outbound.request_target(job.bytes)`, `Result#request` and
      # `Env.split_head_body` all keep reading an HTTP request head, and the
      # handshake is itself part 0 of the run's position space (see `Fuzz::WsScript`).
      ws_frames : Array(WsFrame)? = nil

    # One emitted result row. `length`/`words`/`lines` are computed over the DECODED
    # response body (gzip/deflate/br/zstd inflated). `head`/`body`/`request` are
    # retained only per the run's keep_bodies policy (a billion-row cluster bomb
    # can't keep them all). `request` is the exact rendered request bytes sent, for
    # audit/evidence (MCP records these as History flows when asked).
    struct Result
      getter index : Int64
      getter payloads : Array(String)
      getter position : Int32?
      getter status : Int32?
      getter length : Int64
      getter words : Int32
      getter lines : Int32
      getter duration_us : Int64
      getter error : String?
      getter? matched : Bool
      getter? incomplete : Bool
      # This variation went out TWICE: the keep-alive pool found its parked socket closed and
      # re-sent on a fresh connection (`Repeater::Result#retried?`). "No response arrived" does
      # not prove the origin never processed the first copy, so the row — not just the run's
      # connections line — has to say which payload was duplicated.
      getter? retried : Bool
      getter extracted : String?
      # Every extractor's value (#1592), nil for a miss, in the order of `extractors` — the
      # run's own list, shared by reference rather than copied per row. Both nil on a run with
      # no extractor; `extracted` is `extracts[0]`.
      getter extracts : Array(String?)?
      getter extractors : Array(Extractor)?
      getter head : Bytes?
      getter body : Bytes?
      getter request : Bytes?
      # The bytes this variation actually PUT ON THE WIRE, when they differ from `request`.
      #
      # `request` is the rendered TEMPLATE — what the generator produced — and stays that way
      # on purpose: it is the row a surface prints and the bytes "send to Repeater" seeds a tab
      # from, where a session slot's header overlay must NOT be baked in (the slot applies per
      # send, so a seed carrying one would pin an identity the operator can no longer change).
      # `Fuzz::Sender` then substitutes `$NAME` and writes the active slot's overlay at the send
      # seam, and THOSE are the bytes History has to hold: `--record-history` was writing the
      # template, so a sweep run as a slot recorded up to 5000 flows missing the very header
      # that produced the responses stored beside them. Retained on the same `keep_bodies` axis
      # as `request`; nil when nothing rewrote the template (`Matcher#build` drops an equal copy).
      getter wire : Bytes?
      # This request is not the one the operator DECLARED, though it went out cleanly. Two
      # populations, and the sentence names which:
      #
      #   * the declared `¦chain` for one of its positions did not run on that payload (it
      #     raised on these bytes, or its output exceeded MAX_OUT), so the payload went out
      #     untransformed — `chain '…' step '…' failed: …`;
      #   * a schema-known gRPC field's DECLARATION could not hold that payload, so the field
      #     kept the capture's own octets — `field role: "abc" is not an integer` (#843).
      #     `Plan.build` refuses those before the first dial wherever the payload set can be
      #     dry-run; this is the backstop past that bound, and it is not allowed to be silent.
      #
      # Carried per row and counted in the run's error tally so neither is hidden inside
      # `0 errors`. Distinct from `error` (a network/send failure): a request can succeed on
      # the wire yet still carry one. nil when nothing intervened.
      #
      # The NAME predates the second population and is kept deliberately: it is the JSON key
      # `fuzz_results` and `--format json` have always emitted, and renaming it would break
      # every reader for a wording improvement. The surfaces label it neutrally
      # ("payload not as declared") and let the sentence say which.
      getter chain_error : String?
      # The gRPC CALL's outcome, from the response's `grpc-status` / `grpc-message` (the
      # trailers the Assembler merges into the head). nil for every non-gRPC response, and for
      # a gRPC one whose origin sent no status at all.
      #
      # `status` cannot carry this: for gRPC the h2 `:status` is 200 BY DEFINITION, so a sweep
      # against an origin that answers `7 PERMISSION_DENIED` to every call produced output
      # byte-identical to one against an origin that allowed them all — `200 · matched` on
      # every row, including the denied ones. The engine had the evidence the whole time (it
      # reaches `run show --format json`, MCP `get_flow`, the Repeater head and the TUI
      # transcript); the fuzz row was the one place it was dropped. Same shape and the same
      # argument as `chain_error` above: carried per row, emitted only when present, so a
      # non-gRPC run's output is unchanged.
      getter grpc_status : Int32?
      getter grpc_message : String?
      # The read that captured this response ended on an IDLE TIMEOUT — the origin held the
      # socket open and simply stopped sending — rather than on a close or a completed body.
      # `incomplete?` already says the captured body is SHORT; this says WHICH of the two events
      # cut it, the twin of `Repeater::Result#timed_out?` (engine.cr:37). Until now `Fuzz::Result`
      # had no such field at all: the engine observed both `incomplete?` and `timed_out?` and
      # forwarded only the first, so `incomplete?` reached no consumer and a truncated body was
      # reported as the whole response on every fuzz surface. Paired with `incomplete?` in the
      # three-way `CLI::Run.incomplete_reason` classifier the Repeater already uses, so the two
      # surfaces cannot come to word one flow's truncation differently. false for a completed
      # send and for any failure that was not a read-deadline stall.
      getter? timed_out : Bool
      # How many times this variation was RE-SENT after a network error because `--retries` is on
      # (a CONFIG retry). DISTINCT from `retried?` above, which is a keep-alive pool re-send on a
      # parked socket the pool found closed — a caller must be able to tell "the pool redialed a
      # dead socket" from "the request errored and `--retries` sent it again". `run_one` keeps
      # re-sending every method on `--retries` by policy; the bug was never the re-send, it was
      # that the row said nothing about it, so a POST that went out three times before it stuck
      # read as a single clean send. It is also the count the run's `errors` adds per row: every
      # superseded attempt is a failed send, and counting only the last one hid the rest inside
      # `0 errors`. 0 = sent once, no config retry fired (the common path).
      getter resent_count : Int32

      # A CONFIG retry fired for this variation (see `resent_count`). Derived, not a second
      # stored field: `resent_count > 0` IS "was it re-sent", and one field carries both the
      # marker and the count. Deliberately separate from `retried?` (the keep-alive re-send).
      def resent? : Bool
        @resent_count > 0
      end

      # The RFC 6455 close code the origin sent, and how many INBOUND frames this variation's
      # session carried. nil on every non-WebSocket row, and on a WS session that never
      # upgraded — the same shape and the same argument as `grpc_status`/`grpc_message` above:
      # carried per row, emitted only when present, so an HTTP run's output is unchanged.
      #
      # `status` cannot carry either. For a WebSocket the handshake status is 101 BY
      # DEFINITION, so a sweep whose payloads all made the origin close with `1008 Policy
      # Violation` produced output byte-identical to one it accepted — `101 · matched` on every
      # row. And `length` counts the concatenated inbound BYTES, which cannot distinguish one
      # 90-byte answer from thirty 3-byte keepalives.
      getter ws_close_code : Int32?
      getter ws_frames_in : Int32?

      # What stopped this row's read when it was gori: an event-stream bound
      # (`Repeater::Result#bounded`, #1631), or `CAPPED`. `incomplete_reason` then names gori's
      # stop instead of blaming the origin, also on a row whose body was not kept. Not persisted:
      # a reopened run's rows read nil.
      getter bounded : String?

      # The body reached the capture ceiling (`Proxy::Codec::Body::CAPTURE_READ_MAX`).
      CAPPED = "cap"

      # The group a grouped sweep sent this row in, from 1 (`Fuzz.group_of`); nil for every
      # other run. Not stored: a saved run's label names the size it is derived from.
      property group : Int64?

      # When its request went out, in Unix microseconds, for a surface that files the row later.
      # Not stored: nil on a row read back from a saved run, and on a WebSocket session's.
      property sent_at_us : Int64?

      # How many redirects the run followed for it: `head` and `body` answer the last hop, not
      # `request`. Not stored, so 0 on a row read back from a saved run says nothing.
      property redirects : Int32 = 0

      # KEYWORD-ONLY, for the reason `Repeater::Result`'s tail is (see its comment): three
      # same-typed nilable scalars appended by three different fixers is exactly how `retried`
      # and `timed_out` got written into each other's field twice.
      def initialize(@index, @payloads, @position, @status, @length, @words, @lines,
                     @duration_us, @error, @matched, @incomplete, @extracted,
                     @head = nil, @body = nil, @request = nil, @retried = false,
                     @chain_error = nil, @grpc_status = nil, @grpc_message = nil,
                     @timed_out = false, @resent_count = 0, @wire = nil, *,
                     @ws_close_code : Int32? = nil, @ws_frames_in : Int32? = nil,
                     @stop_hit : Bool = false, @shape : Int64? = nil,
                     @extracts : Array(String?)? = nil, @extractors : Array(Extractor)? = nil,
                     @bounded : String? = nil, @group : Int64? = nil)
      end

      # `label → value` for each extractor this row carries, nil for a miss. Empty when the row
      # has no extractor, or no labels (a saved row read back without its run).
      def extract_pairs : Array({Extractor, String?})
        values = @extracts
        list = @extractors
        return [] of {Extractor, String?} unless values && list
        list.map_with_index { |e, i| {e, values[i]?} }
      end

      # The response-shape fingerprint (`Fuzz::Shape`, issue #1351) — the key
      # `Fuzz::Clusters` groups rows by. Computed by `Matcher#build` over the body it already
      # decoded, so it survives a row whose bytes the run did not keep. nil only on a row read
      # back from a run saved before shapes were recorded; `Clusters` keys that one by
      # `Shape.approximate`.
      getter shape : Int64?

      # This row met the run's separate STOP condition (`StopOn#condition`) — the row that
      # ended, or paused, the sweep. Distinct from `matched?`: the condition is its own
      # match/filter set, independent of the run's matchers, so the row that says "the login
      # succeeded" can be one `--mc` never selected. Not persisted per row — a saved run
      # records the verdict as its `condition_met` status and the row that TRIPPED it as
      # `fuzz_runs.stop_idx` (`DoneEvent#stop_index`), and the row itself is kept by
      # `interesting?`.
      getter? stop_hit : Bool

      # The row did not get an answer to judge: a send error, or a chain that could not build
      # its payload. One row counts once however many times it was retried.
      def failed? : Bool
        !error.nil? || !chain_error.nil?
      end

      # The row carries something the run OBSERVED beyond its metrics: a match, a failed send, a
      # payload that did not go out as declared, a re-send (pool or `--retries`), a truncated
      # capture, or the stop condition. The one predicate every surface keeps rows by — the
      # CLI's printed rows, MCP's live cache and the archive's `keep: interesting` — so the
      # three cannot come to disagree about which unmatched row was worth keeping.
      def interesting? : Bool
        matched? || !error.nil? || !chain_error.nil? || retried? || resent? || incomplete? || stop_hit?
      end

      # The bytes this row retains: what a queue of rows is bounded by (`ByteGate`). Its text
      # counts beside its messages: `--extract '(?s)(<div.*)'` holds a page per row.
      def held_bytes : Int64
        held = {head, body, request, wire}.sum(0_i64) { |part| part.try(&.size) || 0 }
        held += payloads.sum(0_i64, &.bytesize)
        held += error.try(&.bytesize) || 0
        values = extracts || {extracted}
        held + values.sum(0_i64) { |value| value.try(&.bytesize) || 0 }
      end

      # This row without the message bytes it retains: every metric and flag stays. A copy of the
      # struct rather than a `new` naming its fields, so a field added later is carried too.
      def without_bytes : Result
        row = self
        row.drop_bytes
        row
      end

      # This row with its text replaced by a surface's shortened copies.
      def with_text(*, payloads : Array(String), error : String?, extracted : String?,
                    chain_error : String?, grpc_message : String?, extracts : Array(String?)?) : Result
        row = self
        row.replace_text(payloads, error, extracted, chain_error, grpc_message, extracts)
        row
      end

      protected def drop_bytes : Nil
        @head = @body = @request = @wire = nil
      end

      protected def replace_text(@payloads, @error, @extracted, @chain_error, @grpc_message, @extracts) : Nil
      end

      # The same row carrying its session's WebSocket facts. A copy-returning method rather
      # than two more arguments threaded through `Matcher#build`: the matcher is the one build
      # site for every `Fuzz::Result` and it reads the SYNTHESIZED `Repeater::Result` alone —
      # keeping it ignorant of `WsOutcome` is what makes "the matcher is unchanged" true rather
      # than nearly true. `Engine#run_one_ws` applies this at the one seam that has both.
      #
      # The close code joins the shape here, the one seam holding both: `status` is 101 for
      # every session, so without it an accepted and a policy-closed session were one cluster.
      def with_ws(o : WsOutcome) : Result
        Result.new(@index, @payloads, @position, @status, @length, @words, @lines,
          @duration_us, @error, @matched, @incomplete, @extracted,
          @head, @body, @request, @retried, @chain_error, @grpc_status, @grpc_message,
          @timed_out, @resent_count, @wire,
          ws_close_code: o.close_code, ws_frames_in: o.frames_in, stop_hit: @stop_hit,
          shape: Shape.with_ws(@shape, o.close_code, o.frames_in),
          extracts: @extracts, extractors: @extractors, bounded: @bounded)
      end
    end

    # Live counters. `total` is nil when the run size is unknown (cluster bomb / brute
    # force overflowing Int64).
    record Progress,
      # PAYLOADS completed — one per generated variation, and therefore the numerator that
      # belongs against `total`. NOT the number of requests: see `requests`.
      sent : Int64,
      total : Int64?,
      matched : Int64,
      errors : Int64,
      # Attempts the gate REFUSED before the socket (Sandbox / an exclude rule / an unbound
      # session binding), and the first refusal's text. Carried on Progress rather than left
      # on the Backend because the surfaces that must not render a fully-refused run as
      # "0 matches" only ever see events. See `Fuzz::Backend#blocked`.
      blocked : Int64 = 0_i64,
      blocked_reason : String? = nil,
      # REQUESTS actually put on the wire — `CappedBackend#sent`, the counter `max_requests`
      # is enforced against, so a payload the gate refused is in `sent` and not here. Retries and
      # redirect hops each cost one here and NONE in `sent`,
      # so the two diverge by up to `(retries + 1) * (max_redirects + 1)`: a 3-payload sweep
      # with `--follow-redirects` against a redirect chain reported "3 sent" for 18 real
      # requests. For a tester working inside an agreed request budget on a client's
      # production system — or against anything that rate-limits or alerts on volume — this
      # is the number that matters, and mine/discover have always published it as their own
      # `sent`. Kept as a SECOND field rather than replacing `sent`, because `sent/total` is
      # the progress meter's fraction and would otherwise run past 100%.
      requests : Int64 = 0_i64,
      # Requests that left a STALE gRPC length prefix, out of how many were scanned, plus the
      # first `Grpc.framing_error` sentence. Non-zero only for a run whose template is a gRPC
      # request that framed cleanly before a payload was spliced in (`Matcher#grpc_template?`).
      #
      # Carried on Progress for the same reason `blocked`/`blocked_reason` are: a surface that
      # must not report a mis-framed sweep as `3 sent · 0 errors` only ever sees events. gori
      # does NOT re-frame the body (P7 — the payload is the operator's test case); this is the
      # one line that says so, the counterpart of the `--verbatim` note Content-Length gets.
      grpc_stale : Int64 = 0_i64,
      grpc_requests : Int64 = 0_i64,
      grpc_stale_reason : String? = nil,
      # WebSocket sessions that came back with a non-fatal ADVISORY, and the first one's
      # sentence: a handshake whose `Sec-WebSocket-Accept` did not verify, a delivery the
      # engine could not confirm, a script that stopped early because the peer sent CLOSE, or a
      # transcript a capture cap cut short.
      #
      # Carried on Progress for the reason `blocked`/`grpc_stale` are — a surface that must not
      # report a half-delivered sweep as `50 sent · 0 errors` only ever sees events. NOT folded
      # into `errors`: the session ran and its response is real evidence, so counting it as a
      # failed send would both inflate the error tally and flip the exit code of a clean run.
      # And not dropped, which is the silent false negative this field exists to prevent.
      ws_notes : Int64 = 0_i64,
      ws_note_reason : String? = nil,
      # The run's request-time macro (#1350): how often its steps ran, how many failed, how many
      # candidates that cost, and the first failure's sentence. nil for a run with no macro.
      #
      # Carried on Progress for the reason `blocked` / `ws_notes` are: a surface that must not
      # render a run whose macro failed as `50 sent · 0 errors` only ever sees events. The
      # skipped candidates ARE errors (their rows carry `RequestMacro::ERROR_PREFIX`), so
      # `errors` already says so; this is what says WHY.
      request_macro : Gori::RequestMacro::Tally? = nil,
      # ROWS that ended as a failure, the unit that compares to `sent`. `errors` also counts
      # every superseded retry attempt, so a run whose first attempts all failed and whose
      # retries all answered had `errors >= sent` and read as "all failed" (`Fuzz.all_failed?`).
      failed : Int64 = 0_i64,
      # Rows the origin answered as a rate limit (`Repeater::Result#rate_limited?`). Each is a
      # real response and stays matchable, but its payload was not tested, and a run of them
      # otherwise ends `N sent · 0 errors`.
      limited : Int64 = 0_i64,
      # Rate-limited answers the run waited out and sent again (`Config#limit_backoff?`). Those
      # payloads were tested; the count is why the run took longer than its rate says.
      backed_off : Int64 = 0_i64,
      # Rows auto-calibration dropped, and rows it kept only because the response gives the
      # payload's markup back unescaped (`Matcher#calibrated_out`, `#raw_echoes`).
      calibrated_out : Int64 = 0_i64,
      raw_echoes : Int64 = 0_i64,
      # The run's slowest row, when it stands far out from the rest (`Timing#outlier`).
      slowest : SlowRow? = nil

    # What auto-calibration did to a finished run's rows, or nil when it did nothing.
    def self.calibration_note(dropped : Int64, kept : Int64) : String?
      return nil if dropped == 0 && kept == 0
      note = "auto-calibration dropped #{Gori.plural(dropped, "row")} that looked like the target's own noise"
      return note if kept == 0
      "#{note}, and kept #{kept} that #{kept == 1 ? "echoes its payload" : "echo their payloads"} unescaped"
    end

    # The facts `Progress` carries about calibration and timing — the one spelling MCP and
    # `gori run fuzz save` emit, each present only when it happened. `text` is the surface's
    # sanitizer, as in `Clusters.emit`.
    def self.emit_run_facts(j : JSON::Builder, calibrated_out : Int64, raw_echoes : Int64,
                            slowest : SlowRow?, text : String -> String) : Nil
      if note = calibration_note(calibrated_out, raw_echoes)
        j.field "calibrated_out", calibrated_out
        j.field "raw_echoes_kept", raw_echoes
        j.field "calibration_note", note
      end
      return unless s = slowest
      j.field("slowest") do
        j.object do
          j.field "index", s.index
          j.field "duration_us", s.duration_us
          j.field "median_us", s.median_us
          j.field "timed_out", s.timed_out
          j.field("payloads") { j.array { s.payloads.each { |p| j.string text.call(p) } } }
        end
      end
    end

    # The sentence a surface adds to a finished run when the origin rate-limited part of it.
    def self.limited_note(limited : Int64, backed_off : Int64 = 0_i64) : String?
      if limited > 0
        "#{limited} answered as rate-limited (429/503)#{backed_off > 0 ? " even after a pause" : ""}, so " \
        "#{limited == 1 ? "that payload was" : "those payloads were"} not tested: lower the rate and re-run"
      elsif backed_off > 0
        "#{backed_off} rate-limited (429/503) #{backed_off == 1 ? "answer was" : "answers were"} waited out and " \
        "re-sent, so every payload was tested: a lower rate avoids the wait"
      end
    end

    # The prefix `Engine#follow_redirects` puts on a row's `error` when a hop it CHOSE to follow
    # failed — the gate refused the origin's `Location`, or the hop's socket died — while the
    # payload's own answer (the 3xx) is kept as the row's response. One spelling, shared with
    # `Matcher#eligible?`: that row still HAS a status, a head and a body, so it stays matchable
    # on them (`--mc 302` is exactly how an open-redirect sweep names its finding), which a
    # plain "error ⇒ nothing arrived" reading would have thrown away a second time.
    REDIRECT_HOP_REFUSED = "redirect hop refused: "

    # The most requests a run can put on the wire, as far as it is known up front: the
    # candidate `total` bounded by a positive `max_requests` (the engine enforces that cap
    # through `CappedBackend`, calibration and retries included). Nil when neither is known.
    # What the surfaces' huge-run gates judge (`gori run fuzz`'s `--force`, MCP's
    # BUDGET_EXHAUSTED), so a run the operator already capped is not refused for a candidate
    # count it will never send (#1209).
    #
    # `macro_requests` is what a request-time macro's steps add to the candidates (#1350): they
    # are the run's traffic and are charged to the same cap, so a per-request macro over a set
    # near a gate's ceiling is over it, and saying so before the run beats stopping half of it.
    def self.request_bound(total : Int64?, max_requests : Int64?, macro_requests : Int64 = 0_i64) : Int64?
      cap = max_requests.try { |m| m > 0 ? m : nil }
      return cap unless total
      wire = total > Int64::MAX - macro_requests ? Int64::MAX : total + macro_requests
      cap ? {wire, cap}.min : wire
    end

    # How many payloads the scope gate may refuse in a run under `max_requests`, which a refusal
    # costs nothing of. The huge-run gates admit any candidate count under a cap
    # (`request_bound`), so a run whose every payload is refused needs an end of its own.
    REFUSED_FLOOR = 10_000_i64

    def self.refused_out?(blocked : Int64, max_requests : Int64?) : Bool
      return false unless (cap = max_requests) && cap > 0
      blocked >= {cap, REFUSED_FLOOR}.max
    end

    # How a finished run ended. An ENUM so a consumer can `case … in` it and a new verdict is
    # a compile error at every one of them, rather than the string it used to be — MCP mapped
    # any status it did not know to `:error`, so adding one would have read as a failed run.
    enum Terminal
      Done
      BudgetExhausted
      ConditionMet
      Stopped
      Error

      # The durable spelling — `fuzz_runs.status`, MCP's `status`, the CLI's JSON.
      def label : String
        to_s.underscore
      end
    end

    # One durable verdict across CLI, TUI and MCP. `max_requests` is a wire-attempt budget,
    # so exhausting it before every payload completes is a partial run rather than `done`.
    #
    # `stop_reason` is `DoneEvent#stop_reason`: non-nil when the run's own `stop_on` ended
    # it, which is the run reaching its goal rather than being cut short — so it outranks
    # `stopped` (the engine stopped itself; nobody pressed ^X) and the budget.
    def self.terminal_verdict(progress : Progress, stopped : Bool, max_requests : Int64?,
                              errored : Bool = false, stop_reason : String? = nil) : Terminal
      return Terminal::Error if errored
      return Terminal::ConditionMet if stop_reason
      return Terminal::Stopped if stopped
      # The project request budget (#1601) refused a payload: a partial run, like its own cap.
      # A busy project database that would not lease a slot spent nothing: that is an error.
      if r = progress.blocked_reason
        return Terminal::Error if r == Gori::Outbound::BUDGET_UNAVAILABLE_ERROR
        return Terminal::BudgetExhausted if Gori::Outbound.budget_refusal?(r) || r == Gori::RequestMacro::BUDGET_ERROR
      end
      incomplete = if total = progress.total
                     progress.sent < total
                   else
                     true
                   end
      incomplete && cap_ended?(progress, max_requests) ? Terminal::BudgetExhausted : Terminal::Done
    end

    private def self.cap_ended?(progress : Progress, max_requests : Int64?) : Bool
      return false unless cap = max_requests
      progress.requests >= cap || refused_out?(progress.blocked, cap)
    end

    # Every send failed and none matched: a dead port, a wrong scheme or a down host, not a
    # sweep that found nothing. The one test all three surfaces use. A run its `stop_on` ended
    # reached its goal, and a nil or zero `sent` never sent anything to fail.
    def self.all_failed?(sent : Int64?, errors : Int64, matched : Int64 = 0_i64,
                         condition_met : Bool = false) : Bool
      return false if condition_met || matched > 0 || errors == 0
      !sent.nil? && sent > 0 && errors >= sent
    end

    # `terminal_verdict`'s durable spelling, for the consumers that store or print it.
    def self.terminal_status(progress : Progress, stopped : Bool, max_requests : Int64?,
                             errored : Bool = false, stop_reason : String? = nil) : String
      terminal_verdict(progress, stopped, max_requests, errored, stop_reason).label
    end

    # Engine → consumer events. A union (not a class hierarchy) so `Channel(Event)`
    # carries them without boxing surprises. Progress is the counters as they are when the
    # consumer takes it (`Engine#run`), never queued; Result/Done/Error are never dropped.
    record ProgressEvent, progress : Progress
    record ResultEvent, result : Result
    # `stop_reason` is set when the run's `stop_on` ended it (`Terminal::ConditionMet`) — a
    # sentence naming what was met, for the finish line every surface prints. `stopped` is
    # then true as well: the engine stopped itself exactly as ^X would.
    #
    # `stop_index` is the `Result#index` of the row that tripped it (issue #1270), set exactly
    # when `stop_reason` is. The engine is the only place that knows it: an `after_matches`
    # stop trips on a row whose `stop_hit?` is false, and under concurrency other in-flight
    # rows can meet the condition after the one that fired, so no surface can derive it from
    # the rows. Saved runs record it as `fuzz_runs.stop_idx`.
    record DoneEvent, progress : Progress, stopped : Bool, stop_reason : String? = nil,
      stop_index : Int64? = nil
    record ErrorEvent, message : String

    # Which result rows a run's ARCHIVE keeps — the CLI/MCP saved run and the TUI spool behind
    # Shift-E. The live views (the TUI pane, MCP's live cache, the CLI's printed rows) are not
    # governed by it.
    #
    # `Interesting` keeps the rows `Result#interesting?` names and drops the rest. The run's
    # counters stay whole-run either way (`fuzz_runs.sent/matched/errors` count every request),
    # and `fuzz_runs.keep` records the policy, so a saved run reads "12 of 100,000 rows kept"
    # instead of looking like a lost archive. `idx` stays the engine's job index, so a kept row
    # keeps its real payload position and the gaps are the dropped rows.
    enum Keep
      All
      Interesting

      def label : String
        to_s.underscore
      end

      def self.parse?(token : String?) : Keep?
        case token.try(&.strip.downcase)
        when "all"         then All
        when "interesting" then Interesting
        end
      end

      # Does the archive keep this row?
      def keeps?(result : Result) : Bool
        all? || result.interesting?
      end
    end

    alias Event = ProgressEvent | ResultEvent | DoneEvent | ErrorEvent

    # All knobs for a run. A mutable class (not a record) because the TUI config
    # overlay binds and edits one instance live; a run reads its own `snapshot` of it.
    class Config
      property mode : Mode
      property concurrency : Int32
      property rps : Float64?       # requests/sec cap (nil = unlimited)
      property throttle_ms : Int32? # fixed delay between sends (alt. to rps)
      property retries : Int32      # retries on a network error
      property retry_pause : Time::Span
      property timeout : Time::Span? # per-request connect+read timeout override
      # When to stop reading an event-stream response (#1631); nil reads it to the idle timeout.
      property sse : Repeater::StreamBound?
      property? follow_redirects : Bool
      property max_redirects : Int32
      property? update_content_length : Bool # recompute CL after body substitution
      # ON also ADDS a Content-Length when the template carries a body and declares none
      # (#905; `Generator` passes `add_when_missing: true` to every `ContentLength.sync`),
      # which is what the Repeater's ^L / `auto_content_length` has always done. It used to
      # stop short of that, and the gap was silent: a template with a body and no
      # `Content-Length` went out with nothing framing it, so an HTTP/1.1 origin read a
      # ZERO-LENGTH body (a request body has no close-delimited form) and every payload was
      # scored against a request the origin never read a body from.
      #
      # OFF — `--verbatim`, or `^O ▸ Advanced ▸ Auto Content-Length` — is what a deliberately
      # unframed or mis-framed request wants. `Plan#unframed_body?` reports that combination so
      # a surface can say the body will not be framed rather than let it go quiet again.
      # Recompute the gRPC 5-byte length prefix after a payload is spliced into a gRPC
      # message body — the opt-in inverse of the `grpc_stale` notice, and DEFAULT FALSE.
      #
      # The default is the P7 answer and stays it: a payload that changes the message length
      # leaves the prefix declaring the old one, gori SAYS so once per run (`grpc_stale`
      # below) and sends the operator's bytes, because a deliberately-wrong length prefix is
      # one of the standard gRPC parser tests. This flag is for the other run — a sweep of an
      # ordinary unary call where every request being rejected at the framing layer is noise,
      # not the test — and it is exactly the shape `update_content_length` already has for the
      # other length declaration in the same request.
      #
      # Applied by `Generator` (beside the Content-Length pass, and size-preservingly) rather
      # than at the send seam, so `Result#request` and the matcher's own `grpc_stale` scan
      # both read the bytes that went out.
      property? reframe_grpc : Bool
      property? auto_calibrate : Bool # drop responses identical to the baseline
      property keep_bodies : Symbol   # :none | :matched | :all
      property max_requests : Int64?  # hard cap on total sends
      # Stop once this many rows matched the run's own matchers (issue #1240). N=1 stops on the
      # first hit — the shape a credential / IDOR sweep wants. nil = run to the end, which is
      # every sweep that came before. The SEPARATE `stop_on` condition (a body regex, a status,
      # a header, a time) rides `Matcher#stop_condition` rather than Config, because it is a
      # match/filter predicate the matcher evaluates on the one decode it already paid for. The
      # run lands `Terminal::ConditionMet` when either fires — its own status, not `stopped`.
      property stop_after_matches : Int32?
      # Which result rows the ARCHIVE keeps (the CLI/MCP saved run and the TUI spool) — the live
      # views are never governed by it. `Keep::All` (the default) is today's behaviour: every
      # row written. `Keep::Interesting` writes only the rows `Result#interesting?` names, so a
      # 100k-request sweep does not grow the project by one row per request. The counters and
      # `idx` stay whole-run; see `Fuzz::Keep`.
      property keep : Keep
      # Reuse one connection across many sends instead of dialing per request — `ConnPool` on
      # HTTP/1.1, `H2Pool` on h2, both behind `Repeater::Pool`. On by default: a sweep pays one
      # TCP — and, on https, one TLS — handshake per WORKER rather than per request, which is
      # the single largest cost of a run against a remote origin. Turn it off to make every
      # request a fresh connection: per-connection origin state (a connection-scoped rate
      # limit, a load balancer pinning by connection, a target you are probing for keep-alive
      # behaviour itself) is then observable per payload again. Requests the pool cannot prove
      # unambiguous — a mis-declared Content-Length, `Connection: close`, CL+TE — get their own
      # connection regardless of this flag.
      #
      # h2 was excluded from this until `H2Pool`, which mattered more than an opt-in flag
      # normally would: `gori run fuzz`'s `http2 = force_h2 || seed.http2` (and the TUI's ⇧I)
      # turn h2 ON for any sweep seeded from a captured h2 flow, so the default workflow
      # against a modern target was the one paying a handshake per payload.
      property? keep_alive : Bool
      # A 429, or a 503 naming `Retry-After`, holds every worker for the wait it asks and is
      # re-sent for as long as the target lets some of the run through (`LimitGate`), so the
      # payload is tested instead of counted as `limited`. On by default. Off for the run where
      # the limiter is the subject: each rate-limited answer is then the row.
      property? limit_backoff : Bool = true
      # The least such a wait lasts, doubling while the target answers nothing at all.
      property limit_pause : Time::Span = 500.milliseconds
      # Race condition (last-byte-sync) mode: nil = off (the ordinary Mode-driven sweep runs).
      # N = dial N dedicated connections to the origin, hold back the request's final byte on
      # each, then release every held-back byte in one tight write loop so the target receives
      # all N as close to simultaneously as gori's single-threaded fiber scheduler allows. Over
      # HTTP/2 and HTTP/3 the N requests are streams of one connection whose final frames leave in
      # a single packet instead.
      #
      # With payloads to place, `Mode`/`Generator` build the sweep as always and it goes out N
      # requests at a time, one group after another (`Fuzz::Engine#grouped?`). With none, the
      # race is ONE group of N copies of the request and `Mode` plays no part.
      property race_count : Int32?
      # Exact raw wire bytes sent (and fully read) on each race connection BEFORE the held-back
      # race request is queued — equalizes per-connection TLS-handshake/accept latency, which
      # narrows the achievable release window in practice. nil = no warm-up. Never synthesized:
      # the operator supplies the exact bytes (mirrors `--request=FILE`'s raw-bytes contract),
      # because gori does not guess a "harmless" request on the operator's behalf, and reusing
      # the race request itself as its own warm-up would perform a non-idempotent action once
      # before the timed attempt. HTTP/1.1 only: an h2/h3 group shares one connection.
      property race_warmup : Bytes?
      # WebSocket only: the gap of server silence that ends each session's drain, and whether to
      # send the template's own `Sec-WebSocket-Key` rather than a fresh one per session.
      #
      # `ws_idle` is the WS transport's pacing knob and `timeout` is NOT its synonym —
      # `WsEngine.send` takes `idle`/`deadline` and no per-operation timeout at all, which is
      # what `gori run repeater send --timeout`'s own help text already says. Keeping them
      # separate is why a WS run can report `timeout` as ignored instead of quietly honouring
      # neither.
      #
      # `ws_keep_key` lets an absent, short, duplicate or non-base64 key be the thing under
      # test; without it every session dials with a fresh conforming key and that test is
      # unreachable. Same spelling and same default as `Repeater::Plan#send_ws`.
      property ws_idle : Time::Span
      property? ws_deflate : Bool
      property? ws_keep_key : Bool

      # PER-RUN TLS fingerprint override (#844): the name of a `Settings::TLS_PRESETS` entry
      # every send in this run presents, or nil to use whatever the destination policy says.
      #
      # RUN-level rather than per request, and that is the honest granularity: keep-alive
      # parks a socket whose handshake is already done, so a per-request fingerprint would be
      # a value the wire cannot carry. It rides `Config` (not `PlanOptions`) because this is
      # what a finished run has to be able to REPORT — "which handshake produced these
      # results" is a property of the result set, and `Config` is what every surface already
      # reads a run's settings back off.
      #
      # An APPROXIMATION of the named client's hello, exactly as #822 documents the presets.
      # A run tagged `chrome` did not send Chrome's ClientHello; it sent gori's, shaped by
      # Chrome's value-level fields. `gori settings tls-fingerprint --preset chrome` prints
      # the JA3/JA4 that actually goes out.
      property tls_preset : String?

      # The run's request-time macro (#1350): Repeater sessions replayed before a candidate so a
      # per-request CSRF token or nonce is fresh when the candidate resolves its `$BIND.NAME`.
      # nil (and `off`) is every run that came before. RUN-level and carried here, like
      # `tls_preset`, because a finished run has to be able to say which macro produced its
      # results, and `Config` is what every surface already reads a run's settings back off.
      # `Plan.build` turns it into a `RequestMacro::Lane` and refuses one it cannot honour.
      property request_macro : Gori::RequestMacro::Spec?

      def initialize(@mode : Mode = Mode::Sniper,
                     @concurrency : Int32 = 20,
                     @rps : Float64? = nil,
                     @throttle_ms : Int32? = nil,
                     @retries : Int32 = 0,
                     @retry_pause : Time::Span = 1.second,
                     @timeout : Time::Span? = nil,
                     @follow_redirects : Bool = false,
                     @max_redirects : Int32 = 5,
                     @update_content_length : Bool = true,
                     @reframe_grpc : Bool = false,
                     @auto_calibrate : Bool = false,
                     @keep_bodies : Symbol = :matched,
                     @max_requests : Int64? = nil,
                     @stop_after_matches : Int32? = nil,
                     @keep : Keep = Keep::All,
                     @keep_alive : Bool = true,
                     @race_count : Int32? = nil,
                     @race_warmup : Bytes? = nil,
                     @ws_idle : Time::Span = Repeater::WsEngine::DEFAULT_IDLE,
                     @ws_keep_key : Bool = false,
                     @ws_deflate : Bool = false,
                     @tls_preset : String? = nil,
                     @request_macro : Gori::RequestMacro::Spec? = nil,
                     @sse : Repeater::StreamBound? = Repeater::StreamBound::SWEEP)
      end

      # The copy a run owns (`Fuzz::Plan.build`). The TUI edits its `Config` in place while a
      # run is in flight (Mode, the CONFIG rows, a session save), and `Generator` and `Engine`
      # read the config per request. A run that shared the instance therefore swept a Mode it
      # was never confirmed for. `dup` is shallow: every field is a value or an immutable
      # record, and the warm-up bytes are copied below because a `Slice` shares its memory.
      def snapshot : Config
        copy = dup
        copy.race_warmup = @race_warmup.try(&.dup)
        copy
      end
    end
  end
end
