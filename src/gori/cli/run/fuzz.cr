# `gori run fuzz` — fuzz/intrude a request: mark §…§ positions, sweep payloads.
# The shared numeric/brute/encode/case/hash/regex/rate/nonneg/regex_replace flag
# parsers (also used by `gori run discover`) live in ./fuzz_args.cr, not here.
module Gori
  module CLI
    module Run
      FUZZ_AUTO_CAP = 100_000_i64 # above this (or unknown), require --force or --max-requests

      # What a `--flow` / `--repeater` / `--request` / stdin source resolved to.
      #
      # A record rather than the tuple this used to be: WebSocket seeding added a sixth member,
      # and a six-wide positional tuple destructured at the call site is exactly the shape that
      # let `Repeater::Result`'s same-typed tail get written into the wrong field twice (see its
      # constructor comment).
      record FuzzSeed,
        text : String,
        target : String?,
        http2 : Bool,
        evidence : Bool,
        sni : String?,
        # The session's outbound frames, or nil when the seed is not a WebSocket. Non-nil is
        # what makes this a WS run — see `Fuzz::PlanOptions#ws_messages`.
        ws : Array(Fuzz::WsMessageSource)? = nil,
        # The seeding SESSION's TLS fingerprint (#844), or nil. Carried for the same reason
        # `sni` is: a sweep seeded from a tab has to dial the handshake that tab dials, or
        # every result is about a ClientHello the tab never sends. `--tls-preset` overrides it.
        tls_preset : String? = nil,
        # The seed went out over HTTP/3 (a flow captured as `HTTP/3`, a session saved as h3).
        http3 : Bool = false

      @[Subcommand("fuzz", help: [
        {"fuzz [<id>]", "Fuzz/intrude a request: mark §…§ positions, sweep payloads"},
        {"fuzz create", "Prepare a Fuzzer tab without sending (needs --project or --db)"},
        {"fuzz save/list/show", "Persist and inspect complete fuzz-run results (delete removes one)"},
      ])]
      private def self.cmd_fuzz(args : Array(String)) : Nil
        case args.first?
        when "create" then cmd_fuzz_execute(args[1..], prepare: true)
        when "save"   then cmd_fuzz_execute(args[1..], save_results: true)
        when "list"   then cmd_fuzz_saved_list(args[1..])
        when "show"   then cmd_fuzz_saved_show(args[1..])
        when "delete" then cmd_fuzz_saved_delete(args[1..])
        else               cmd_fuzz_execute(args)
        end
      end

      private def self.cmd_fuzz_execute(args : Array(String), save_results : Bool = false, prepare : Bool = false) : Nil
        run_only_flag : String? = nil
        create_name : String? = nil
        proj = ProjectFlags.new
        flow_id : Int64? = nil
        repeater_id : Int64? = nil
        request_file : String? = nil
        target_override : String? = nil
        sni : String? = nil
        tls_preset : String? = nil
        protocol : Symbol? = nil # `--http2` / `--http3`
        insecure = false
        auto = false
        marks = [] of String
        params = [] of String
        grpc_fields = [] of String
        mode = Fuzz::Mode::Sniper
        mode_given = false
        sources = [] of Fuzz::PayloadSource
        stdin_read = false
        payload_from = PayloadFromFlags.new
        macro_flags = RequestMacroFlags.new
        processors = [] of Fuzz::Processor
        auto_encode = true
        concurrency = 20
        rate : Float64? = nil
        throttle : Int32? = nil
        timeout : Time::Span? = nil
        sse = SseFlags.new
        retries = 0
        max_requests : Int64? = nil
        race : Int32? = nil
        race_warmup_file : String? = nil
        follow = false
        keep_alive = true
        backoff = true
        update_cl = true
        verbatim = false
        reframe_grpc = false
        auto_cal = false
        format = :text
        force = false
        allow_unscoped = false
        bind_from : Int64? = nil
        slot : String? = nil
        fail_if_no_matches = false
        record_policy = :none
        keep = Fuzz::Keep::All
        stop_after_matches : Int32? = nil
        stop_specs = [] of String
        extract_regex = nil.as(String?)
        extractor_specs = [] of String
        matcher = Fuzz::Matcher.new(keep_bodies: :none)
        ws_overrides = [] of Fuzz::WsMessageSource
        ws_idle_ms : Int64? = nil
        ws_keep_key = false
        ws_deflate = false
        ws_http_only = false

        command = prepare ? "gori run fuzz create" : (save_results ? "gori run fuzz save" : "gori run fuzz")
        positional = parse_args(args, "gori run fuzz") do |p|
          p.banner = "Usage: #{command} [<flow-id>] [options]   (mark positions with §…§)"
          p.on("--flow=ID", "Seed the template from a captured flow") { |v| flow_id = parse_flow_id(v, "gori run fuzz") }
          p.on("--repeater=ID", "Seed the template from a saved repeater session (ids from `gori run repeater list`). A WebSocket session seeds its handshake AND its outbound frames — mark positions in the frames and each variation runs one full RFC 6455 session") { |v| repeater_id = parse_flow_id(v, "gori run fuzz --repeater") }
          p.on("--request=FILE", "Read a raw HTTP request (may contain §…§) as the template") { |v| request_file = v }
          p.on("--name=NAME", "Fuzzer sub-tab name") { |v| create_name = v } if prepare
          project_options(p, proj, "read")
          p.on("--target=URL", "Send to this origin (scheme://host[:port]); required for --request/stdin") { |v| target_override = v }
          p.on("--http2", "Force HTTP/2") { protocol = agree(protocol, :h2, "--http2/--http3") }
          p.on("--http3", "Force HTTP/3 (QUIC; https only)") { protocol = agree(protocol, :h3, "--http2/--http3") }
          p.on("--sni=HOST", "TLS SNI override") { |v| sni = v }
          # RUN-level, not per request: keep-alive parks a socket whose handshake is already
          # done, so a per-request fingerprint is a value the wire could not carry. The
          # honesty clause is the same one every other surface carries — #822 documents these
          # as approximations and a sweep tagged `chrome` did not send Chrome's ClientHello.
          p.on("--tls-preset=NAME", "TLS fingerprint for this whole run: shape every ClientHello like #{Settings::TLS_PRESET_NAMES.join(" | ")} instead of gori's own, without touching the settings.json outbound_tls table. The destination's client certificate, protocol range and permissive flag still apply. An APPROXIMATION of that client's hello, not a byte-exact JA3 match — `gori settings tls-fingerprint HOST --preset NAME` prints what actually goes out") { |v| tls_preset = v }
          p.on("-k", "--insecure-upstream", "Do not verify upstream TLS certificates") { insecure = true }
          p.on("--auto", "Auto-mark every query / cookie / body parameter value") { auto = true }
          p.on("--param=NAME", "Mark the value of the query / cookie / body parameter NAME (repeatable): --auto narrowed to these names") do |v|
            abort "gori run fuzz: --param needs a non-empty NAME" if v.empty?
            params << v
          end
          p.on("--mark=TOKEN", "Mark each literal TOKEN occurrence as a position (repeatable)") do |v|
            abort "gori run fuzz: --mark needs a non-empty TOKEN" if v.empty?
            marks << v
          end
          # A gRPC field is named, not marked. Its wire encoding is not something a `§…§` can
          # usefully wrap — marking an `int32` means marking the octets of a varint, and `-3` is
          # a different set of octets as `int32`, `sint32`, `bool` or an enum — so the position
          # is the DECLARATION and the payload goes through it. Needs a descriptor set for the
          # rpc (`gori run grpc schema` says whether one is loaded); the field names are the
          # ones the Repeater's ␣Pf form and the History tree already show for the same flow.
          p.on("--field=SPEC", "Sweep a schema-known gRPC field of a unary request (repeatable). SPEC is a field name, a path into a nested message (profile.age), or a field number, with [i] to pick one occurrence of a repeated field (tags[1]); append ¦chain to run a Decoder chain over the payload BEFORE the declared type encodes it. The field must be PRESENT on the captured message — gori replaces an occurrence, it never adds one, so a proto3 field left at its default is not a position. Payloads for a `bytes` field are read as HEX (`de ad be ef`), because that declaration's value is binary") { |v| grpc_fields << v }
          p.on("--message=TEXT", "WebSocket: outbound text frame (repeatable; may carry §…§ positions; replaces the seed's stored frames)") { |v| ws_overrides << Fuzz::WsMessageSource.new(1, v) }
          p.on("--message-frame=SPEC", "WebSocket: one outbound frame with an explicit shape (repeatable; mixes with --message in order). SPEC is comma-separated key=value: opcode=text|bin|cont|close|ping|pong|<0-15>, fin=0|1, rsv=0-7, mask=0|1, mask_key=<hex>, len=<declared length>, and one of hex=|b64=|text= (text= runs to the end of SPEC). Example: opcode=close,hex=03ea6279650a") { |v| ws_overrides << fuzz_message_frame(v) }
          p.on("--idle-ms=N", "WebSocket: per-session server-silence timeout after the first inbound frame (100-60000, default 3000)") { |v| ws_idle_ms = parse_count(v, "--idle-ms").to_i64 }
          p.on("--ws-deflate", "Offer permessage-deflate without context takeover; match inflated replies") { ws_deflate = true }
          p.on("--ws-keep-key", "WebSocket: send the template's own Sec-WebSocket-Key instead of a fresh one per session (lets an absent/short/duplicate/non-base64 key be the thing under test)") { ws_keep_key = true }
          p.on("--ws-http-only", "Sweep a WebSocket template as plain HTTP: the handshake goes out as an ordinary request and its own answer (a 101, or the 2xx of an RFC 8441 extended CONNECT) is read as the response, instead of the framed exchange. The bytes are unchanged — this selects the engine, not a rewrite") { ws_http_only = true }
          p.on("--mode=MODE", "#{Fuzz::Mode.names.join(" | ")} (default sniper)") { |v| mode = parse_mode(v); mode_given = true }
          p.on("-wPATH", "--wordlist=PATH", "Payload set: a wordlist file, the NAME of a saved list (`gori run wordlist`), or - for stdin (once); repeatable, order → positions") do |v|
            sources << (v == "-" ? stdin_wordlist(stdin_read) : Fuzz::WordlistFile.new(v))
            stdin_read ||= v == "-"
          end
          p.on("--preset=NAME", "Payload set: a built-in preset (#{Fuzz::Presets.names.join("|")}); NAME:FILE merges a user file into it") { |v| sources << parse_preset(v) }
          p.on("--payloads=LIST", "Payload set: inline comma list (a,b,c)") { |v| sources << Fuzz::InlineList.new(v.split(',')) }
          p.on("--numbers=SPEC", "Payload set: FROM-TO[:STEP] (e.g. 1-100 or 0-255:5)") { |v| sources << parse_numbers(v) }
          p.on("--null=N", "Payload set: N empty payloads") { |v| sources << Fuzz::NullPayloads.new(parse_count(v, "--null")) }
          p.on("--brute=SPEC", "Payload set: CHARSET:MIN-MAX (e.g. abc:1-3)") { |v| sources << parse_brute(v) }
          # Values the project already captured (#1352): a QL picks the flows, a projection turns
          # them into a set. Built with no project attached; the plan builder reads it, so the
          # secret policy, the caps and the request preflight are the same on every surface.
          payload_from_flags(p, command, payload_from, "Payload set") { |spec| sources << Fuzz::ProjectSource.new(spec) }
          p.on("--prefix=STR", "Processing: prepend STR to each payload") { |v| processors << Fuzz::Prefix.new(v) }
          p.on("--suffix=STR", "Processing: append STR to each payload") { |v| processors << Fuzz::Suffix.new(v) }
          p.on("--encode=KIND", "Processing: url | urlall | base64 | hex") { |v| processors << Fuzz::Encode.new(parse_encode(v)) }
          p.on("--case=KIND", "Processing: upper | lower") { |v| processors << Fuzz::Case.new(parse_case(v)) }
          p.on("--hash=ALGO", "Processing: md5 | sha1 | sha256") { |v| processors << Fuzz::Hasher.new(parse_hash(v)) }
          p.on("--regex-replace=SPEC", "Processing: /pattern/replacement/ — the first character is the delimiter, so #a/b#X# puts a / in the pattern") { |v| processors << parse_regex_replace(v) }
          # A payload spliced into a query-string or form-body position is percent-encoded by
          # default (see `Fuzz::AutoEncode`); this is the way out, for a run whose payload IS
          # the raw byte. NOT `--verbatim`, which is the Content-Length knob two lines down —
          # a different axis in the same command, and overloading it would make "send it as
          # written" mean two things at once.
          p.on("--no-encode", "Splice payloads into query / form positions raw — no default URL-encoding (an explicit --encode still applies). Also the flag for an ALREADY-encoded payload: %00 would otherwise go out as %2500") { auto_encode = false }
          p.on("--concurrency=N", "Parallel requests (default 20)") { |v| concurrency = parse_count(v, "--concurrency") }
          p.on("--rate=RPS", "Cap requests/sec (0 = unlimited)") { |v| rate = parse_rate(v) }
          p.on("--throttle=MS", "Fixed delay between requests (ms)") { |v| throttle = parse_nonneg(v, "--throttle") }
          p.on("--timeout=SEC", "Per-request connect + idle timeout (seconds)") { |v| timeout = parse_count(v, "--timeout").seconds }
          sse_options(p, sse, Repeater::StreamBound::SWEEP)
          p.on("--retries=N", "Retries on a network error") { |v| retries = parse_nonneg(v, "--retries") }
          # Counted against REAL sends, not payloads: retries, redirect hops and baseline
          # calibration all charge it (Fuzz::CappedBackend), matching mine/discover/sequence
          # and MCP's `max_requests`, which honoured this knob while the CLI had no way to set it.
          p.on("--max-requests=N", "Hard cap on total requests sent (retries and redirect hops count)") { |v| max_requests = parse_count(v, "--max-requests").to_i64 }
          # Race condition: N dedicated connections, each held back one byte
          # short of complete, released together in one tight write loop. Bypasses --mode and
          # payloads: with a marked position it sends the sweep N requests at a time, and without
          # one it sends N copies of the request (see Fuzz::Config#race_count).
          p.on("--race=N", "Race condition: release N requests together (HTTP/1.1 last-byte sync, HTTP/2 or HTTP/3 single packet): the payloads in groups of N, or N copies of the request when no §…§ is marked") { |v| race = parse_count(v, "--race") }
          p.on("--race-warmup=FILE", "Race mode: send+read this raw request on each connection before it holds the race request") { |v| race_warmup_file = v }
          p.on("--follow-redirects", "Follow same-origin redirects") { follow = true }
          p.on("--no-keep-alive", "Dial a fresh connection for every request (default: reuse, on HTTP/1.1 and h2 alike)") { keep_alive = false }
          p.on("--no-backoff", "Keep a rate-limited answer (429, or 503 with Retry-After) as the row instead of waiting and re-sending it (default: wait, up to 30s at a time, and re-send while the origin still lets some requests through)") { backoff = false }
          # The Repeater's `--verbatim`, by the same name and with the same meaning: the template
          # goes out as written (see `Fuzz::PlanOptions#verbatim?`). It used to stop only the
          # Content-Length resync, so a bare-LF head was still promoted to CRLF and `$VAR`s still
          # expanded under the flag that says the bytes are the message.
          p.on("--verbatim", "Send the template as written: no $VAR/$GEN/binding expansion, no CRLF promotion of a bare-LF head, no client hints, no Content-Length resync or insertion, and on HTTP/2 or HTTP/3 no field-name lowercasing") do
            verbatim = true
            update_cl = false
          end
          # The Content-Length half alone (CL / CL-TE desync payloads that still use `$VAR`s or
          # bound session tokens), as `intercept edit` and MCP `update_content_length: false` have it.
          p.on("--no-update-content-length", "Leave Content-Length as the template declares it (no resync, no insertion); everything else still expands") { update_cl = false }
          # The mirror image of `--verbatim`, for the OTHER length declaration in the same
          # request. Default off, and the note below still fires for a run that leaves a
          # prefix stale — see `Fuzz::Config#reframe_grpc?` for why the default is that way.
          p.on("--reframe-grpc", "Recompute the gRPC 5-byte length prefix after each payload is spliced into the message (default: leave it as written and report it)") { reframe_grpc = true }
          p.on("--mc=SPEC", "Match status (e.g. 200,302,500-599,2xx)") { |v| matcher.match_status = v }
          p.on("--fc=SPEC", "Filter out status") { |v| matcher.filter_status = v }
          # The h2 `:status` of a gRPC response is 200 by definition, so --mc/--fc cannot tell
          # a granted call from `7 PERMISSION_DENIED`; the call status is in the `grpc-status`
          # trailer, which every row now carries. Numeric spec (7, >0, 1-16) — a `2xx` class
          # means nothing for a gRPC code.
          p.on("--mg=SPEC", "Match gRPC status from the grpc-status trailer, or grpc-web's in-body trailer frame (e.g. 7, >0, 1-16)") { |v| matcher.match_grpc = v }
          p.on("--fg=SPEC", "Filter out gRPC status") { |v| matcher.filter_grpc = v }
          p.on("--ms=SPEC", "Match response size (e.g. 1500,>1000)") { |v| matcher.match_size = v }
          p.on("--fs=SPEC", "Filter out response size") { |v| matcher.filter_size = v }
          p.on("--mw=SPEC", "Match word count") { |v| matcher.match_words = v }
          p.on("--fw=SPEC", "Filter out word count") { |v| matcher.filter_words = v }
          p.on("--ml=SPEC", "Match line count") { |v| matcher.match_lines = v }
          p.on("--fl=SPEC", "Filter out line count") { |v| matcher.filter_lines = v }
          # The dimension a time-based blind payload is the ONLY evidence for: same status,
          # same size, same body, and the origin took five seconds. Milliseconds, so a
          # `SLEEP(5)` sweep reads `--mt '>=4500'`. A send that TIMED OUT counts as a match
          # here (and nowhere else) — see `Fuzz::Matcher#eligible?`.
          p.on("--mt=SPEC", "Match round-trip time in ms (e.g. '>=5000' for a time-based blind payload)") { |v| matcher.match_time = v }
          p.on("--ft=SPEC", "Filter out round-trip time in ms") { |v| matcher.filter_time = v }
          p.on("--mr=REGEX", "Match response-body regex") { |v| matcher.match_regex = parse_regex(v) }
          p.on("--fr=REGEX", "Filter out response-body regex") { |v| matcher.filter_regex = parse_regex(v) }
          # The response HEAD dimension. `Fuzz::Matcher` has carried the predicate since the
          # Fuzzer landed and no surface could set it, so a run could match on the body but
          # never on `Set-Cookie:` / `X-Powered-By: PHP` / a `Location:` an open-redirect probe
          # produced — the one place a 200-on-everything target actually differs. A plain
          # case-insensitive substring over the raw head (not a regex): the head is short and
          # ASCII, and `Name: value` is what an operator types.
          p.on("--mh=TEXT", "Match a case-insensitive substring of the response HEAD (e.g. 'x-powered-by: php')") { |v| matcher.match_header = v }
          p.on("--fh=TEXT", "Filter out a case-insensitive substring of the response HEAD") { |v| matcher.filter_header = v }
          p.on("--extract=REGEX", "Grep-extract a value from each response (capture group 1)") { |v| extract_regex = v }
          p.on("--extractor=SPEC", "Pull a named value out of each response: [LABEL=]kind:selector — e.g. RID=header:x-request-id, jsonpath:data.id, regex:code=(\\d+) (repeatable; one column each)") { |v| extractor_specs << v }
          # Stop the run once the matchers have hit N times — N=1 ends it on the first hit, the
          # shape a credential / IDOR sweep wants. The run lands `condition_met`, not `stopped`,
          # and exits 0: the condition was the goal, and in-flight requests finish (see
          # `Engine#check_stop_condition`).
          p.on("--stop-after-matches=N", "Stop the run once the matchers have hit N times (1 = first hit); the run ends `condition_met`") { |v| stop_after_matches = parse_count(v, "--stop-after-matches") }
          # A SEPARATE stop condition, independent of --mc/--ms/…: end the run when THIS predicate
          # holds on a response. DIM:SPEC where DIM is status|grpc|size|words|lines|time|header|regex,
          # and !DIM negates (a filter) — `--stop-on '!regex:Invalid password'` stops when the body
          # no longer carries it. Repeatable; each DIM ANDs (a filter fires on any). Evaluated on
          # the same decoded body the matchers use, so it costs no extra decode.
          p.on("--stop-on=DIM:SPEC", "Stop when a response meets this condition (repeatable). DIM is status|grpc|size|words|lines|time|header|regex; !DIM negates (e.g. '!regex:Invalid password'). The run ends `condition_met`") { |v| stop_specs << v }
          # The result-capture filter for `fuzz save` (issue #1240): `interesting` stores only
          # matched rows plus the ones carrying an observed fact (an error, a re-send, a
          # truncated capture, the stop row), so a huge sweep does not write one archive row per
          # request. The run's counters stay whole-run and `idx` stays the payload position.
          p.on("--keep=POLICY", "Which result rows `fuzz save` stores: all (default) | interesting (matched + error/re-send/incomplete/stop rows only)") { |v| keep = parse_keep(v) }
          # A rotating CSRF token or nonce (#1350): Repeater sessions replayed before a candidate,
          # so the value they leave in the session bindings is fresh when the candidate resolves
          # its $BIND.NAME. The candidate must name the binding (a draft template or the active
          # slot's header) — the plan says so when it cannot carry one.
          request_macro_flags(p, macro_flags, "candidate")
          p.on("--ac", "Auto-calibrate: sample the target's noise and drop matching responses (an unescaped echo of a payload's markup stays)") { auto_cal = true }
          format_flag(p, [:text, :json, :jsonl], "Output: text (default) | json | jsonl") { |f| format = f }
          p.on("--force", "Run even when the request count is huge or unknown") { force = true; run_only_flag = "--force" if prepare }
          p.on("--bind-from=FLOW-ID", "Replay this captured flow FIRST so its response fills session bindings ($BIND.NAME; bare syntax: $NAME)") { |v| bind_from = parse_flow_id(v, "gori run fuzz"); run_only_flag = "--bind-from" if prepare }
          p.on("--slot=NAME", "Send as this SESSION SLOT — its header overlay, and its binding table for $BIND.NAME tokens (bare syntax: $NAME)") { |v| slot = v.strip; run_only_flag = "--slot" if prepare }
          p.on("--allow-unscoped", "Send even if the target is outside the project scope (Sandbox/exclude still apply)") { allow_unscoped = true; run_only_flag = "--allow-unscoped" if prepare }
          p.on("--fail-if-no-matches", "Exit 3 when no result matched") { fail_if_no_matches = true; run_only_flag = "--fail-if-no-matches" if prepare }
          p.on("--record-history=POLICY", "Also record sent request+response as History flows: none (default) | matched | all. Matched rows carry the flow_id; 'all' is capped at #{Fuzz::HistoryRecord::MAX} flows") { |v| record_policy = parse_record_history(v); run_only_flag = "--record-history" if prepare }
        end
        abort "gori run fuzz create: #{run_only_flag} is not accepted when preparing a tab" if run_only_flag
        refresh_verify_upstream(!insecure)

        # The run-wide `--payload-from-*` knobs, applied to every source now that argv is known,
        # so a flag modifies its sources wherever it was typed.
        refuse_orphan_payload_from_flags(command, payload_from, sources.any?(Fuzz::ProjectSource))
        sources = sources.map { |src| src.is_a?(Fuzz::ProjectSource) ? src.with_policy(payload_from.policy).as(Fuzz::PayloadSource) : src }

        request_macro = request_macro_spec("gori run fuzz", macro_flags)

        abort "gori run fuzz: too many arguments (expected at most one <flow-id>)" if positional.size > 1
        # One template source only. `--repeater` joins `--flow`/`--request` as a third mutually
        # exclusive seed — every pair is refused so a caller cannot silently get one ignored.
        sources_given = [request_file != nil, flow_id != nil, repeater_id != nil].count(true)
        abort "gori run fuzz: pick ONE template source — --flow, --repeater, --request (or a <flow-id>)" if sources_given > 1
        abort "gori run fuzz: <flow-id> and --flow/--repeater/--request cannot be combined" if positional.size == 1 && sources_given > 0
        # Resolve the bare captured-flow source BEFORE deciding whether a project is in play.
        # `fuzz save 42` uses the default project exactly like legacy `fuzz 42`; treating 42 as
        # project-less here refused the primary documented save form.
        flow_id ||= positional.first?.try { |s| parse_flow_id(s, "gori run fuzz") }
        # A project-less run (--request/stdin with no --project/--db/GORI_PROJECT) is DELIBERATELY outside any
        # project: `optional_project_outbound` says so on STDERR and skips the scope gate. Writing
        # its results into the ambient default project anyway would put a sweep the operator kept
        # out of a project straight into that project's History. Name the project to record.
        if (record_policy != :none || save_results || prepare) && !(flow_id || repeater_id || project_named?(proj.name, proj.db))
          feature = prepare ? "fuzz create" : (save_results ? "fuzz save" : "--record-history")
          abort "gori run fuzz: #{feature} needs a project — this run has none (--request/stdin " \
                "without --project/--db or $#{DEFAULT_PROJECT_ENV}). Pass --project NAME or --db PATH to say where the results go."
        end

        # Named project / --db always hydrates, even when `--request` is the template:
        # `--flow` used to skip this and `--request` then skipped `open_store`, so
        # `--slot` / `--bind-from` lied with SLOT_NO_PROJECT despite `--project`.
        hydrate_project_env(proj.name, proj.db) if project_named?(proj.name, proj.db)
        seed = fuzz_source(flow_id, repeater_id, request_file, proj.name, proj.db, format, stdin_read)
        text = seed.text
        default_target = seed.target
        evidence = seed.evidence
        # An explicit --sni wins; otherwise the source's own (a repeater session's stored SNI).
        # A capture's SNI goes with the capture's origin, never onto a `--target` (as
        # `repeater create --flow` has it).
        sni ||= seed.sni unless flow_id && target_override
        warn_target_path("gori run fuzz", target_override, text)
        # …and the same precedence for the fingerprint. `||=` rather than a `presence` fold, so
        # an explicit `--tls-preset ""` still means "no override for this run" and can take the
        # baseline half of an A/B against a tab that carries one.
        tls_preset = seed.tls_preset if tls_preset.nil?
        http2, http3 = transport(protocol, seed.http2, seed.http3)

        # ── the WebSocket decision, taken once ────────────────────────────────────────────
        #
        # By the SEED, not by a `--ws` flag: a template either declares an `Upgrade: websocket`
        # handshake or it does not, and asking the operator to say so again is a second source
        # of truth that can disagree with the bytes. `--ws-http-only` is the inverse escape
        # hatch, and it is a real test rather than a fallback — sweeping the handshake as an
        # ordinary request is what finds an origin that answers 200 to an upgrade.
        # `presence`, not the bare array: an EMPTY seed is a WebSocket capture whose only `out`
        # rows were gori's own advisories, or a server-push socket the client never wrote to.
        # A bare `Array` is truthy, so that used to make a FRAMED run with nothing to send —
        # every variation dialed a real socket, handshook, sent no frame, and then sat in
        # `WsEngine`'s no-frames branch until HANDSHAKE_TIMEOUT (15 s) instead of the
        # milliseconds an HTTP sweep of the identical bytes costs. A handshake-only script IS
        # that HTTP sweep, so fold to it. MCP folds the same way (`fuzz_ws_messages`).
        ws_seed = seed.ws.try { |f| f.empty? ? nil : f }
        # Assigned into a FRESH local first: `ws_idle_ms` is captured by the OptionParser block,
        # so Crystal keeps it `Int64?` at every later read and neither `||` nor a `.nil?` guard
        # narrows it in place. Clamped to the same 100–60000 window `gori run repeater send
        # --idle-ms` uses, so the two commands pace a session identically; unset falls through
        # to the transport's own default rather than a second copy of the number.
        ws_idle = (v = ws_idle_ms) ? v.clamp(100_i64, 60_000_i64).milliseconds : Repeater::WsEngine::DEFAULT_IDLE
        websocket = !ws_http_only && (ws_seed || !ws_overrides.empty?) &&
                    Repeater::WsEngine.replayable?(text)
        # `--message` / `--message-frame` REPLACE the seed's stored frames, the same rule
        # `gori run repeater send` applies (its `--message` overrides the session's rows).
        ws_messages = websocket ? (ws_overrides.empty? ? ws_seed : ws_overrides) : nil

        # Every refusal below fires BEFORE anything dials. A refusal that arrives after the
        # traffic is not a refusal — the argument `fuzz_preflight`'s own comment makes.
        #
        # `--race-warmup` is read by `Engine#run_race` and by nothing else. Without `--race` the
        # file was validated, read, handed to `Config#race_warmup` and never sent — the "knob
        # that silently did nothing" shape every other refusal here exists to close.
        if race_warmup_file && !race
          abort "gori run fuzz: --race-warmup applies to a --race run (add --race N, or drop the warm-up)"
        end
        # The separate stop condition, built from every --stop-on and attached to the run's
        # matcher BEFORE spec_error runs — so a stop-condition typo is refused by the same
        # validator, and it is evaluated on the one decode the matcher already pays for.
        extractors = Fuzz::Extractor.parse(extractor_specs, extract_regex)
        abort "gori run fuzz: #{extractors}" if extractors.is_a?(String)
        matcher.extractors = extractors
        unless stop_specs.empty?
          cond = Fuzz::Matcher.new
          stop_specs.each { |spec| parse_stop_on(spec, cond) }
          matcher.stop_condition = cond
        end
        # A match/filter spec that can never fire (`--ms 1O00`, `--mc 2OO`) used to run the
        # whole sweep and report `0 matched` — indistinguishable from "nothing there". This
        # now also names a bad --stop-on term ("stop match size spec …"). See
        # `Fuzz::Matcher#spec_error`.
        if spec_err = matcher.spec_error
          abort "gori run fuzz: #{spec_err}"
        end
        # `--keep interesting` governs the `fuzz save` archive; without a save there is no
        # archive to filter, so say so rather than let the flag do nothing (the "knob that
        # silently did nothing" shape the refusals above exist to close). --record-history is a
        # separate mechanism (History flows), unaffected by --keep.
        # A prepared tab stores it for the run it will be saved from, as MCP `create_fuzzer` does.
        if keep.interesting? && !save_results && !prepare
          abort "gori run fuzz: --keep applies to `fuzz save` (the permanent result archive); " \
                "this run persists no archive. Use `gori run fuzz save … --keep interesting`."
        end
        unless websocket
          if !ws_overrides.empty?
            abort "gori run fuzz: --message / --message-frame describe a WebSocket exchange, but " \
                  "#{ws_http_only ? "--ws-http-only sweeps this template as plain HTTP" : "this template declares no `Upgrade: websocket` handshake"}"
          end
          if ws_idle_ms || ws_keep_key || ws_deflate
            abort "gori run fuzz: --idle-ms / --ws-keep-key / --ws-deflate apply to a WebSocket exchange, but " \
                  "#{ws_http_only ? "--ws-http-only sweeps this template as plain HTTP" : "this template declares no `Upgrade: websocket` handshake"}"
          end
        end
        if websocket
          if race
            abort "gori run fuzz: --race is HTTP-only — a race releases the last bytes of N HTTP requests " \
                  "together, and a framed exchange has no such form. Add --ws-http-only to race the " \
                  "handshake itself"
          end
          # Only against an RFC 6455 UPGRADE handshake. An RFC 8441 extended CONNECT IS the h2
          # WebSocket, so `--http2` there is not a conflict — it is what the seed already says
          # (`transport(protocol, seed.http2, seed.http3)`). `Fuzz::Plan.build_ws_script` is the
          # backstop and draws the line in the same place, and refuses `--http3` with any
          # WebSocket script (gori has no RFC 9220 client) in its own words.
          if protocol == :h2 && !Gori::Proxy::WS.extended_connect_request?(text)
            abort "gori run fuzz: --http2 and an `Upgrade: websocket` sweep cannot combine — HTTP/2 has " \
                  "no upgrade mechanism (RFC 9113 §8.1), so a WebSocket over h2 is opened by an RFC 8441 " \
                  "extended CONNECT instead, which this template is not. Add --ws-http-only to sweep the " \
                  "handshake as an h2 request"
          end
          if record_policy != :none
            abort "gori run fuzz: #{Fuzz::HistoryRecord::WS_UNSUPPORTED}. Add --ws-http-only to sweep " \
                  "the handshake as an ordinary request, which does record"
          end
        end

        # `--record-history` retains each Result's rendered request/response bytes so they can be
        # written as flows — the retention axis both the matcher and the run config gate on.
        # JSON and JSONL both stream rows now; neither adds a second full-run Result buffer.
        matcher.keep_bodies = save_results ? :all : record_policy

        # The project any `--payload-from` reads, open only for the plan build below. After every
        # refusal above, so a run that never builds holds no handle.
        payload_specs = sources.compact_map { |src| src.as?(Fuzz::ProjectSource).try(&.spec) }
        named_project = !!(flow_id || repeater_id || project_named?(proj.name, proj.db))
        payload_store = open_payload_from_store(command, payload_specs, named_project, proj.name, proj.db)
        # …and the project a `--macro` reads its sessions from, on the same terms and released at
        # the same moment: the plan freezes the steps, so nothing reads it during the run. When a
        # `--payload-from` already opened the project, that handle serves both.
        payload_store ||= open_request_macro_store(command, request_macro, named_project, proj.name, proj.db)

        options = Fuzz::PlanOptions.new(text,
          # A `--flow` template is a CAPTURED request; --request/stdin is a draft the operator
          # authored. See `Fuzz::PlanOptions#evidence?`.
          evidence: evidence, verbatim: verbatim,
          default_target: default_target, target: target_override,
          auto_mark: auto, marks: marks, params: params, grpc_fields: grpc_fields, http2: http2, http3: http3,
          sources: sources, processors: processors, auto_encode: auto_encode,
          config: Fuzz::Config.new(mode: mode, concurrency: concurrency, rps: rate, throttle_ms: throttle,
            retries: retries, timeout: timeout, sse: sse.bound(Repeater::StreamBound::SWEEP),
            follow_redirects: follow, auto_calibrate: auto_cal,
            keep_bodies: (save_results ? :all : record_policy), keep_alive: keep_alive, max_requests: max_requests,
            stop_after_matches: stop_after_matches, keep: keep,
            update_content_length: update_cl, reframe_grpc: reframe_grpc, race_count: race,
            race_warmup: race_warmup_file.try { |f| read_input_file(f, "gori run fuzz").to_slice },
            ws_idle: ws_idle,
            ws_keep_key: ws_keep_key, ws_deflate: ws_deflate,
            tls_preset: tls_preset,
            request_macro: request_macro),
          ws_messages: ws_messages,
          matcher: matcher, verify: !insecure, sni: sni,
          overrides: cli_host_overrides(proj.name, proj.db, flow_id, repeater_id),
          project: payload_store)
        options.config.limit_backoff = backoff
        # Gate outbound traffic through the ONE seam every surface shares (Gori::Outbound):
        # the up-front check refuses an out-of-scope host unless --allow-unscoped, and the
        # sender enforces Sandbox mode + explicit exclude rules on EVERY send regardless of
        # that flag. No project (--request/stdin) is an explicit Unscoped(NoProject), not a
        # silently skipped gate.
        # Ahead of Plan.build on purpose: the builder's unresolved-env refusal fires on the very
        # template `--bind-from` was passed for, so the flag was being discarded silently. See
        # CLI::Run.preflight_bind_from.
        # BEFORE the bind-from seed and the plan: the slot decides which binding table the
        # replay fills and which one `$NAME` resolves out of, so a later activation would
        # seed one identity and send as another.
        if prepare
          begin
            write_store = open_store(resolve_read_project(proj.name, proj.db))
            prepared = Fuzz::PreparedSession.build(options,
              Gori::Outbound.interactive(Gori::Scope.load(write_store)))
            id = prepared.insert(write_store, create_name, flow_id)
            failed_abort("#{command}: Fuzzer tab was not saved") unless id > 0
            warn_fuzz_marks(prepared.plan)
            note_fuzz_unused_sets(prepared.plan)
            note_payload_from(command, prepared.plan.payload_reports)
            if format == :text
              puts "created Fuzzer ##{id}#{create_name.try { |n| " (#{CLI::Output.term_safe(n)})" }} · #{prepared.plan.total || "?"} requests · not run"
            else
              puts({id: id, name: create_name, total: prepared.plan.total}.to_json)
            end
          rescue ex : Fuzz::PlanError
            abort "#{command}: #{fuzz_plan_error(ex, text)}"
          rescue ex : Fuzz::CommandsRefused | Fuzz::ChainError
            abort "#{command}: #{ex.message}"
          ensure
            write_store.try(&.close)
            payload_store.try(&.close)
          end
          return
        end
        activate_slot(slot, "gori run fuzz")
        preflight_bind_from(bind_from, "gori run fuzz")
        outbound = optional_project_outbound(proj.name, proj.db, flow_id, allow_unscoped, repeater_id)
        plan = begin
          Fuzz::Plan.build(options, outbound)
        rescue ex : Fuzz::PlanError
          outbound.close
          payload_store.try(&.close)
          abort "gori run fuzz: #{fuzz_plan_error(ex, text)}"
          # `Gori::Error` too — `Fuzz::ChainError` and `Fuzz::WsError` are both raised by the
          # builder and both were escaping this rescue, so the gate stayed OPEN on the way out
          # (`CLI.run`'s own `rescue ex : Error` prints the message but never runs the
          # `outbound.close` this block exists for).
        rescue ex : Gori::Error
          outbound.close
          payload_store.try(&.close)
          abort "gori run fuzz: #{ex.message}"
        end
        # Everything a `--payload-from` needed is in memory now: release the project before the
        # run, which can be long.
        payload_store.try(&.close)
        note_payload_from(command, plan.payload_reports)
        note_request_macro(command, plan.request_macro_info, plan.config.request_macro)
        warn_fuzz_marks(plan)
        warn_fuzz_content_length(plan)
        warn_fuzz_unframed_body(plan)
        plan.chunked_note.try { |note| STDERR.puts "gori run fuzz: note: #{note}" }
        # A race of copies sends the request as written, so the encode, field and unused-set notes
        # describe a sweep this run is not; the race note names what it drops instead.
        copies = !race.nil? && !plan.engine.grouped?
        note_fuzz_auto_encode(plan) unless copies
        note_fuzz_grpc_fields(plan) unless copies
        note_fuzz_ws_ignored(plan)
        note_fuzz_race_ignored(race, follow, retries, copies && (!sources.empty? || mode_given), copies && auto_cal)
        note_fuzz_unused_sets(plan) unless copies
        # An h2/h3 group shares one connection, so there is no per-connection latency to even out
        # and `Sender#send_race` sends no warm-up. Say so rather than drop it silently.
        if (http2 || http3) && race && race_warmup_file
          STDERR.puts "gori run fuzz: note: --race-warmup is ignored under #{http3 ? "HTTP/3" : "HTTP/2"} " \
                      "(the whole group shares one connection)"
        end
        origin = plan.origin
        guard_outbound(outbound, origin.scheme, origin.host, plan.request_target, origin.port, "gori run fuzz")
        # THE SIZE REFUSAL, and it has to be HERE — before the two things below that put real
        # requests on the wire. It used to be the first line of `run_fuzz_stream`, i.e. after
        # `--ac`'s CALIBRATION_SAMPLES synthetic sends and after `--bind-from`'s replay: a
        # `gori run fuzz --brute 'abcdefgh:1-8' --ac` printed "refusing to send 19173960
        # requests without --force" with six requests already at the target, measured. A
        # refusal that fires after the traffic is not a refusal, and this is the gate a tester
        # working inside an agreed request budget relies on. The other two surfaces already
        # order it this way — MCP checks FUZZ_MAX_REQUESTS in `fuzz_start` before spawning the
        # job fiber that calibrates, and the TUI's confirm dialog gates `start_run`, which is
        # what hands the engine over and calibrates.
        total = fuzz_preflight(plan.engine, outbound, race, origin.scheme, origin.host, origin.port, force,
          plan.tls_preset, plan.config.max_requests)
        # One writable project handle serves optional History recording and permanent result
        # storage. Opened only after every preflight/refusal, so a run that never sends does not
        # create an empty saved-run row.
        # `long_running`: held for the whole sweep, with a result or History batch per round trip.
        # …and for a `--macro`, whose steps are recorded in History (source `macro`) and whose
        # failures are logged as events — traffic nobody typed at that moment, so it is on the record.
        write_store = (record_policy == :none && !save_results && plan.request_macro.nil?) ? nil : open_store(resolve_read_project(proj.name, proj.db), long_running: true)
        attach_request_macro_store(plan.request_macro, write_store)
        write_store.try { |s| say_over_retention(s) } unless record_policy == :none
        saved = nil.as(Fuzz::Persistence?)
        # Calibration SENDS, so it belongs inside the block that releases the read
        # connection — a raise in there would otherwise leak it. The permanent row is created
        # only after binding/calibration succeeds: neither step is part of the sweep, and a
        # refusal there must not strand a run forever in `running`.
        begin
          # Session bindings: seed the in-memory table before the sweep rather than after
          # every row of it. See CLI::Run.seed_bindings. An unseeded `$NAME` is not refused —
          # it ships literally (see `Env.unbound`).
          (fid = bind_from) && seed_bindings(fid, proj.name, proj.db, outbound, insecure, "gori run fuzz")
          if auto_cal
            say_request_line_rewrite # calibration already sends the rewritten request
            plan.engine.calibrate_baseline
          end
          if save_results && (s = write_store)
            saved = Fuzz::Persistence.new(s, Fuzz::SavedRunMeta.new(nil,
              "#{origin.scheme}://#{origin.host}:#{origin.port}", plan.engine.label, total,
              http2: http2, http3: http3, sni: sni, tls_preset: plan.tls_preset,
              websocket: plan.websocket?, surface: "cli", keep: keep.label,
              extractors: Fuzz::Extractor.to_json(extractors), match_rules: plan.engine.selective?,
              source_ref: flow_id.try { |id| "flow:#{id}" } ||
                          repeater_id.try { |id| "repeater:#{id}" }))
          end
          run_fuzz_stream(plan.engine, total, origin.scheme, origin.host, origin.port, format,
            fail_if_no_matches, plan.pool, max_requests, plan.config.reframe_grpc?,
            record_store: record_policy == :none ? nil : write_store,
            record_policy: record_policy, http2: http2, http3: http3, websocket: plan.websocket?,
            preserve_field_case: verbatim, saved: saved)
        rescue ex : IO::Error
          raise ex unless App.reader_gone?(ex)
          output_closed = true
        ensure
          outbound.close
          write_store.try(&.close)
        end
        # What the runtime answers for a reader that went away, when nothing is being kept.
        exit OUTPUT_CLOSED_EXIT if output_closed
      end

      # `--record-history` value → the retention policy symbol.
      private def self.parse_record_history(v : String) : Symbol
        case v.strip.downcase
        when "none"    then :none
        when "matched" then :matched
        when "all"     then :all
        else                abort "gori run fuzz: invalid --record-history #{v.inspect} (use none|matched|all)"
        end
      end

      # `gori run fuzz`'s wording for a plan the options can't produce. The builder reports
      # the machine-readable `reason`; the sentence (and the flags it names) is ours.
      # `template` is the seeded text, needed only to tell the two NoPositions cases apart.
      # MCP's `no_target_message` in CLI words: the Host header is quoted with BOTH schemes,
      # since a header carries none and a guessed https:// misleads on a plain-http origin.
      def self.fuzz_no_target_message(template : String?) : String
        plain = "--target is required for --request/stdin"
        host = template.try { |t| Fuzz::Template.host_header(t) }
        return plain unless host
        "#{plain} — the request's Host header names #{host} but no scheme: " \
        "pass --target http://#{host} or --target https://#{host}"
      end

      private def self.fuzz_plan_error(ex : Fuzz::PlanError, template : String? = nil) : String
        case ex.reason
        in Fuzz::PlanError::Reason::NoPositions
          # Every `§` present is LITERAL: an escaped `§§`, which is what the `--flow` seed
          # makes of a capture's own `§`, or an unpaired one the operator typed. `Template
          # .auto_mark` is a documented no-op once ANY `§` is in the text, so naming `--auto`
          # here would send the operator round the same loop — and on a `--flow --auto` run it
          # would deny that `--auto` had been passed at all, about a request that visibly has
          # a query string and a body full of values. `--mark` still names a position.
          if names = ex.missing_params
            "no positions — no query, cookie or body parameter is named #{names.map(&.inspect).join(", ")} " \
            "(--param marks a parameter's value; --mark TOKEN marks literal text)"
          elsif (t = template) && Fuzz::Template.marker_bytes_in?(t.to_slice)
            "no positions — every § in this template is literal (a --flow capture's § is " \
            "escaped to §§ so the site's own text is not swept), and --auto adds nothing " \
            "while any § is present; name a position with --mark TOKEN"
          else
            if missing = ex.detail
              "no positions — no --mark token occurs in the request (#{missing})"
            else
              "no positions — add §…§ markers, --auto, --param NAME, or --mark TOKEN (or repeat the request as it is: --null=N alone)"
            end
          end
        in Fuzz::PlanError::Reason::NoTarget
          fuzz_no_target_message(template)
        in Fuzz::PlanError::Reason::BadTarget
          ex.message.to_s # names the host it could not parse, or the scheme it refused
        in Fuzz::PlanError::Reason::NoPayloads
          if empty = ex.detail
            "nothing to send: #{empty}"
          else
            "no payloads — add -w/--preset/--payloads/--numbers/--null/--brute/--payload-from"
          end
        in Fuzz::PlanError::Reason::UnresolvedEnv
          env_unresolved_error(ex.detail)
        in Fuzz::PlanError::Reason::BadRaceCount
          if needed = ex.detail
            "--race exceeds --max-requests: #{ex.message} — raise --max-requests to #{needed} or lower --race"
          else
            "--race needs at least 2 connections (a race of 1 is just a send)"
          end
        in Fuzz::PlanError::Reason::TlsPreset
          ex.message || "unknown --tls-preset"
        end
      end

      # A short/common --mark TOKEN (e.g. "A") can match many spots including request
      # headers, silently exploding the position count. Say so rather than let the run
      # quietly become 40× bigger than intended.
      private def self.warn_fuzz_marks(plan : Fuzz::Plan) : Nil
        plan.missing_marks.each do |tok|
          STDERR.puts "gori run fuzz: note: --mark #{tok.inspect} is not in the request, so it added no position"
        end
        framing = plan.mark_framing_hits
        plan.mark_matches.each do |(tok, occ)|
          if where = framing[tok]?
            STDERR.puts "gori run fuzz: note: --mark #{tok.inspect} occurs #{occ == 1 ? "once" : "#{occ} times"}, " \
                        "including #{where.join(" and ")} — to sweep one parameter's value, use --param NAME"
          elsif occ > 1
            STDERR.puts "gori run fuzz: note: --mark #{tok.inspect} occurs #{occ} times (including any in headers)"
          end
        end
        # …and the other end of the same count: the token occurs, but only inside — or flush
        # against — `§…§` that `--auto` or an earlier `--mark` had already made, so it added NO
        # position of its own. Nothing else says so: the note above only fires above 1, and the
        # NoPositions refusal cannot fire while those earlier positions exist. See
        # `Fuzz::Plan#shadowed_marks`.
        plan.shadowed_marks.each do |tok|
          STDERR.puts "gori run fuzz: note: --mark #{tok.inspect} added no position — every occurrence is inside " \
                      "a §…§ that was already there (--auto, or an earlier --mark), or flush against one " \
                      "(a second pair there would merge with it); those positions are still swept"
        end
      end

      # The template declares a Content-Length that disagrees with its own body BEFORE any
      # payload is substituted — so the auto-resync is about to rewrite framing the operator
      # authored deliberately, on every variation, and the sweep would report a clean
      # CL-desync run that never put a CL desync on the wire. Once, up front, naming the flag.
      private def self.warn_fuzz_content_length(plan : Fuzz::Plan) : Nil
        return unless plan.rewrites_content_length?
        STDERR.puts "gori run fuzz: note: the template's Content-Length disagrees with its own body " \
                    "and is being recomputed on every request — pass --no-update-content-length to send it as written"
      end

      # The template has a body that NOTHING frames, and the Content-Length knob left it that way.
      # An HTTP/1.1 origin reads such a request as having a zero-length body (a request body has
      # no close-delimited form), so every payload spliced into it would be scored against a
      # request the origin never read a body from. The remedy is the OPPOSITE direction to
      # `warn_fuzz_content_length`'s — drop the flag rather than pass it — so this gets its own
      # sentence rather than reusing that one.
      private def self.warn_fuzz_unframed_body(plan : Fuzz::Plan) : Nil
        return unless plan.unframed_body?
        STDERR.puts "gori run fuzz: warning: the template has a body but declares neither " \
                    "Content-Length nor chunked Transfer-Encoding, and --verbatim / " \
                    "--no-update-content-length leaves it that way — an HTTP/1.1 origin reads that " \
                    "as a zero-length body, so the payloads go out unread. Drop the flag to have " \
                    "gori frame it, or declare the header in the template"
      end

      # The run percent-encodes for its query / form positions. Said once, up front, naming
      # the flag that turns it off — the payloads printed on every row are the RAW ones, so
      # without this line a `<script>` row and a `%3Cscript%3E` wire look like a contradiction.
      #
      # The `%25` clause is the half that costs a finding if it goes unsaid: a payload that is
      # ITSELF a percent-escape gets encoded like any other byte, and where the probe's TARGET is
      # the origin's own decoder that is not a shifted test, it is no test. `%00` (bad-strings,
      # the null-byte truncation probe) goes out as `%2500` and arrives as the three characters
      # `%00`, never a NUL; `..%c0%af..` (traversal, the overlong-UTF-8 `/`) arrives as text no
      # normalizer folds. The `%2e%2e%2f` family only SHIFTS — single-decode becomes
      # double-decode, still a real bypass — but not the one that was asked for.
      #
      # ONE line, not two: this fires on every `--auto` run, and a second line the run cannot
      # know is relevant (the payload sets stream lazily — there is nothing to scan for a `%`
      # here) is the noise an operator learns to scroll past. Deliberately not fixed by sniffing
      # for `%` either: a wordlist holding `100%` or `50%off` would then silently skip the
      # encoding it needs.
      private def self.note_fuzz_auto_encode(plan : Fuzz::Plan) : Nil
        n = plan.auto_encode.positions.size
        return if n == 0
        kept = plan.auto_encode.verbatim_count
        STDERR.puts "gori run fuzz: note: URL-encoding payloads for #{n} query/form " \
                    "position#{n == 1 ? "" : "s"} — pass --no-encode to send them raw " \
                    "(that includes an already-encoded payload: %00 → %2500, so the %00 / " \
                    "%c0%af / %2e%2e%2f probes aimed at the origin's own decoder arrive as text)" \
                    "#{kept > 0 ? "; the preset's #{kept} already-encoded line#{kept == 1 ? "" : "s"} go out as written" : ""}"
      end

      # WHICH schema-known gRPC fields this run sweeps, and through which rpc. Once, up front,
      # for the reason `Plan#rewrites_content_length?` is said once up front: the operator typed
      # a NAME and gori resolved it to a declaration in a `.proto` they may not have written, so
      # the binding it picked has to be visible before ten thousand requests go out under it.
      private def self.note_fuzz_grpc_fields(plan : Fuzz::Plan) : Nil
        g = plan.grpc_fields || return
        named = g.fields.map(&.label).join(" · ")
        STDERR.puts "gori run fuzz: note: gRPC field position#{g.fields.size == 1 ? "" : "s"} " \
                    "#{CLI::Output.term_line("#{named} — through #{g.method_path} → #{g.message_type}")}. Every other byte of " \
                    "the message is copied from the capture and the 5-byte length prefix follows " \
                    "the message it now describes#{g.encoding.try { |e| " (the compressed seed is inflated, and each changed message re-compressed as #{CLI::Output.term_line(e)})" }}"
        # …and the OTHER length declaration, when the operator turned its resync off. A
        # re-encoded message is a different size, so `--verbatim` here means every request in
        # the sweep declares the CAPTURE's body length and is rejected at the HTTP framing layer
        # before the gRPC layer is reached — which is exactly the argument this feature makes
        # for rebuilding the 5-byte prefix, pointed at the header instead. Said rather than
        # refused: `--verbatim` means "send it as written" and a CL desync is a real test, so
        # combining the two is the operator's call to make knowingly.
        return if plan.config.update_content_length?
        STDERR.puts "gori run fuzz: note: Content-Length stays at the capture's value " \
                    "(--verbatim / --no-update-content-length) while a field position changes the " \
                    "message's size — every request will declare the wrong body length. Drop the " \
                    "flag unless the desync is the test"
      end

      # Payload sets this run was handed and will never draw from — the silent half of
      # `Generator`'s set contract (see `Plan#unused_payload_sets`). Named with the mode that
      # decided it and the remedy, because the two ways to get here want opposite fixes: too
      # many sets for Sniper/BatteringRam wants `--mode pitchfork`, while too many sets for the
      # per-position modes wants another marked position.
      private def self.note_fuzz_unused_sets(plan : Fuzz::Plan) : Nil
        if note = plan.reused_set_note
          STDERR.puts "gori run fuzz: note: #{note}"
        end
        n = plan.unused_payload_sets
        return if n.zero?
        remedy =
          if plan.config.mode.per_position?
            "#{plan.config.mode.label} draws set k for position k and this run marks " \
            "#{plan.position_count} — mark another position, or drop the extra set"
          else
            "#{plan.config.mode.label} uses ONE shared payload set — pass --mode pitchfork " \
            "(lockstep) or --mode clusterbomb (every combination) to use them all"
          end
        STDERR.puts "gori run fuzz: note: #{n} payload set#{n == 1 ? "" : "s"} " \
                    "will not be used: #{remedy}"
      end

      # Knobs this run cannot honour because it is a WebSocket sweep. Said ONCE, up front, with
      # each flag under the name this command spells it — `Plan#ws_ignored_knobs` hands over
      # symbols precisely so the CLI and MCP can each use their own.
      #
      # A note and not a refusal: none of the three is WRONG, each is simply inert here (see
      # `Plan#ws_ignored_knobs`). Refusing a run over an inert flag is hostile; saying nothing
      # is how an operator comes to believe a sweep followed redirects it never followed.
      # The same kind of note for a race: a group is released once, whole, so there is no hop to
      # follow and no per-request retry (`Engine#run_race` sends each member exactly once).
      private def self.note_fuzz_race_ignored(race : Int32?, follow : Bool, retries : Int32,
                                              payloads : Bool = false, auto_cal : Bool = false) : Nil
        return unless race
        named = [] of String
        named << "payload sets and --mode (no §…§ position is marked, so each copy is the request as written)" if payloads
        named << "--ac (there is no sweep to calibrate)" if auto_cal
        named << "--follow-redirects (each 3xx is the result)" if follow
        named << "--retries (a group is released once; a failed request is not re-sent)" if retries > 0
        return if named.empty?
        STDERR.puts "gori run fuzz: note: ignored on a --race run — #{named.join("; ")}"
      end

      private def self.note_fuzz_ws_ignored(plan : Fuzz::Plan) : Nil
        return if plan.ws_ignored_knobs.empty?
        named = plan.ws_ignored_knobs.map do |k|
          case k
          when :follow_redirects then "--follow-redirects (a WebSocket session ends in a 101 or an error — there is no 3xx to follow)"
          when :timeout          then "--timeout (the WebSocket path paces itself with --idle-ms)"
          when :auto_calibrate   then "--ac (a calibration sample is a FULL session, so it would perform the script's side effects before the sweep)"
          else                        k.to_s
          end
        end
        STDERR.puts "gori run fuzz: note: ignored on a WebSocket sweep — #{named.join("; ")}"
      end

      # {template text, default target (nil for file/stdin), http2, is-evidence, sni} from the
      # chosen source. `is-evidence` is PROVENANCE, not a knob: only the `--flow` branch, and
      # `--repeater` on a session still holding its flow seed's bytes, hand back captured bytes,
      # and only they may therefore skip the draft-time passes (see `Fuzz::PlanOptions#evidence?`).
      # `sni` is the SOURCE's stored SNI (a repeater session's, or a flow's when it differs from
      # the host: `FlowRequest.seed_sni`) and is a DEFAULT —
      # an explicit `--sni` still wins.
      private def self.fuzz_source(flow_id : Int64?, repeater_id : Int64?, request_file : String?,
                                   project_name : String?, db_path : String?, format : Symbol = :text,
                                   stdin_read : Bool = false) : FuzzSeed
        if file = request_file
          FuzzSeed.new(read_input_file(file, "gori run fuzz"), nil, false, false, nil)
        elsif rid = repeater_id
          fuzz_source_repeater(rid, project_name, db_path, format)
        elsif id = flow_id
          detail = with_store(resolve_read_project(project_name, db_path), read_only: true) do |store|
            store.get_flow(id)
          end
          not_found_abort("gori run fuzz", "no flow ##{id}", format) unless detail
          built = Repeater::FlowRequest.build(detail)
          # The sweep runs against a request line gori changed, so say so — see
          # `warn_request_line_rewrite`. No flag here: unlike the repeater there is no
          # single request to keep verbatim, and a fuzz template that dials one origin
          # while its line names another needs its own design, not a boolean.
          warn_request_line_rewrite(built, "gori run fuzz",
            "replay it with `gori run repeater #{id} --keep-request-line` to keep it")
          # Two things the DRAFT branches above must not get, and this one must — see
          # `FuzzerView#load`, which is the same seam on the TUI's ⇧I road:
          #
          #   * every `§` is escaped to the `§§` literal `Fuzz::Template.parse` already
          #     defines. `§…§` is this template's injection-position syntax, but `§` is also
          #     U+00A7 — ordinary text a German or legal body carries constantly — so a
          #     captured `"mk":"§SEED§"` used to arrive as a live position nobody marked, and
          #     the sweep replaced the site's own text with every payload in the set with no
          #     `--auto` and no `--mark` passed. Escaping keeps the bytes: `render` puts the
          #     single `§` back on the wire and the Content-Length still agrees.
          #   * no `.scrub`. A capture is EVIDENCE and may legitimately not be valid UTF-8 (a
          #     protobuf/gRPC frame, a gzip'd POST, a latin-1 field). Scrubbing rewrote each
          #     such byte to the three bytes of U+FFFD before the sweep ran, and `Plan.build`
          #     then resynced Content-Length to the corruption — measured, `ff fe 01 02` went
          #     out as `ef bf bd ef bf bd 01 02`. `Template.parse`/`render` are byte-oriented,
          #     so nothing downstream needed the scrub in the first place.
          # A captured WebSocket flow seeds its outbound frames too, so `--flow N` on a socket
          # sweeps the exchange rather than re-issuing the handshake. `WsEngine.replayable?` and
          # not `detail.websocket?`: the predicate has to be "is this a handshake gori can
          # re-open" (both transports since #733) and not "did this flow open a socket", which is
          # also true of a non-WebSocket 101 whose transcript holds only gori's own notice.
          hs = String.new(Fuzz::Template.escape_literal_markers(built.bytes))
          ws = Repeater::WsEngine.replayable?(hs) ? fuzz_ws_seed_flow(id, project_name, db_path) : nil
          FuzzSeed.new(hs, built.target, built.http2, true, Repeater::FlowRequest.seed_sni(detail), ws,
            http3: built.http3)
        elsif !stdin_read && !STDIN.tty? # not once `-w -` drained it: that read as an empty template
          FuzzSeed.new(read_stdin_fallback(STDIN, "gori run fuzz", "request"), nil, false, false, nil)
        else
          abort "gori run fuzz: no source — give a <flow-id>, --flow/--repeater/--request, or pipe a request on stdin"
        end
      end

      # Seed the template from a saved repeater session (#749).
      #
      # A WebSocket session used to be refused here ("the Fuzzer sweeps HTTP requests, not a
      # framed WebSocket exchange"), which was the asymmetry this path existed on the wrong side
      # of: `gori run repeater send N` replays the exchange and `gori run fuzz --repeater N`
      # would not sweep it. It now seeds the handshake AND the session's outbound frames, and
      # the frames are where the positions go.
      private def self.fuzz_source_repeater(id : Int64, project_name : String?,
                                            db_path : String?, format : Symbol) : FuzzSeed
        rec, ws_rows, evidence = with_store(resolve_read_project(project_name, db_path), read_only: true) do |store|
          r = store.get_repeater(id)
          # Fetched while the store is open, and only for a session that IS one — the same
          # read `cmd_repeater_send_ws` makes one command over.
          rows = r && Repeater::WsEngine.replayable?(String.new(r.request)) ? store.ws_messages_for_repeater(id) : nil
          {r, rows, r ? Repeater::DraftMarkers.evidence?(store, r) : false}
        end
        not_found_abort("gori run fuzz", "no repeater session ##{id}", format) unless rec
        # `evidence` per FRAME mirrors `cmd_repeater_send_ws`: a session SEEDED from a captured
        # flow holds the client's recorded frames (evidence), while one built from
        # `--request-raw` or MCP `ws_out_messages` holds the operator's draft (not).
        seeded = rec.captured?
        ws = ws_rows.try { |stored| fuzz_ws_seed_rows(stored, seeded, captured: false) }
        # Markers are escaped, exactly as the `--flow` seed does: `§` is U+00A7 ordinary text a
        # stored request may carry, and the fuzz POSITIONS are what `--auto`/`--mark` define
        # here — an un-escaped `§` in the session would become a live position nobody marked.
        # Evidence only while the session still holds its flow seed's bytes untouched
        # (`Repeater::DraftMarkers.evidence?`, #1670): an authored or edited session is the
        # operator's draft, and its `$NAME` bindings are meant to expand, the same as `repeater send`.
        # `rec.sni` rides along: a session pinned to a specific SNI (vhost routing, a cert-pinned
        # origin) must be swept against THAT name, or `fuzz --repeater N` reaches a different
        # vhost — or fails the handshake — where `repeater send N` succeeds.
        # …and `rec.tls_preset` for the same reason `rec.sni` does, one layer up: an origin
        # that answers a bare OpenSSL hello with a challenge is exactly why the tab carries a
        # preset, and a sweep that drops it measures the challenge, not the endpoint.
        FuzzSeed.new(String.new(Fuzz::Template.escape_literal_markers(rec.request)),
          rec.target, rec.http2?, evidence, rec.sni, ws, rec.tls_preset, rec.http3?)
      end

      # A captured flow's outbound frames, as a fuzz seed. `evidence: true` throughout — every
      # row here was recorded by the WS relay, not typed by anyone.
      private def self.fuzz_ws_seed_flow(id : Int64, project_name : String?,
                                         db_path : String?) : Array(Fuzz::WsMessageSource)
        rows = with_store(resolve_read_project(project_name, db_path), read_only: true) do |store|
          store.ws_messages(id)
        end
        fuzz_ws_seed_rows(rows, true)
      end

      # Stored WebSocket rows → fuzz frame sources.
      #
      # Through `Run.ws_seed_rows`, the shared filter every seed reader goes through: it keeps
      # the `out` direction and drops gori's own `[gori]` advisory rows, which are diagnostics
      # gori wrote ABOUT the socket and not frames the client sent — replaying one would put a
      # 242-byte sentence on the wire as a TEXT message. The drop is announced for the reason
      # that helper's own comment gives: a seed silently holding fewer frames than the capture
      # is the same class of problem as one holding an extra.
      #
      # Every payload goes through `Template.escape_literal_markers`, exactly as the handshake
      # does one method up and for exactly the same reason: `§` is U+00A7, ordinary text a
      # captured frame carries for reasons that have nothing to do with gori, and an unescaped
      # `§…§` pair in a JSON frame would become a live position nobody marked — the sweep would
      # then replace the app's own text with every payload in the set. `--message` /
      # `--message-frame` text is a DRAFT and is deliberately not escaped: the operator typed
      # that `§` and means it.
      private def self.fuzz_ws_seed_rows(rows : Array(Store::WsMessage),
                                         evidence : Bool, *, captured : Bool = true) : Array(Fuzz::WsMessageSource)
        kept, dropped = Run.ws_seed_rows(rows)
        STDERR.puts "gori run fuzz: #{Run.ws_notice_dropped_note(dropped)}" if dropped > 0
        kept.map do |m|
          # Only raw flow captures need fresh nonces/lengths. Saved Repeater shapes already
          # passed that step and may carry explicit overrides, even on a flow-seeded session.
          Fuzz::WsMessageSource.new(m.opcode,
            String.new(Fuzz::Template.escape_literal_markers(m.payload)),
            Run.seed_shape(m.shape, captured: captured), evidence)
        end
      end

      # `-w -`: the list piped on stdin, as `import --har -` and `wordlist save --from -` read it.
      # Read here, once; a second `-w -` would find stdin already drained.
      private def self.stdin_wordlist(seen : Bool, io : IO = STDIN) : Fuzz::PayloadSource
        abort "gori run fuzz: -w - is given twice — stdin can be read once" if seen
        text = read_stdin_text(io, "gori run fuzz", "wordlist", stdin_pipe_hint("gori run fuzz", flag: "-w -"))
        lines = text.lines
        abort "gori run fuzz: stdin gave no payloads for -w -" if lines.empty?
        Fuzz::InlineList.new(lines)
      end

      # `--message-frame`. The grammar is shared with `gori run repeater send` and MCP
      # (`Repeater::WsFrameSpec`) so a script authors the same frame whichever surface it drives;
      # only the abort's idiom is this command's.
      private def self.fuzz_message_frame(spec : String) : Fuzz::WsMessageSource
        msg, err, kind = Repeater::WsFrameSpec.parse_kind(spec)
        abort "gori run fuzz --message-frame: #{err || "could not parse the frame"}" unless msg
        # PROVENANCE again, one grammar deeper. `text=` is text the operator TYPED, so a `§` in
        # it is a position they meant and it goes through untouched — the same rule `--message`
        # follows. `hex=` / `b64=` are RAW BYTES they supplied, where nobody typed a `§`: the
        # byte pair `C2 A7` occurring twice inside a protobuf or a compressed blob would
        # otherwise open a live fuzz position and the sweep would overwrite the operator's own
        # bytes, which is the byte-exactness invariant this codebase treats as P0. Escaping
        # keeps them: `render` puts the single `§` back on the wire.
        payload = String.new(msg.payload)
        payload = String.new(Fuzz::Template.escape_literal_markers(msg.payload)) unless kind == "text"
        Fuzz::WsMessageSource.new(msg.opcode, payload, msg.shape, false)
      end

      # How often a streaming fuzz flushes its block-buffered rows to a pipe (`run_fuzz_stream`).
      private STREAM_FLUSH = 100.milliseconds

      # `total` is the candidate count `fuzz_preflight` already resolved and gated — the caller
      # runs that preflight BEFORE anything sends (see cmd_fuzz), so this method never decides
      # whether the run may proceed; it only streams it.
      private def self.run_fuzz_stream(engine : Fuzz::Engine, total : Int64?, scheme : String, host : String,
                                       port : Int32, format : Symbol,
                                       fail_if_no_matches : Bool, pool : Fuzz::Pool? = nil,
                                       max_requests : Int64? = nil,
                                       reframe_grpc : Bool = false,
                                       record_store : Store? = nil, record_policy : Symbol = :none,
                                       http2 : Bool = false, http3 : Bool = false, websocket : Bool = false,
                                       preserve_field_case : Bool = false,
                                       saved : Fuzz::Persistence? = nil) : Nil
        reader = FuzzReader.new(engine)
        matched = 0
        errored = 0
        recorded = 0
        record_truncated = false
        record_failed = false
        # Rows printed. Kept apart from `matched + errored` because a row can now be shown for
        # a THIRD reason — it was re-sent — and folding that into `errored` would both
        # over-report the error count and flip the exit code of a clean run.
        shown = 0
        had_error = false
        saved_terminal = false
        # The terminal status handed to `saved.finish`, for the `fuzz save` trailer (#1682).
        save_status = "running"
        # Set when the run's own `stop_on` ended it: the run reached its goal, so it exits 0
        # even under --fail-if-no-matches (a `--stop-on 'regex:admin'` need not have "matched").
        condition_met = false
        last_progress = nil.as(Fuzz::Progress?)
        # The array writer opens before the engine starts and closes from ensure. Rows are emitted
        # one at a time (no Result buffer), while interrupt/setup exceptions still leave `[]` or
        # a valid partial array on stdout.
        # Under `fuzz save` the array sits in an envelope that also carries the run id, the shape
        # `retest --json` returns its `run_id` in.
        json_stream = format == :json ? CLI::Output::FuzzArrayStream.new(STDOUT, prefix: saved ? %({"results":) : "") : nil
        self.answered = true if json_stream # written past `Run.puts`: a raise mid-run adds no second document
        fold = format == :text ? FuzzErrorFold.new(STDOUT) : nil
        # A run with nothing judging its responses ends with its rarest shapes (#1351's
        # aggregator, fed every result), so what stands out is on screen without `fuzz save`.
        copies = !engine.race_count.nil? && !engine.grouped?
        shapes = format == :text && !copies && !engine.selective? ? Fuzz::Clusters.new : nil
        # Prints a row and counts it. A recorded row comes through here once its chunk of the
        # History batch committed, so the row can carry its flow id.
        emit = ->(r : Fuzz::Result, fid : Int64?) do
          reader.tell do
            if emit_fuzz_result(r, format, json_stream, fid, fold)
              shown += 1
              matched += 1 if r.matched?
              errored += 1 if r.error && !r.matched?
            end
          end
          nil
        end
        # The failure is REPORTED, once. A silent `rescue nil` here would print "recorded 0
        # flows" at the end of a run whose every write hit a locked or read-only DB, and an
        # operator who asked for evidence would get neither the evidence nor a reason.
        record_batch = record_store.try do |rs|
          Fuzz::HistoryRecord::Batch(Fuzz::Result).new(rs, ->(ex : Exception) do
            unless record_failed
              record_failed = true
              reader.tell do
                STDOUT.flush
                STDERR.puts "gori run fuzz: could not record to History: #{ex.message} (further record errors suppressed)"
              end
            end
            nil
          end)
        end
        flush_records = -> do
          if batch = record_batch
            batch.flush do |r, fid|
              recorded += 1 if fid
              emit.call(r, fid)
            end
          end
          nil
        end
        # A run that is being kept ends in order when its reader goes away (`fuzz save | head`):
        # by default the runtime exits inside the write, past every ensure, and the saved run
        # stayed `running` without its last rows.
        App.quiet_broken_stdio if saved || record_store
        # Set below, once `interrupted` is there for it to ask.
        last_words = nil.as(Proc(Nil)?)
        # The flush right after the stop: a second Ctrl-C `exit`s past every ensure below, and
        # the answered rows still in the batch were then neither recorded nor printed. Safe
        # beside the loop's own flush, which takes the batch's arrays before it commits.
        interrupted = Run.install_interrupt_trap("fuzz-interrupt",
          "interrupted — stopping and emitting what completed…", -> { last_words.try(&.call); nil }) do
          engine.stop
          flush_records.call
        end
        # What the run owes however it ends, by an ensure or by the second Ctrl-C. A broken
        # stdout pipe must not strand a durable row in `running`: finalize the persistence first,
        # and close the JSON document in the nested ensure so it still closes when the finish
        # raises. That order also lets a `fuzz save` envelope carry the status the finish
        # recorded. Before both, nothing buffered for History is lost on a stop, an interrupt or
        # a raise: the last chunk commits and its rows print.
        finalize = -> do
          begin
            begin
              flush_records.call
            ensure
              unless saved_terminal
                saved_terminal = true
                p = last_progress
                save_status = interrupted.call || reader.gone ? "stopped" : "error"
                saved.try(&.finish(p.try(&.sent) || 0_i64, p.try(&.matched) || 0_i64,
                  p.try(&.errors) || (had_error ? 1_i64 : 0_i64), save_status))
              end
              # A finish another fiber is still waiting for has to land too.
              saved.try(&.close)
            end
          ensure
            reader.tell do
              json_stream.try(&.close(saved.try { |s| ",#{fuzz_save_trailer(s, save_status, last_progress).lchop('{')}" } || ""))
            end
          end
          nil
        end
        last_words = -> do
          saved.try(&.hurry) # the second Ctrl-C wants out, whoever holds the database
          record_store.try(&.hurry)
          finalize.call
        end
        # When the next event is not queued yet: the batch commits once due (it would otherwise
        # wait for the next event to be checked), and the rows printed so far leave the buffer.
        idle = -> do
          wait = record_batch.try(&.idle { flush_records.call })
          reader.tell { STDOUT.flush }
          wait
        end
        # Block-buffered while the rows stream (see `Output.bulk`): a fast sweep into a pipe paid
        # one `write(2)` per row. A reader following the pipe still gets them whenever the loop
        # waits (`idle`) and every `STREAM_FLUSH` of a stream that never does, and every STDERR
        # line below is preceded by a flush so it cannot overtake the rows printed before it.
        flushed_at = Time.instant
        CLI::Output.bulk do
          say_request_line_rewrite # the run is about to send it — see `warn_request_line_rewrite`
          engine.run(idle) do |ev|
            case ev
            when Fuzz::ProgressEvent
              last_progress = ev.progress
              reader.tell { fuzz_progress(ev, total) }
            when Fuzz::ResultEvent
              r = ev.result
              saved.try(&.append(r))
              shapes.try(&.add(r))
              # Record BEFORE the emit gate: a recorded flow is evidence whether or not this row
              # is printed (a matched-only listing still records `all`). Bounded by MAX so an
              # `all` sweep of a huge set cannot grow the DB without end — the drop is announced.
              pair = nil.as({Store::CapturedRequest, Store::CapturedResponse?}?)
              if (batch = record_batch) && Fuzz::HistoryRecord.records?(record_policy, r, websocket)
                if recorded + batch.size >= Fuzz::HistoryRecord::MAX
                  record_truncated = true
                else
                  pair = record_pair(r, scheme, host, port, http2, http3, websocket, preserve_field_case, batch)
                end
              end
              if pair && (batch = record_batch)
                batch.add(pair, r)
              elsif (batch = record_batch) && batch.size > 0
                batch.add_unrecorded(r) # behind the queued rows, so the stream keeps arrival order
              else
                emit.call(r, nil)
              end
              flush_records.call if record_batch.try(&.due?)
            when Fuzz::DoneEvent
              flush_records.call
              reader.tell do
                fold.try(&.flush)
                STDOUT.flush
              end
              last_progress = ev.progress
              saved_terminal = true
              condition_met = !ev.stop_reason.nil?
              save_status = Fuzz.terminal_status(ev.progress, ev.stopped, max_requests, had_error, ev.stop_reason)
              saved.try(&.finish(ev.progress.sent, ev.progress.matched, ev.progress.errors,
                save_status, stop_idx: ev.stop_index))
              reader.tell do
                fuzz_done(ev, shown, pool, max_requests, copies, engine.matcher_constrained?, reframe_grpc,
                  judged: engine.selective?)
                shapes.try { |c| note_fuzz_shapes(c, ev.progress) }
              end
            when Fuzz::ErrorEvent
              # The engine follows setup errors with Done. Defer the terminal write to that
              # event so `error` cannot be immediately overwritten by `done`.
              had_error = true
              reader.tell do
                STDOUT.flush
                STDERR.puts "fuzz error: #{CLI::Output.term_line(ev.message)}"
              end
            end
            now = Time.instant
            if now - flushed_at >= STREAM_FLUSH
              reader.tell { STDOUT.flush }
              flushed_at = now
            end
          end
        rescue ex : IO::Error
          reader.lost(ex) # said outside the loop
        ensure
          finalize.call
        end
        if gone = reader.gone
          Run.report_interrupted(shown, "row", "emitted") if interrupted.call # the terminal's HUP
          raise gone
        end
        if persist = saved
          if persist.failed?
            STDERR.puts "gori run fuzz save: NOT saved: #{persist.error}"
          else
            kept = persist.keep.interesting? && (p = last_progress) && p.sent > persist.written ? " (kept #{persist.written} of #{p.sent}, keep: interesting)" : ""
            STDERR.puts "saved fuzz run ##{persist.run_id} · #{Gori.plural(persist.written, "result")}#{kept}"
          end
          puts fuzz_save_trailer(persist, save_status, last_progress) if format == :jsonl
        end
        # STDERR so STDOUT stays the result rows/JSON alone. `get_flow <id>` (History) reads the
        # recorded flows; `record_history: matched` pairs the flow set with the shown rows.
        if record_store
          note = "recorded #{Gori.plural(recorded, "flow")} to History (--record-history #{record_policy})"
          note += " — capped at #{Fuzz::HistoryRecord::MAX}, later sends not recorded" if record_truncated
          STDERR.puts note
        end
        # LAST, after every count the summary prints: `--slot NAME` whose overlay resolved to
        # nothing means every request in the sweep carried `$SESSION` itself instead of a
        # session, so the whole run tested the endpoint UNAUTHENTICATED while announcing
        # "slot: sending as NAME". A 401 wall then reads as a guarded endpoint and a 200 wall
        # as a bypass; neither is what the run measured. Silent when the slot resolved —
        # `seed_bindings` drops the seed replay's own pre-bind record. See
        # `Run.unbound_overlay_note`.
        report_unbound_slot_overlay("gori run fuzz")
        report_unresolved_bind("gori run fuzz", engine.unresolved_bind)
        # Before the exit rules below, which would otherwise report a cut-short run as a plain
        # "no matches". See `Run.report_interrupted`.
        Run.report_interrupted(shown, "row", "emitted") if interrupted.call
        exit 1 if had_error || saved.try(&.failed?)
        fuzz_exit_code(matched, errored, last_progress.try(&.sent), condition_met, fail_if_no_matches).try { |c| exit c }
      end

      # The last two exit rules, in the order that keeps them apart.
      #
      # A run where NOTHING matched and every send errored (target down, scope-blocked, TLS
      # failure) is a failure, not a clean "no matches" — so a scripted caller can tell the two
      # apart, with or without --fail-if-no-matches: checked FIRST, or the flag turned a dead
      # target into exit 3. The errored rows are shown too, matching the TUI which renders every
      # result. (#410)
      #
      # `--stop-on` / `--stop-after-matches` that fired is the run reaching its GOAL, so it exits
      # 0 even with no matcher hit — a `--stop-on 'regex:admin'` need not "match".
      def self.fuzz_exit_code(matched : Int32, errored : Int32, sent : Int64?, condition_met : Bool,
                              fail_if_no_matches : Bool) : Int32?
        return 1 if fuzz_every_send_errored?(matched, errored, sent, condition_met)
        3 if fail_if_no_matches && matched == 0 && !condition_met
      end

      # EVERY send: the test was once `errored > 0`, so one reset connection in a 500-payload
      # sweep of clean 404s exited 1 and a scripted `gori run fuzz … || die` failed a healthy
      # run. `errored` counts the rows with an error and no match; with `matched == 0` that is
      # every error row, so "every send errored" is `errored >= sent` (the Done progress is the
      # run's own count of completed payloads).
      #
      # A met `--stop-on` is exempt, as it is from `exit 3`: a timed-out send meets `time:>=N`
      # (the stop matcher's `match_time` makes it eligible) while the run's own matcher leaves
      # that row an unmatched error, so `--stop-on 'time:>=5000' --timeout 5 -c 1` whose first
      # payload hangs is sent=1, errored=1, matched=0 — the blind injection it was looking for,
      # not a dead target.
      def self.fuzz_every_send_errored?(matched : Int32, errored : Int32, sent : Int64?,
                                        condition_met : Bool) : Bool
        Fuzz.all_failed?(sent, errored.to_i64, matched.to_i64, condition_met)
      end

      # Resolve + announce the request count; gate huge/unknown runs behind --force.
      # `outbound` is held only so both aborts below can release it first — the rule
      # `guard_outbound` and the bad-scheme abort one screen up already follow, and one this
      # method did not when the gate moved out of `run_fuzz_stream` and above the `begin …
      # ensure outbound.close` block that used to cover it. A refused run would otherwise exit
      # with the project store connection open and its `-wal`/`-shm` uncheckpointed.
      private def self.fuzz_preflight(engine : Fuzz::Engine, outbound : Gori::Outbound,
                                      race : Int32?, scheme : String, host : String,
                                      port : Int32, force : Bool,
                                      tls_preset : String? = nil, max_requests : Int64? = nil) : Int64?
        total = begin
          engine.total
        rescue ex
          outbound.close
          abort "gori run fuzz: #{ex.message}"
        end
        # Show the CLAMPED group size the engine will actually run (`engine.race_count`), not the
        # raw `--race` the operator typed: a `--race=500` is clamped to MAX_RACE_SIZE, and the
        # request `total` already reflects that — so the label has to agree or the two disagree.
        size = engine.race_count
        if race && (eff = size) && eff < race
          STDERR.puts "gori run fuzz: note: --race #{race} clamped to #{eff} " \
                      "(max #{Fuzz::Engine::MAX_RACE_SIZE} connections)"
        end
        groups = total && size && engine.grouped? ? " · #{Gori.plural(-(-total // size), "group")}" : ""
        # The fingerprint rides the RUN's own banner line, so a result set read later — or
        # scrolled back to — says which handshake produced it. Only on https: a plaintext leg
        # sends no ClientHello, and printing a preset there would name a hello nobody sent.
        tls = tls_preset && scheme == "https" ? " · tls #{tls_preset}" : ""
        STDERR.puts "fuzzing #{CLI::Output.term_line("#{scheme}://#{host}:#{port}")} · #{total || "?"} requests · #{engine.label}#{groups}#{tls}"
        # Judged on what the run can SEND, not the candidate count: `--max-requests` is a hard
        # cap, so a capped run of a huge set is as bounded as a small one (#1209).
        bound = Fuzz.request_bound(total, max_requests, engine.macro_requests(total))
        if (bound.nil? || bound > FUZZ_AUTO_CAP) && !force
          outbound.close
          abort "gori run fuzz: refusing to send #{bound ? bound.to_s : "an unbounded number of"} requests without --force " \
                "(narrow positions/payloads, pass --max-requests N, or pass --force)"
        end
        total
      end

      private def self.fuzz_progress(ev : Fuzz::ProgressEvent, total : Int64?) : Nil
        return unless STDERR.tty? # the \r-redrawn meter only makes sense on a terminal
        STDERR.print "\r[fuzz] #{ev.progress.sent}/#{total || "?"} · #{ev.progress.matched} hits"
        STDERR.flush
      end

      # A cap that HALTED the run is not the same run as one that finished — say which, and
      # how much was left untried. Keyed on the TRUE wire count (`requests`, what the cap is
      # enforced against), and only claimed when payloads really were left: a sweep that
      # happened to land exactly on its budget with nothing remaining is complete.
      private def self.warn_fuzz_budget(p : Fuzz::Progress, max_requests : Int64?) : Nil
        return unless cap = max_requests
        # A group goes out whole, its macro and warm-ups with it, or not at all: what the cap
        # still held was too little for one more.
        short = p.requests < cap && p.blocked_reason == Fuzz::CappedBackend::CAP_ERROR
        ending = short ? "the #{cap - p.requests} left of --max-requests #{cap} cannot pay for one more group" : "stopped at --max-requests #{cap}"
        unless total = p.total
          # A set of unknown size (a wordlist past the count cap, stdin) cannot say what is left,
          # and a run cut short by its budget then read as a finished one.
          STDERR.puts "budget exhausted · #{ending}; the payload count is unknown, so some may be untried" if p.requests >= cap || short
          return
        end
        return unless p.sent < total
        if p.requests >= cap || short
          STDERR.puts "budget exhausted · #{ending} with #{total - p.sent} of #{total} payloads untried"
        elsif Fuzz.refused_out?(p.blocked, cap)
          STDERR.puts "stopped after #{p.blocked} refused payloads with #{total - p.sent} of #{total} payloads untried"
        end
      end

      # The template was a cleanly-framed gRPC request and a payload of a different length left
      # its 5-byte length prefix declaring the OLD one — bytes a real gRPC server rejects, sent
      # under `N sent · 0 errors`. The bytes are NOT changed (P7: the payload is the test case,
      # and `--verbatim` exists because a silent re-frame is the complaint elsewhere); this is
      # the disclosure Content-Length has always had and this declaration never did.
      private def self.warn_fuzz_grpc_framing(p : Fuzz::Progress, reframe_grpc : Bool) : Nil
        return unless p.grpc_stale > 0
        STDERR.puts "gori run fuzz: note: #{p.grpc_stale_reason}" if p.grpc_stale_reason
        # Two different sentences, because the remedy differs. Without the flag the prefix was
        # left alone by policy and naming the flag is the useful half. WITH it the operator
        # already asked, and these requests are the ones the reframe could not repair
        # UNAMBIGUOUSLY (a client-streaming body, a grpc-web-text body) — pointing them at the
        # flag they just passed would read as gori not having heard them.
        if reframe_grpc
          STDERR.puts "gori run fuzz: note: --reframe-grpc could not recompute the gRPC length " \
                      "prefix unambiguously — #{p.grpc_stale} of #{p.grpc_requests} requests " \
                      "went out stale (a multi-message body, or grpc-web-text)"
        else
          STDERR.puts "gori run fuzz: note: the template's gRPC length prefix is not recomputed " \
                      "when a payload changes the message length — #{p.grpc_stale} of " \
                      "#{p.grpc_requests} requests left it stale (pass --reframe-grpc to recompute it)"
        end
      end

      # A WebSocket session came back with a non-fatal ADVISORY — a handshake whose
      # `Sec-WebSocket-Accept` did not verify, a delivery gori could not confirm, a script that
      # stopped early because the peer sent CLOSE, or a transcript a capture cap cut short.
      #
      # Reported rather than counted as an error, for the reason `Progress#ws_notes` gives: the
      # session ran and its response is real evidence, so folding these into `errors` would both
      # inflate the tally and flip a clean run's exit code. Reported rather than dropped, because
      # "50 sent · 0 errors" over 50 half-delivered scripts is the silent false negative this
      # whole field exists to prevent.
      private def self.warn_fuzz_ws_notes(p : Fuzz::Progress) : Nil
        return unless p.ws_notes > 0
        STDERR.puts "gori run fuzz: note: #{p.ws_notes} WebSocket " \
                    "session#{p.ws_notes == 1 ? "" : "s"} reported an advisory" \
                    "#{p.ws_note_reason.try { |r| " — first: #{CLI::Output.term_line(r)}" }}"
      end

      # `matched` is already the race's win signal the moment `--mc`/`--fc` names the success
      # response (Matcher's status/size/word/line/regex predicates all default to "pass" with
      # nothing set) — no separate race-verdict field exists. Say so once, since an operator
      # who forgot to set one would otherwise see an unhelpful "N sent · N matched" and nothing
      # pointing at what that number means for a race of copies specifically (a grouped sweep
      # ends with `note_fuzz_shapes`, as any sweep nothing judges does).
      private def self.warn_fuzz_race(p : Fuzz::Progress, copies : Bool, matcher_constrained : Bool) : Nil
        return unless copies
        # Only when NO match/filter predicate is set: with `--mc`/`--fc` already given, `matched`
        # IS the success signal and telling the operator to set flags they set reads as noise.
        return if matcher_constrained
        STDERR.puts "race · #{p.sent} sent · #{p.matched} matched — set --mc/--fc so 'matched' " \
                    "marks the success response (a correctly-guarded endpoint should show ≤1)"
      end

      private def self.fuzz_done(ev : Fuzz::DoneEvent, emitted : Int32, pool : Fuzz::Pool?,
                                 max_requests : Int64? = nil, copies : Bool = false,
                                 matcher_constrained : Bool = false,
                                 reframe_grpc : Bool = false, judged : Bool = false) : Nil
        STDERR.print "\r" if STDERR.tty? # clear the in-place meter (none was drawn when piped)
        # `requests` only when it DIFFERS from the payload count — retries and redirect hops
        # are the two things that make them diverge, and a run with neither should not grow a
        # second number that says the same thing twice. See `Fuzz::Progress#requests`.
        p = ev.progress
        extra = p.requests > p.sent ? " · #{p.requests} requests on the wire" : ""
        # `stop_on` that fired outranks the bare "(stopped)": the run met its condition, which
        # is a different ending from ^X, and the operator wants the sentence that says which.
        ending = if reason = ev.stop_reason
                   " (#{reason})"
                 elsif ev.stopped
                   " (stopped)"
                 else
                   ""
                 end
        # The hit count, in the one line a pipe or a CI log keeps: `shown` also counts error and
        # re-sent rows, and the TTY meter that names the hits is not drawn when piped. Only for a
        # run something judged; with no rule every answer "matches" and the shapes note says so.
        hits = judged ? " · #{p.matched} matched" : ""
        STDERR.puts "done · #{p.sent} sent#{extra}#{hits} · #{emitted} shown · #{p.errors} errors#{ending}"
        Fuzz.limited_note(p.limited, p.backed_off).try { |n| STDERR.puts "gori run fuzz: note: #{n}" }
        Fuzz.calibration_note(p.calibrated_out, p.raw_echoes).try { |n| STDERR.puts "gori run fuzz: note: #{n}" }
        p.slowest.try { |s| STDERR.puts fuzz_slowest_line(s) }
        warn_fuzz_budget(p, max_requests)
        warn_fuzz_grpc_framing(p, reframe_grpc)
        warn_fuzz_ws_notes(p)
        note_request_macro_result("gori run fuzz", p.request_macro)
        warn_fuzz_race(p, copies, matcher_constrained)
        # Sends stopped BEFORE the socket (Sandbox, an exclude rule). They already appear as
        # per-row errors, but a run that is 100% refused reads as "the target is down" unless
        # the gate is named once.

        if (blocked = ev.progress.blocked) > 0
          note = ev.progress.blocked_reason
          STDERR.puts "blocked · #{blocked} refused before the socket#{note.try { |n| " — #{CLI::Output.term_line(n)}" }}"
        end
        print_pool_connections(pool)
      end

      SLOWEST_PAYLOAD_MAX = 80

      # The row whose time stands far out from the run's (`Fuzz::Timing`), which one line among
      # thousands does not show. A payload can be the reason or not, so it is only named.
      def self.fuzz_slowest_line(s : Fuzz::SlowRow) : String
        took = "#{s.timed_out ? "timed out after " : ""}#{CLI::Output.human_us(s.duration_us)}"
        payload = s.payloads.join(", ")
        payload = "#{payload[0, SLOWEST_PAYLOAD_MAX]}…" if payload.size > SLOWEST_PAYLOAD_MAX
        "slowest: ##{s.index} #{took} (median #{CLI::Output.human_us(s.median_us)})" \
        "#{payload.empty? ? "" : ", payload #{CLI::Output.term_line(payload)}"}"
      end

      # `fuzz save`'s machine answer (#1682): the last jsonl line, or the `--json` envelope's
      # fields beside `results`. The names are MCP `fuzz_start{save_results}`'s.
      # `p` adds what the run's own notes say on STDERR (`Fuzz.emit_run_facts`).
      private def self.fuzz_save_trailer(persist : Fuzz::Persistence, status : String,
                                         p : Fuzz::Progress? = nil) : String
        JSON.build do |j|
          j.object do
            j.field "run_id", persist.run_id if persist.run_id > 0
            j.field "save_status", persist.failed? ? "save_failed" : status
            j.field "saved_results", persist.written
            j.field "save_error", MCP::Serialize.text(persist.error) if persist.error
            Fuzz.emit_run_facts(j, p.calibrated_out, p.raw_echoes, p.slowest, ->(t : String) { t.scrub }) if p
          end
        end
      end

      # Prints/buffers a result; returns true when it was emitted. Errored sends are shown too
      # (the row helpers render "ERR" + the message / `error` field), so a headless run has the
      # same visibility as the TUI — a scope-block or a dead target is no longer silently dropped.
      # The History pair for `r`, or nil when there is nothing to record. A projection that
      # raises is reported through the batch's error handler, as a failed write is.
      private def self.record_pair(r : Fuzz::Result, scheme : String, host : String, port : Int32,
                                   http2 : Bool, http3 : Bool, websocket : Bool, preserve_field_case : Bool,
                                   batch : Fuzz::HistoryRecord::Batch(Fuzz::Result)) : {Store::CapturedRequest, Store::CapturedResponse?}?
        Fuzz::HistoryRecord.pair(r, scheme: scheme, host: host, port: port, http2: http2,
          source: Gori::FlowSource::Kind::Fuzzer, surface: Gori::FlowSource::Surface::Cli,
          websocket: websocket, http3: http3, preserve_field_case: preserve_field_case)
      rescue ex
        batch.fail(ex)
        nil
      end

      private def self.emit_fuzz_result(r : Fuzz::Result, format : Symbol,
                                        json_stream : CLI::Output::FuzzArrayStream?,
                                        flow_id : Int64? = nil, fold : FuzzErrorFold? = nil) : Bool
        # A re-sent row is shown even when it neither matched nor errored: it is the one row of
        # the run whose request reached the origin twice, and dropping it here would put the
        # duplicate back where it was — invisible outside the connections summary. A row whose
        # `¦chain` did not run is shown for the same reason: its payload went out untransformed,
        # and hiding it would return it to `0 errors` invisibility. `incomplete?` (the captured
        # response was truncated — a real finding that must not read as a clean short body) and
        # `resent?` (a `--retries` config re-send) join for the same argument: each is a fact the
        # run OBSERVED that vanishes if a matched-only gate drops the unmatched row carrying it.
        unless r.interesting?
          # Settles the index, so the rows after it are not held waiting for it (see
          # `FuzzArrayStream`'s index order).
          json_stream.try(&.skip(r.index))
          return false
        end
        case format
        when :jsonl then puts CLI::Output.fuzz_row_json(r, flow_id)
        when :json  then json_stream.try(&.append(r, flow_id))
        else             puts CLI::Output.fuzz_row_text(r, flow_id) unless fold.try(&.fold?(r))
        end
        true
      end

      SHAPE_SUMMARY = 5

      # The MCP `match_note` in CLI words, then the rarest response shapes in `fuzz show
      # --clusters`' rows. Silent when nothing answered (`Fuzz.all_failed?` said it already).
      def self.note_fuzz_shapes(shapes : Fuzz::Clusters, p : Fuzz::Progress, err : IO = STDERR) : Nil
        return if p.sent == 0 || Fuzz.all_failed?(p.sent, p.failed, p.matched)
        err.puts "no match/filter rule, so every response counts as matched — pass --mc/--fc/--mr " \
                 "to judge them, or --ac to drop the target's noise"
        return if shapes.size < 2
        list = shapes.sorted(Fuzz::Clusters::Order::Rare).first(SHAPE_SUMMARY)
        err.puts "rarest response shapes (#{list.size} of #{shapes.size}; all of them: " \
                 "`gori run fuzz save`, then `gori run fuzz show RUN --clusters`):"
        list.each { |c| err.puts CLI::Output.fuzz_cluster_text(c, false) }
      end

      # Whoever reads the rows and notes of a run: a terminal, a pipe. Once they are gone the run
      # stops and prints nothing more, and what is already on its way to the target is still
      # answered and kept: raising out of the event loop left those answers out of a saved run.
      class FuzzReader
        # The write that found nobody there.
        getter gone : IO::Error?

        def initialize(@engine : Fuzz::Engine)
        end

        def tell(& : ->) : Nil
          return if @gone
          yield
        rescue ex : IO::Error
          lost(ex)
        end

        def lost(ex : IO::Error) : Nil
          @engine.stop
          raise ex unless App.reader_gone?(ex)
          @gone ||= ex
        end
      end

      # Text mode only. A dead target answers every payload with one error, and 5000 copies of
      # that line bury the summary: past FOLD_AFTER consecutive rows with byte-identical error
      # text the rest are counted, and one line says how many once the streak ends. Only an
      # identical text folds, so refused turning into a TLS failure still prints.
      class FuzzErrorFold
        FOLD_AFTER = 3

        @error : String? = nil
        @streak = 0
        @held = 0

        def initialize(@io : IO)
        end

        # True when `r` was counted instead of printed.
        def fold?(r : Fuzz::Result) : Bool
          err = r.matched? ? nil : r.error
          if err && err == @error
            @streak += 1
            return false if @streak <= FOLD_AFTER
            @held += 1
            return true
          end
          flush
          @error = err
          @streak = err ? 1 : 0
          false
        end

        def flush : Nil
          return if @held == 0
          @io.puts "… #{Gori.plural(@held, "more row")} with the same error: #{CLI::Output.term_line(@error.to_s)}"
          @held = 0
        end
      end

      private def self.parse_mode(v : String) : Fuzz::Mode
        Fuzz::Mode.parse?(v) || abort "gori run fuzz: invalid --mode '#{v}' (#{Fuzz::Mode.names.join("|")})"
      end

      private def self.hydrate_project_env(project_name : String?, db_path : String?) : Nil
        store = open_store(resolve_read_project(project_name, db_path), read_only: true)
        store.close
      end
    end
  end
end
