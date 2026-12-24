# `gori run discover` — spider + directory brute-force a target; findings feed the Sitemap.
require "../../discover/plan"
require "../../plural"

module Gori
  module CLI
    module Run
      @[Subcommand("discover", help: [
        {"discover", "Spider + directory brute-force a target; findings feed the Sitemap"},
      ])]
      private def self.cmd_discover(args : Array(String)) : Nil
        db_path : String? = nil
        project_name : String? = nil
        target_override : String? = nil
        max_depth = 4
        spider = true
        bruteforce = true
        containment = Discover::Containment::ScopeAware
        wordlist : String? = nil
        extensions = [] of String
        concurrency = 20
        rate : Float64? = nil
        throttle : Int32? = nil
        timeout : Time::Span? = nil
        retries = 1
        max_requests : Int64? = nil
        keep_alive = true
        crawl_assets = false
        insecure = false
        sni : String? = nil
        protocol : Symbol? = nil # `--http2` / `--http3`
        allow_unscoped = false
        bind_from : Int64? = nil
        slot : String? = nil
        force = false
        no_store = false
        format = :text
        headers = [] of String

        leftover = parse_args(args, "gori run discover") do |p|
          p.banner = "Usage: gori run discover <URL> [options]"
          p.on("--target=URL", "Seed origin or path subtree to explore (or give it as the one positional argument)") { |v| target_override = v }
          p.on("--project=NAME", "Project for scope rules + storing findings") { |v| project_name = once(project_name, v, "--project") }
          p.on("--db=PATH", "Explicit SQLite db file") { |v| db_path = once(db_path, v, "--db") }
          p.on("--max-depth=N", "Spider depth from the seed (default 4)") { |v| max_depth = parse_nonneg(v, "--max-depth") }
          p.on("--no-spider", "Disable link crawling (brute-force only)") { spider = false }
          p.on("--no-bruteforce", "Disable directory brute-forcing (crawl only)") { bruteforce = false }
          p.on("--wordlist=PATH", "Extra path wordlist: a file, or the NAME of a saved list (`gori run wordlist`); merged with the built-in list (one list)") { |v| wordlist = one_wordlist(wordlist, v, "gori run discover") }
          p.on("--extensions=LIST", "Also probe these extensions (e.g. php,json,bak)") { |v| extensions = parse_extensions(v) }
          p.on("-HHEADER", "--header=HEADER", "Custom request header on every probe, e.g. \"Authorization: Bearer …\" (repeatable). Host and Connection are owned by the crawler and ignored; a value carrying CR/LF is refused, not dropped") { |v| headers << v }
          p.on("--containment=MODE", "same-origin | scope-aware (default) | host+subdomains") { |v| containment = parse_containment(v) }
          p.on("--concurrency=N", "Parallel requests (default 20)") { |v| concurrency = parse_count(v, "--concurrency") }
          p.on("--rate=RPS", "Cap requests/sec (0 = unlimited)") { |v| rate = parse_rate(v) }
          p.on("--throttle=MS", "Fixed delay between requests (ms)") { |v| throttle = parse_nonneg(v, "--throttle") }
          p.on("--timeout=SEC", "Per-request connect + idle timeout (seconds)") { |v| timeout = parse_count(v, "--timeout").seconds }
          p.on("--retries=N", "Retries on a network error") { |v| retries = parse_nonneg(v, "--retries") }
          p.on("--max-requests=N", "Hard cap on total requests sent") { |v| max_requests = parse_count(v, "--max-requests").to_i64 }
          p.on("--no-keep-alive", "Dial a fresh connection for every probe (default: reuse)") { keep_alive = false }
          p.on("--assets", "Also fetch linked images/fonts/media/archives (default: record their directories, skip the download)") { crawl_assets = true }
          p.on("-k", "--insecure-upstream", "Do not verify upstream TLS certificates") { insecure = true }
          p.on("--http2", "Force HTTP/2") { protocol = agree(protocol, :h2, "--http2/--http3") }
          p.on("--http3", "Force HTTP/3 (QUIC; https only — an http:// URL met while crawling is fetched over HTTP/1.1)") { protocol = agree(protocol, :h3, "--http2/--http3") }
          p.on("--sni=HOST", "TLS SNI override") { |v| sni = v }
          p.on("--bind-from=FLOW-ID", "Replay this captured flow FIRST so its response fills session bindings ($BIND.NAME; bare syntax: $NAME)") { |v| bind_from = parse_flow_id(v, "gori run discover") }
          p.on("--slot=NAME", "Send as this SESSION SLOT — its header overlay, and its binding table for $BIND.NAME tokens (bare syntax: $NAME)") { |v| slot = v.strip }
          p.on("--allow-unscoped", "Run even if the target is outside the project scope (Sandbox/exclude still apply)") { allow_unscoped = true }
          p.on("--force", "Bypass the unbounded-run safety gate") { force = true }
          p.on("--no-store", "Do not write findings into the project (Sitemap)") { no_store = true }
          format_flag(p, [:text, :json, :jsonl], "Output: text (default) | json | jsonl") { |f| format = f }
        end
        refresh_verify_upstream(!insecure)
        if leftover.size == 1 && target_override.nil?
          target_override = leftover[0]
        elsif !leftover.empty?
          abort "gori run discover: unexpected argument#{leftover.size == 1 ? "" : "s"} #{leftover.join(" ").inspect} — pass the seed as --target URL"
        end

        # The two checks that read ONLY the flags, made before the project is resolved. The
        # builder makes them too and is the authority — but `--db PATH` is create-or-reopened
        # below, and `abort` exits without unwinding, so letting a malformed invocation reach
        # that point would leave a freshly-migrated database (plus its -wal/-shm) behind and
        # would report "no projects yet" instead of naming the flag that was wrong. The
        # sentences come from the ONE mapping so they cannot drift from the builder's.
        abort "gori run discover: #{discover_reason_error(Discover::PlanError::Reason::NoTechnique)}" unless spider || bruteforce
        abort "gori run discover: #{discover_reason_error(Discover::PlanError::Reason::NoTarget)}" if target_override.to_s.strip.empty?

        # A `-H` gori will not send is a REFUSAL, and it aborts the run rather than quietly
        # crawling without it. `Fuzz::Plan.build#refuse_unresolved` is the model: same class
        # of problem (the operator asked for bytes gori will not put on the wire), opposite
        # treatment until now. The stakes here are higher, not lower — the header this drops
        # is `Authorization`, and the sweep then reports "found nothing" over the entire
        # authenticated surface it never reached.
        rejected = [] of String
        parsed_headers = Discover::Headers.parse_lines(headers, rejected)
        unless rejected.empty?
          abort "gori run discover: header #{rejected.first.inspect} rejected — a header value may " \
                "not contain CR or LF, and a header name must be an RFC 7230 token " \
                "(#{rejected.size} of #{headers.size} -H arguments rejected)"
        end
        config = Discover::Config.new(
          concurrency: concurrency, rps: rate, throttle_ms: throttle, timeout: timeout,
          retries: retries, max_requests: max_requests, keep_alive: keep_alive,
          spider: spider, bruteforce: bruteforce, crawl_assets: crawl_assets,
          max_depth: max_depth, user_wordlist: wordlist, extensions: extensions,
          containment: containment, headers: parsed_headers)

        project = resolve_discover_project(project_name, db_path, no_store)
        projectless_discover(project, bind_from, slot)
        crawl = ->(store : Store?) do
          # The store stays open for the whole run (findings are written through it), so the
          # Outbound does NOT take ownership of it — the dispatch below is what closes it.
          outbound = Gori::Outbound.cli(store.try { |s| Scope.load(s) }, allow_unscoped)
          # The second half of the header check, and the realistic one: the line the operator
          # typed is fine and the ENV VAR is not (`-H 'Authorization: Bearer $TOKEN'` where
          # TOKEN was read from a file and kept its trailing newline). It has to run here
          # rather than beside the parse above, because `open_store` is what hydrates the
          # project's env — and before any traffic, because `Headers.expand`'s send-time
          # backstop drops the header on every probe without a word.
          unsafe = Discover::Headers.unsafe_expanded(config.headers)
          unless unsafe.empty?
            abort "gori run discover: header #{unsafe.first.inspect} rejected — its value contains " \
                  "CR or LF after env expansion, which would splice extra headers into every probe"
          end
          # `.to_s` rather than `|| ""`: an OptionParser-closured var never narrows out of String?.
          options = Discover::PlanOptions.new(target_override.to_s, config: config,
            verify: !insecure, sni: sni, http2: protocol == :h2, http3: protocol == :h3,
            overrides: store.try { |s| Gori::HostOverrides.load(s) })
          # Ahead of Plan.build — see CLI::Run.preflight_bind_from (the builder's unresolved-env
          # refusal otherwise discards this flag without a word). `open_store` above has already
          # hydrated `Env.layer`, which is all this needs.
          # BEFORE the bind-from seed and the plan: the slot decides which binding table the
          # replay fills and which one `$NAME` resolves out of, so a later activation would
          # seed one identity and send as another.
          activate_slot(slot, "gori run discover")
          preflight_bind_from(bind_from, "gori run discover")
          plan = begin
            Discover::Plan.build(options, outbound)
          rescue ex : Discover::PlanError
            abort "gori run discover: #{discover_plan_error(ex)}"
          end
          guard_discover_scope(plan, outbound)
          # See CLI::Run.seed_bindings. Discover's own `$NAME` surface is `--header`, which is
          # exactly where a session token goes, so the same two steps apply.
          (fid = bind_from) && seed_bindings(fid, project_name, db_path, outbound, insecure, "gori run discover")
          discover_preflight(plan, force)
          run_discover_stream(plan.engine, store, format, no_store, -> { plan.sender.pool_stats },
            plain_seed(plan))
        end
        crawl_in(project, crawl)
      end

      # `long_running`: the store stays open for the whole crawl and every finding batch is
      # written through it, so it takes the Store's standard wait budget, not the one-shot
      # CLI one — a one-second refusal here is a dropped batch of findings, not a fast exit.
      private def self.crawl_in(project : Project?, crawl : Proc(Store?, Nil)) : Nil
        if project
          with_store(project, long_running: true) { |store| crawl.call(store) }
        else
          crawl.call(nil)
        end
      end

      # `--no-store` on a machine with no project: nothing to scope by, read env from, or
      # replay out of, so the two flags that need a project are refused rather than ignored.
      private def self.projectless_discover(project : Project?, bind_from : Int64?, slot : String?) : Nil
        return if project
        abort "gori run discover: --bind-from needs a project — pass --project NAME or --db PATH" if bind_from
        abort "gori run discover: --slot needs a project — pass --project NAME or --db PATH" if slot
        STDERR.puts "gori run discover: no project yet — crawling UNSCOPED with --no-store; nothing is saved"
      end

      # The seed as plain http, when https:// was only gori's guess (`discover_error_line`).
      private def self.plain_seed(plan : Discover::Plan) : String?
        plan.seed.sub("https://", "http://") if plan.scheme_assumed?
      end

      # `gori run discover`'s wording for a plan the options can't produce. The builder
      # reports the machine-readable `reason`; the sentence (and the flags it names) is ours.
      private def self.discover_plan_error(ex : Discover::PlanError) : String
        # `--http3` against an `http://` target (or a build without QUIC) is `BadTarget` too,
        # but the target is not invalid: the sentence names what to change.
        if why = ex.http3_refusal
          return why
        end
        case ex.reason
        in Discover::PlanError::Reason::BadTarget
          # The builder's sentence says WHICH: no host, a refused scheme, or a control byte.
          # A fixed "(use http:// or https://)" told an operator who typed `http://` to type it.
          "invalid --target: #{ex.message}"
        in Discover::PlanError::Reason::Wordlist
          "wordlist error: #{ex.detail}"
        in Discover::PlanError::Reason::UnresolvedEnv
          env_unresolved_error(ex.detail)
        in Discover::PlanError::Reason::NoTarget, Discover::PlanError::Reason::NoTechnique
          discover_reason_error(ex.reason)
        end
      end

      # The reasons whose sentence needs no `detail`, so the flag pre-checks above can share
      # the exact wording the builder's own failure would produce.
      private def self.discover_reason_error(reason : Discover::PlanError::Reason) : String
        case reason
        when Discover::PlanError::Reason::NoTarget    then "--target URL is required"
        when Discover::PlanError::Reason::NoTechnique then "--no-spider and --no-bruteforce can't both be set"
        else                                               "invalid discover options"
        end
      end

      # Discover WRITES findings, so an explicit --db is create-or-reopened (like capture);
      # without one it writes into an existing project (never silently creates a default).
      # nil only for `--no-store` with no project to default to: that run saves nothing.
      private def self.resolve_discover_project(project_name : String?, db_path : String?,
                                                no_store : Bool) : Project?
        # These two create-or-reopen their target, so they resolve it themselves rather than
        # through `resolve_read_project` — which is where the guard lived, and why `--db X
        # --project Y` went on silently discarding `--project` on the two subcommands that
        # WRITE. Same question, same refusal, said before either branch is taken.
        refuse_two_targets(project_name, db_path, "gori run discover")
        if path = db_path
          refuse_unopenable_db(path, "gori run discover")
          return Project.new(File.basename(File.dirname(path)), path)
        end
        if discover_project_absent?(project_name)
          return nil if no_store
          project_abort("no projects yet — create one with `gori run project create NAME`, pass --db PATH, " \
                        "or add --no-store to crawl without saving", "no_project", "NO_PROJECT")
        end
        resolve_read_project(project_name, nil)
      end

      # No `--project` and nothing to default to: no project, no `$GORI_PROJECT`, no pin.
      def self.discover_project_absent?(project_name : String?) : Bool
        project_name.nil? &&
          default_project(ProjectRegistry.new(Paths.projects_dir), ENV[DEFAULT_PROJECT_ENV]?, read_default_pin).nil?
      end

      # Layer-1 scope gate, matched on the SEED URL (path included) rather than on its bare
      # origin: a project scoped to `https://acme.test/api/` should be crawlable from
      # `https://acme.test/api/v1`, which an origin-only check would refuse. The policy
      # itself is the Outbound's (`Outbound.cli`: an unconfigured project stays permissive,
      # a configured one refuses an out-of-scope seed unless --allow-unscoped); only the
      # sentence is ours.
      private def self.guard_discover_scope(plan : Discover::Plan, outbound : Gori::Outbound) : Nil
        # The two spellings `Discover::Plan.resolve_policy` and the engine's Layer 2 both use:
        # port-free for the include boundary (#407), port-bearing for the carve-out (#884).
        gate_seed, gate_excl = Discover::Url.gate_urls(plan.seed)
        verdict = outbound.check(gate_seed, plan.host, gate_excl)
        return unless verdict.blocked?
        scope_abort("gori run discover", "#{plan.seed} is out of the project scope — #{Gori::Outbound.remedy(verdict, "--allow-unscoped")}")
      end

      private def self.parse_extensions(v : String) : Array(String)
        v.split(',').compact_map do |tok|
          t = tok.strip.lchop('.')
          t.empty? ? nil : t
        end
      end

      private def self.parse_containment(v : String) : Discover::Containment
        Discover::Containment.parse?(v) || abort("gori run discover: invalid --containment '#{v}' (same-origin|scope-aware|host+subdomains)")
      end

      private def self.discover_preflight(plan : Discover::Plan, force : Bool) : Nil
        config = plan.config
        techniques = [] of String
        techniques << "spider(d#{config.max_depth})" if config.spider?
        techniques << "brute(#{plan.word_count}w)" if config.bruteforce?
        STDERR.puts "discovering #{CLI::Output.term_line(plan.seed)} · #{techniques.join("+")} · #{config.containment.label}"
        if config.max_requests.nil? && config.spider? && config.max_depth >= 8 && !force
          abort "gori run discover: a depth-#{config.max_depth} crawl with no --max-requests could send a lot; pass --max-requests / a lower --max-depth, or --force"
        end
      end

      private def self.run_discover_stream(engine : Discover::Engine, store : Store?,
                                           format : Symbol, no_store : Bool,
                                           pool_stats : Proc(Discover::PoolStats?),
                                           plain_seed : String? = nil) : Nil
        findings = [] of Discover::Finding
        pending = [] of {Store::CapturedRequest, Store::CapturedResponse?}
        base_ts = Time.utc.to_unix * 1_000_000
        had_error = false
        unsaved = 0
        # This was discover's own private helper until fuzz, mine and sequence turned out to
        # need the identical thing; it now lives in `run/interrupt.cr` (which carries the
        # reasoning) so there is one implementation rather than four copies.
        interrupted = Run.install_interrupt_trap("discover-interrupt",
          "interrupted — stopping and flushing findings…") { engine.stop }
        engine.run do |ev|
          case ev
          when Discover::FindingEvent
            f = ev.finding
            findings << f
            emit_discover_finding(f, format)
            unless no_store
              pair = Discover::Persist.flow_pair(f, base_ts + findings.size, ev.exchange,
                surface: Gori::FlowSource::Surface::Cli)
              pending << {pair.request, pair.response}
              unsaved += flush_discover(store, pending) if pending.size >= 200
            end
          when Discover::ProgressEvent then discover_progress(ev)
          when Discover::DoneEvent     then discover_done(ev, pool_stats)
          when Discover::ErrorEvent    then had_error = true; STDERR.puts discover_error_line(ev.message, plain_seed)
          end
        end
        # Flush after the loop (not in the Done branch): an error terminates with an ErrorEvent
        # and no DoneEvent, but findings discovered before it should still reach the Sitemap. A
        # SIGINT/SIGTERM lands here too (see the trap above) since Engine#stop makes the run end
        # like any other — so this one flush covers the normal, error, AND interrupted paths.
        unsaved += flush_discover(store, pending) unless no_store
        # A rolled-back batch is capture that never happened: the findings above were printed,
        # but the rows they name do not exist and never will (the pairs keep no bytes past the
        # flush). The TUI says so on its toast and in the notification centre; a script has only
        # STDERR and the exit code, so it gets both — this is the one condition under which a
        # printed finding cannot be opened, and "exit 0, row missing" is the silent kind (#1118).
        had_error = report_discover_unsaved(unsaved, had_error)
        puts CLI::Output.discover_array_json(findings) if format == :json
        # LAST, after the summary: `--slot NAME` whose overlay resolved to nothing means every
        # probe in the sweep carried `$SESSION` itself instead of a session, so the whole crawl
        # ran UNAUTHENTICATED while announcing "slot: sending as NAME" — and a crawl is the one
        # sweep whose result IS "what surface exists", so an anonymous one reports the
        # authenticated half as absent. Same drain, same sentence, as fuzz/repeater/authorize.
        report_unbound_slot_overlay("gori run discover")
        # `Run.report_interrupted` (exit 130) rather than the local reporter this used to call:
        # that one only wrote to STDERR and returned, so a Ctrl-C'd crawl fell through to a
        # plain exit 0 and a scripted `gori run discover … && ./triage.sh` treated a truncated
        # run as a finished one. Emitting the buffered JSON first, then the interrupt, matches
        # fuzz.cr / mine.cr / sequence.cr — and it goes BEFORE `exit 1 if had_error` for the
        # ordering reason interrupt.cr spells out.
        Run.report_interrupted(findings.size, "finding", no_store ? "collected" : "saved") if interrupted.call
        exit 1 if had_error
      end

      # Write the buffered pairs as one batch and answer how many of them did NOT land.
      #
      # `insert_import_batch` returns the COMMITTED count — 0 for a batch the writer rolled back
      # (a peer holding the writer slot past the busy budget) or a closing store — and this used
      # to discard it and clear the buffer regardless, so up to 200 crawled exchanges vanished
      # per collision with no line, no count and exit 0. The buffer is still cleared either way:
      # keeping a refused batch for a later retry is exactly the unbounded growth the 200-cap
      # exists to prevent, and `Import.insert_all` makes the same call (it stops and reports).
      private def self.flush_discover(store : Store?,
                                      pending : Array({Store::CapturedRequest, Store::CapturedResponse?})) : Int32
        return 0 if pending.empty? || store.nil?
        say_over_retention(store) # the crawl's first batch is about to land; once per process
        landed = store.insert_import_batch(pending)
        lost = pending.size - landed
        pending.clear
        lost
      end

      # Says the loss on STDERR and answers the run's error flag with it folded in. Split from
      # `run_discover_stream`, which is at the complexity bar.
      private def self.report_discover_unsaved(unsaved : Int32, had_error : Bool) : Bool
        return had_error unless unsaved > 0
        STDERR.puts discover_unsaved_note(unsaved)
        true
      end

      # Public for the reason every other refusal sentence in this tree is: the caller ends in
      # an exit, so the wording is pinned here.
      def self.discover_unsaved_note(unsaved : Int32) : String
        "gori run discover: #{unsaved} captured exchange#{unsaved == 1 ? "" : "s"} NOT saved " \
        "(project busy or unwritable) — the findings were printed, but their History/Sitemap " \
        "rows do not exist and cannot be opened; re-run the crawl once the project is free"
      end

      # A scheme-less seed was crawled as `https://`; when that is why the handshake failed,
      # the sentence says gori guessed and names the plain-http seed. `plain_seed` is nil when
      # the operator spelled the scheme out.
      def self.discover_error_line(message : String, plain_seed : String?) : String
        line = "discover error: #{CLI::Output.term_line(message)}"
        return line unless plain_seed && message.includes?("the port may not be TLS")
        "#{line} — gori assumed https:// for a target given without a scheme; " \
        "if the origin speaks plain HTTP, run it as #{plain_seed}"
      end

      private def self.emit_discover_finding(f : Discover::Finding, format : Symbol) : Nil
        case format
        when :jsonl then puts CLI::Output.discover_row_json(f)
        when :json  then nil # buffered, printed once at the end
        else             puts CLI::Output.discover_row_text(f)
        end
      end

      private def self.discover_progress(ev : Discover::ProgressEvent) : Nil
        return unless STDERR.tty?
        p = ev.progress
        STDERR.print "\r[discover] #{p.found} found · #{p.sent} sent · #{p.queued} queued"
        STDERR.flush
      end

      # A zero suppression counter says nothing, so only the ones that fired are named.
      def self.discover_done_line(ev : Discover::DoneEvent) : String
        s = ev.stats
        "done · #{s.found} found · #{s.sent} sent · #{ev.progress.errors} errors" \
        " · calibrated-out #{s.calibrated_out}" \
        "#{s.dedup_suppressed > 0 ? " · dedup #{s.dedup_suppressed}" : ""}" \
        "#{s.template_suppressed > 0 ? " · template #{s.template_suppressed}" : ""}" \
        "#{s.cluster_suppressed > 0 ? " · cluster #{s.cluster_suppressed}" : ""}" \
        "#{s.drift_suppressed > 0 ? " · drift #{s.drift_suppressed}" : ""}" \
        "#{s.assets_skipped > 0 ? " · assets #{s.assets_skipped} (--assets to fetch)" : ""}" \
        "#{s.template_dirs_note.try { |n| " · #{n}" }}" \
        "#{ev.stopped ? " (stopped)" : ""}"
      end

      private def self.discover_done(ev : Discover::DoneEvent,
                                     pool_stats : Proc(Discover::PoolStats?)) : Nil
        STDERR.print "\r" if STDERR.tty?
        STDERR.puts discover_done_line(ev)
        ev.stats.seed_note.try { |note| STDERR.puts CLI::Output.term_line(note) } # quotes the origin's Location
        # A sweep that stopped on its budget must never read like one that finished: with
        # `--max-requests 8` against a 283-candidate wordlist this line said `5 found` and
        # exited 0, and 275 of those candidates were never sent. `queued` is what is still
        # sitting in the frontier — the number that says how much of the target was not looked at.
        if ev.budget_exhausted
          STDERR.puts "budget exhausted · #{ev.progress.queued} queued unexplored " \
                      "— raise or drop --max-requests to finish the sweep"
        end
        # The OTHER way a sweep stops short, and the one that had no line at all: the Layer-2
        # gate re-reads the project scope mid-run, so a `scope add exclude …` in a second
        # terminal cuts the traffic off within a second (#396) — correctly — and every
        # candidate after it is dropped as a benign refusal, counted in neither `errors` nor
        # `sent`. The run then read `done · 1 found · 105 sent · 0 errors`, exit 0, over a
        # target it had barely touched. The count rides the done event, which MCP and the
        # TUI read too.
        if (refused = ev.stats.scope_refused) > 0
          STDERR.puts "#{Gori.plural(refused, "candidate")} refused by scope " \
                      "— the sweep stopped early; this is not a clean result over the whole target"
        end
        # Handshakes actually paid for — the one thing the request counts above cannot show.
        # `dialed ≈ sent` means the origin closed after every response, which is the usual
        # explanation for a run that took far longer than its request count suggests.
        # Read through a proc rather than passed in: the pool only has final numbers once the
        # engine has finished, which is exactly when this event arrives.
        p = pool_stats.call
        return unless p && p.dialed > 0
        STDERR.puts "connections · #{p.dialed} dialed · #{p.reused} reused" \
                    "#{p.stale_retries > 0 ? " · #{p.stale_retries} re-sent on a closed connection" : ""}" \
                    "#{p.pooling ? "" : " · keep-alive gave up (origin closes every connection)"}"
      end
    end
  end
end
