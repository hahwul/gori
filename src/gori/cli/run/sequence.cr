# `gori run sequence` (alias seq) — analyze token randomness (collect via replay,
# or --tokens FILE).
module Gori
  module CLI
    module Run
      @[Subcommand("sequence", "seq", help: [
        {"sequence (seq)", "Analyze token randomness (collect via replay, or --tokens FILE)"},
      ])]
      private def self.cmd_sequence(args : Array(String)) : Nil
        proj = ProjectFlags.new
        flow_id : Int64? = nil
        request_file : String? = nil
        tokens_file : String? = nil
        target_override : String? = nil
        sni : String? = nil
        protocol : Symbol? = nil # `--http2` / `--http3`
        insecure = false
        kind : Sequencer::ExtractKind? = nil
        selector = ""
        count = 500
        concurrency = 1
        keep_alive = true
        rate : Float64? = nil
        throttle : Int32? = nil
        timeout : Time::Span? = nil
        retries = 1
        max_requests : Int64? = nil
        format = :text
        allow_unscoped = false
        bind_from : Int64? = nil
        slot : String? = nil

        set_loc = ->(k : Sequencer::ExtractKind, v : String) {
          abort "gori run sequence: pick ONE token location (--cookie/--header/--regex/--position/--jsonpath)" if kind
          kind = k
          selector = v
        }

        positional = parse_args(args, "gori run sequence") do |p|
          p.banner = "Usage: gori run sequence [<flow-id>] [options]"
          p.on("--flow=ID", "Seed the request from a captured flow (live replay)") { |v| flow_id = parse_flow_id(v, "gori run sequence") }
          p.on("--request=FILE", "Read a raw HTTP request to replay (live)") { |v| request_file = v }
          p.on("--tokens=FILE", "Analyze pasted tokens (one per line; '-' = stdin, which needs a pipe or a redirect — a terminal is refused) — no network") { |v| tokens_file = v }
          project_options(p, proj, "read")
          p.on("--target=URL", "Origin (scheme://host[:port]); required for --request/stdin") { |v| target_override = v }
          p.on("--http2", "Force HTTP/2") { protocol = agree(protocol, :h2, "--http2/--http3") }
          p.on("--http3", "Force HTTP/3 (QUIC; https only)") { protocol = agree(protocol, :h3, "--http2/--http3") }
          p.on("--sni=HOST", "TLS SNI override") { |v| sni = v }
          p.on("-k", "--insecure-upstream", "Do not verify upstream TLS certificates") { insecure = true }
          # `--token-cookie`/`--token-header` (#1389): `--cookie`/`--header` SEND one on `send` and
          # `repeater`; here they name where the token is READ from. The short forms stay.
          p.on("--token-cookie=NAME", "Extract the token from a Set-Cookie value by name (alias: --cookie)") { |v| set_loc.call(Sequencer::ExtractKind::Cookie, v) }
          p.on("--token-header=NAME", "Extract the token from a response header (alias: --header)") { |v| set_loc.call(Sequencer::ExtractKind::Header, v) }
          p.on("--cookie=NAME", "Alias for --token-cookie") { |v| set_loc.call(Sequencer::ExtractKind::Cookie, v) }
          p.on("--header=NAME", "Alias for --token-header") { |v| set_loc.call(Sequencer::ExtractKind::Header, v) }
          p.on("--regex=RE", "Extract the token via regex capture group 1 over the body") { |v| set_loc.call(Sequencer::ExtractKind::Regex, v) }
          p.on("--position=A:B", "Extract a fixed byte range of the body") { |v| set_loc.call(Sequencer::ExtractKind::Position, v) }
          p.on("--jsonpath=EXPR", "Extract the token from a JSON body path ($.a.b[0])") { |v| set_loc.call(Sequencer::ExtractKind::JsonPath, v) }
          p.on("--count=N", "Target number of tokens to collect (default 500)") { |v| count = parse_count(v, "--count") }
          p.on("--concurrency=N", "Parallel requests (default 1 — session tokens are often stateful)") { |v| concurrency = parse_count(v, "--concurrency") }
          p.on("--no-keep-alive", "Dial a fresh connection for every sample (default: reuse one)") { keep_alive = false }
          p.on("--rate=RPS", "Cap requests/sec (0 = unlimited)") { |v| rate = parse_rate(v) }
          p.on("--throttle=MS", "Fixed delay between requests (ms)") { |v| throttle = parse_nonneg(v, "--throttle") }
          p.on("--timeout=SEC", "Per-request connect + idle timeout (seconds)") { |v| timeout = parse_count(v, "--timeout").seconds }
          p.on("--retries=N", "Retries on a network error") { |v| retries = parse_nonneg(v, "--retries") }
          p.on("--max-requests=N", "Hard cap on total requests sent") { |v| max_requests = parse_count(v, "--max-requests").to_i64 }
          p.on("--bind-from=FLOW-ID", "Replay this captured flow FIRST so its response fills session bindings ($BIND.NAME; bare syntax: $NAME)") { |v| bind_from = parse_flow_id(v, "gori run sequence") }
          p.on("--slot=NAME", "Send as this SESSION SLOT — its header overlay, and its binding table for $BIND.NAME tokens (bare syntax: $NAME)") { |v| slot = v.strip }
          p.on("--allow-unscoped", "Send even if the target is outside the project scope (Sandbox/exclude still apply)") { allow_unscoped = true }
          format_flag(p, [:text, :json, :jsonl, :markdown], "Output: text (default) | json | jsonl | markdown") { |f| format = f }
        end
        refresh_verify_upstream(!insecure)

        # Manual mode — analyze a token list, no network.
        if tf = tokens_file
          # This branch returns before EVERY check below — the arity check, the token-location
          # requirement, `preflight_bind_from` and `seed_bindings` — so anything that only matters
          # to a live replay was silently discarded. `sequence 5 --tokens=f.txt` analyzed the file
          # and never said the `5` had gone; worse, `--tokens=f.txt --bind-from=3` printed a full
          # report at exit 0 with `--bind-from` a no-op, which is the very defect class (a
          # `--bind-from` discarded before it could speak) that CLI::Run.preflight_bind_from exists
          # to close — left open one branch away from it.
          #
          # What counts as "only matters to a live replay" is `tokens_live_conflicts` below.
          live = tokens_live_conflicts(positional: positional, flow_id: flow_id,
            request_file: request_file, target: target_override, sni: sni, protocol: protocol,
            insecure: insecure, bind_from: bind_from, slot: slot,
            allow_unscoped: allow_unscoped, max_requests: max_requests, rate: rate,
            throttle: throttle, timeout: timeout, keep_alive: keep_alive, kind: kind)
          unless live.empty?
            abort "gori run sequence: --tokens analyzes a pasted list and sends nothing, so it " \
                  "cannot be combined with #{live.join(", ")} — drop one"
          end
          tokens = read_token_list(tf)
          abort "gori run sequence: no tokens to analyze" if tokens.empty?
          # A pasted list has no origin and no descriptor — name the FILE, so a markdown report
          # written from one still says where its corpus came from.
          subject = Sequencer::Present::Subject.new(
            descriptor: tf == "-" ? "token list (stdin)" : "token list #{tf}", mode: "manual")
          emit_sequence_report(Sequencer::Stats.analyze(tokens), format, subject)
          return
        end

        abort "gori run sequence: too many arguments (expected at most one <flow-id>)" if positional.size > 1
        abort "gori run sequence: --request and --flow cannot be combined — pick one template source" if request_file && flow_id
        abort "gori run sequence: <flow-id> and --flow/--request cannot be combined" if positional.size == 1 && (flow_id || request_file)
        flow_id ||= positional.first?.try { |s| parse_flow_id(s, "gori run sequence") }
        k = kind
        abort "gori run sequence: specify a token location (--cookie/--header/--regex/--position/--jsonpath) or use --tokens" unless k

        # The project's ENV vars, for a source that does NOT read the project itself
        # (--request/stdin): `Plan.build` expands the request and the target, and without this
        # only GLOBAL vars would resolve — a `$TOKEN` defined in the project would go out
        # literally. Explicit and identical to cmd_fuzz, rather than relying on the store that
        # `cli_host_overrides` happens to open below (see run.cr's open_store).
        hydrate_project_env(proj.name, proj.db) if project_named?(proj.name, proj.db)
        bytes, default_target, src_h2, evidence, src_sni, src_h3 = sequence_source(flow_id, request_file, proj.name, proj.db, format)
        # A capture's SNI (when it is not just the host) is a default: an explicit --sni wins, and
        # it goes with the capture's origin, never onto a `--target` (as `run fuzz --flow` has it).
        sni ||= src_sni unless target_override
        warn_target_path("gori run sequence", target_override, String.new(bytes))
        # A blank request dialled empty connections, as `mine`'s did; MCP refuses it too.
        abort "gori run sequence: the request must not be empty" if bytes.all?(&.unsafe_chr.ascii_whitespace?)
        token_loc = build_token_loc(k, selector)

        config = Sequencer::Config.new(mode: Sequencer::Mode::LiveReplay, token_loc: token_loc, goal: count, concurrency: concurrency)
        config.rps = rate
        config.throttle_ms = throttle
        config.timeout = timeout
        config.retries = retries
        config.max_requests = max_requests
        config.keep_alive = keep_alive
        http2, http3 = transport(protocol, src_h2, src_h3)
        options = Sequencer::PlanOptions.new(bytes,
          # A `--flow` request is CAPTURED; --request/stdin is a draft the operator authored.
          # See `Sequencer::PlanOptions#evidence?`.
          evidence: evidence, default_target: default_target,
          target: target_override, http2: http2, http3: http3, config: config,
          verify: !insecure, sni: sni,
          overrides: cli_host_overrides(proj.name, proj.db, flow_id))
        # Scope gate — see cmd_fuzz / optional_project_outbound: refuse an out-of-scope host unless
        # --allow-unscoped, and enforce Sandbox + exclude rules on every send. (The
        # --tokens path returned above without touching the network, so it needs none.)
        # Ahead of Plan.build — see CLI::Run.preflight_bind_from (the builder's unresolved-env
        # refusal otherwise discards this flag without a word).
        # BEFORE the bind-from seed and the plan: the slot decides which binding table the
        # replay fills and which one `$NAME` resolves out of, so a later activation would
        # seed one identity and send as another.
        activate_slot(slot, "gori run sequence")
        preflight_bind_from(bind_from, "gori run sequence")
        outbound = optional_project_outbound(proj.name, proj.db, flow_id, allow_unscoped)
        plan = begin
          Sequencer::Plan.build(options, outbound)
        rescue ex : Sequencer::PlanError
          outbound.close
          abort "gori run sequence: #{sequence_plan_error(ex)}"
        end
        origin = plan.origin!
        guard_outbound(outbound, origin.scheme, origin.host, plan.request_target, origin.port, "gori run sequence")
        begin
          # See CLI::Run.seed_bindings — a headless process holds no binding from a previous
          # invocation, so `--bind-from` replays one here. Without it a `$NAME` simply ships
          # literally (see `Env.unbound`); there is nothing left to refuse before the run.
          (fid = bind_from) && seed_bindings(fid, proj.name, proj.db, outbound, insecure, "gori run sequence")
          run_sequence_stream(plan.engine, origin.scheme, origin.host, origin.port, token_loc, plan.goal, format)
        ensure
          outbound.close
        end
      end

      # The live-replay flags a `--tokens` run was given, in the order the refusal names them.
      #
      # A pure function of the PARSED state — never a re-scan of argv for flag names, which
      # would drift from the parser the moment one is renamed. Split out of `cmd_sequence` so
      # the list is reachable from a spec: `abort` ends the process, so the only other way to
      # tell a forgotten flag from a refused one is to run the binary.
      #
      # `--count`, `--concurrency` and `--retries` are deliberately NOT here: they carry
      # non-nil defaults, so "was it passed" is not recoverable from this state at all.
      # Everything else that only means something to a run that dials is — including the
      # PACING knobs (`--max-requests`, `--rate`, `--throttle`, `--timeout`, `--no-keep-alive`),
      # which are nilable and so ARE recoverable. They were missing for a while and read as a
      # request gori then ignored: `--tokens list.txt --max-requests 10` asked for ten and
      # silently analyzed the whole file.
      private def self.tokens_live_conflicts(*, positional : Array(String), flow_id : Int64?,
                                             request_file : String?, target : String?,
                                             sni : String?, protocol : Symbol?, insecure : Bool,
                                             bind_from : Int64?, slot : String?,
                                             allow_unscoped : Bool, max_requests : Int64?,
                                             rate : Float64?, throttle : Int32?,
                                             timeout : Time::Span?, keep_alive : Bool,
                                             kind : Sequencer::ExtractKind?) : Array(String)
        live = [] of String
        live << "<flow-id> #{positional.join(" ").inspect}" unless positional.empty?
        live << "--flow" if flow_id
        live << "--request" if request_file
        live << "--target" if target
        live << "--sni" if sni
        live << "--http2" if protocol == :h2
        live << "--http3" if protocol == :h3
        live << "--insecure-upstream" if insecure
        live << "--bind-from" if bind_from
        live << "--slot" if slot
        live << "--allow-unscoped" if allow_unscoped
        live << "--max-requests" if max_requests
        live << "--rate" if rate
        live << "--throttle" if throttle
        live << "--timeout" if timeout
        live << "--no-keep-alive" unless keep_alive
        live << "a token location (--cookie/--header/--regex/--position/--jsonpath)" if kind
        live
      end

      # `gori run sequence`'s wording for a collection the options can't produce. The builder
      # reports the machine-readable `reason`; the sentence (and the flags it names) is ours.
      private def self.sequence_plan_error(ex : Sequencer::PlanError) : String
        case ex.reason
        in Sequencer::PlanError::Reason::NoTarget
          "--target is required for --request/stdin"
        in Sequencer::PlanError::Reason::BadTarget
          ex.message.to_s # names the host it could not parse, or the scheme it refused
        in Sequencer::PlanError::Reason::NoTokenLoc
          "token location selector is empty"
        in Sequencer::PlanError::Reason::BadTokenLoc
          # No detail = a regex/jsonpath that cannot extract; the builder's sentence names it.
          return ex.message.to_s unless range = ex.detail
          "--position #{range} extracts nothing — A must be 0 or more and B greater than A"
        in Sequencer::PlanError::Reason::NoTokens
          # Unreachable here: --tokens is handled above and never builds a plan.
          "no tokens to analyze"
        in Sequencer::PlanError::Reason::UnresolvedEnv
          env_unresolved_error(ex.detail)
        end
      end

      private def self.read_token_list(file : String) : Array(String)
        raw = read_input_file(file, "gori run sequence", stdin: true, noun: "token list",
          flag: "--tokens=-")
        # Token lists are usually text, but a stray non-UTF-8 byte (0xff/0xfe) makes the
        # PCRE2 regex split raise "Regex match error: UTF-8 error" and kill the run. Scrub
        # to valid UTF-8 first (bad bytes → U+FFFD) so a lone junk byte doesn't abort the
        # whole analysis; a normal UTF-8 file is unchanged.
        # A leading BOM (a Windows editor's UTF-8 save) would otherwise ride on the first
        # token and turn a fixed-length hex sample into a variable-length binary one.
        raw.scrub.lchop('\uFEFF').split(/\r?\n/).map(&.strip).reject(&.empty?)
      end

      private def self.build_token_loc(kind : Sequencer::ExtractKind, selector : String) : Sequencer::TokenLoc
        if kind.position?
          a, _, b = selector.partition(':')
          ai = a.to_i? || abort("gori run sequence: --position needs A:B byte offsets")
          bi = b.to_i? || abort("gori run sequence: --position needs A:B byte offsets")
          Sequencer::TokenLoc.new(kind, "", ai, bi)
        else
          # A blank selector is NOT rejected here: `Sequencer::Plan.build` owns that check so
          # all three surfaces refuse the same descriptors (it reports NoTokenLoc, which
          # sequence_plan_error words exactly as this abort used to).
          Sequencer::TokenLoc.new(kind, selector)
        end
      end

      # {raw request bytes, the seeding flow's target, http2, is-evidence, sni, http3} from the chosen
      # source. Deliberately UNEXPANDED: `Sequencer::Plan.build` owns `Env.expand`, and
      # expanding here as well would resolve a var whose value itself contains a `$TOKEN`
      # twice. The last element is PROVENANCE, not a knob: only the `--flow` branch hands back
      # captured bytes, and only that branch may skip the draft-time passes (see
      # `Sequencer::PlanOptions#evidence?`).
      private def self.sequence_source(flow_id : Int64?, request_file : String?,
                                       project_name : String?, db_path : String?, format : Symbol) : {Bytes, String?, Bool, Bool, String?, Bool}
        if file = request_file
          {read_input_file(file, "gori run sequence").to_slice, nil, false, false, nil, false}
        elsif id = flow_id
          detail = with_store(resolve_read_project(project_name, db_path)) do |store|
            store.get_flow(id)
          end
          not_found_abort("gori run sequence", "no flow ##{id}", format) unless detail
          built = Repeater::FlowRequest.build(detail)
          # Every replay in the collection carries a request line gori changed — see
          # `warn_request_line_rewrite`.
          warn_request_line_rewrite(built, "gori run sequence",
            "replay it with `gori run repeater #{id} --keep-request-line` to keep it")
          {built.bytes, built.target, built.http2, true, Repeater::FlowRequest.seed_sni(detail), built.http3}
        elsif !STDIN.tty?
          {read_stdin_fallback(STDIN, "gori run sequence", "request").to_slice, nil, false, false, nil, false}
        else
          abort "gori run sequence: no source — give a <flow-id>, --request FILE, or pipe a request on stdin"
        end
      end

      private def self.run_sequence_stream(engine : Sequencer::Engine, scheme : String, host : String,
                                           port : Int32, loc : Sequencer::TokenLoc, goal : Int32, format : Symbol) : Nil
        STDERR.puts "sequencing #{CLI::Output.term_line("#{scheme}://#{host}:#{port}")} · #{loc.label} · goal #{goal}"
        tokens = [] of String
        had_error = false
        subject = Sequencer::Present::Subject.new(
          descriptor: loc.label, origin: "#{scheme}://#{host}:#{port}", mode: "live replay")
        # A collection can run for a long time and the report is only emitted after the drain,
        # so a bare SIGINT discarded every token collected so far. Stopping the engine makes
        # `engine.run` return normally and the report below covers the interrupted path too.
        interrupted = Run.install_interrupt_trap("sequence-interrupt",
          "interrupted — stopping and reporting on what was collected…") { engine.stop }
        say_request_line_rewrite # the run is about to send it — see `warn_request_line_rewrite`
        engine.run do |ev|
          case ev
          when Sequencer::SampleEvent
            s = ev.sample
            s.token.try { |t| tokens << t }
            puts CLI::Output.sequence_sample_json(s) if format == :jsonl
          when Sequencer::ProgressEvent then sequence_progress(ev, goal)
          when Sequencer::DoneEvent     then sequence_done(ev, tokens.size)
          when Sequencer::ErrorEvent    then had_error = true; STDERR.puts "sequence error: #{CLI::Output.term_line(ev.message)}"
          end
        end
        emit_sequence_report(Sequencer::Stats.analyze(tokens), format, subject)
        # LAST, after the report: `--slot NAME` whose overlay resolved to nothing means every
        # replay carried `$SESSION` itself instead of a session, so the tokens analyzed are the
        # ones the origin issues to an ANONYMOUS client — a different generator than the one the
        # slot names, and the rating is about that one. Same drain, same sentence, as
        # fuzz/discover. `--tokens FILE` never reaches here: it sends nothing.
        report_unbound_slot_overlay("gori run sequence")
        report_unresolved_bind("gori run sequence", engine.unresolved_bind)
        # Before the all-refused check below — see `Run.report_interrupted`.
        Run.report_interrupted(tokens.size, "token", "collected") if interrupted.call
        exit 1 if had_error
        # Collecting NO token because every replay was refused is a failure, not a clean
        # "0 collected" — `had_error` only fires on an orchestration raise. Gated on
        # `first_error` so a run that merely hit --max-requests (a budget, not a failure)
        # still exits 0. Mirrors `gori run fuzz`'s #410 backstop and mine's above.
        if tokens.empty? && (reason = engine.first_error)
          STDERR.puts "sequence: every replay failed — #{CLI::Output.term_line(reason)}"
          exit 1
        end
        # Replies came back but none carried a token where the locator looked: the "no usable
        # tokens" report above is about the locator, not the generator, so it is not
        # a result a script may read as one.
        if tokens.empty?
          STDERR.puts "sequence: no response carried a token at #{loc.label} — check the locator"
          exit 1
        end
      end

      private def self.sequence_progress(ev : Sequencer::ProgressEvent, goal : Int32) : Nil
        return unless STDERR.tty?
        STDERR.print "\r[seq] #{ev.collected}/#{goal} collected · #{ev.sent} sent · #{ev.errors} err"
        STDERR.flush
      end

      private def self.sequence_done(ev : Sequencer::DoneEvent, collected : Int32) : Nil
        STDERR.print "\r" if STDERR.tty?
        # `requests` only when it DIFFERS from the replay count — `--retries` is what makes
        # them diverge, and a run without one should not grow a second number that says the
        # same thing twice. See `Sequencer::ProgressEvent#requests`.
        extra = ev.requests > ev.sent ? " · #{ev.requests} requests on the wire" : ""
        STDERR.puts "done · #{collected} collected · #{ev.sent} sent#{extra}#{ev.stopped ? " (stopped)" : ""}"
      end

      # In jsonl mode the samples already streamed, so append the final report as a JSON
      # line; text prints the human table, json prints the report object, markdown prints the
      # same document the TUI's "Export report" writes (`gori run sequence … --format markdown
      # > report.md` and the TUI export are byte-identical for one verdict).
      private def self.emit_sequence_report(rep : Sequencer::Stats::Report, format : Symbol,
                                            subject : Sequencer::Present::Subject) : Nil
        case format
        when :json, :jsonl then puts Sequencer::Present.report_json(rep)
        when :markdown     then puts Sequencer::Present.report_markdown(rep, subject, heading: "Token randomness")
        else                    puts Sequencer::Present.report_text(rep)
        end
      end
    end
  end
end
