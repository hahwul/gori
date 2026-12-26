require "../../smuggling_confirm"

# `gori run probe` — passively scan captured flows for issues (zero requests).
module Gori
  module CLI
    module Run
      # The categories a `--category` filter accepts (shared with the MCP probe tools).
      PROBE_CATEGORIES = Probe::FILTER_CATEGORIES

      # Triage/config subcommands operate on PERSISTED findings (the `probe_issues` table the
      # live scanner fills — what the TUI Probe tab shows) or on the scan config; a bare
      # `gori run probe` is still the stateless rescan. These words are therefore RESERVED as
      # the first positional: to scan with a QL query that starts with one, pass it via
      # --query. The dispatch below is generated from this list so the two cannot drift.
      PROBE_SUBCOMMANDS = {
        "issues"  => ->(a : Array(String)) { cmd_probe_issues(a) },
        "show"    => ->(a : Array(String)) { cmd_probe_show(a) },
        "dismiss" => ->(a : Array(String)) { cmd_probe_dismiss(a) },
        "promote" => ->(a : Array(String)) { cmd_probe_promote(a) },
        "confirm" => ->(a : Array(String)) { cmd_probe_confirm(a) },
        "delete"  => ->(a : Array(String)) { cmd_probe_delete(a) },
        "rm"      => ->(a : Array(String)) { cmd_probe_delete(a) },
        "rules"   => ->(a : Array(String)) { cmd_probe_rules(a) },
        "mode"    => ->(a : Array(String)) { cmd_probe_mode(a) },
      }

      @[Subcommand("probe", help: [
        {"probe [QL]", "Passively scan captured flows for issues (zero requests)"},
        {"probe issues", "List persisted probe findings (the TUI Probe tab's list)"},
        {"probe show", "Show one persisted finding, with its URLs, evidence and fix"},
        {"probe dismiss", "Mute a finding by id, or bulk by --code / --host"},
        {"probe promote", "Promote a finding to a human-confirmed Issue"},
        {"probe confirm", "Test whether a request smuggling finding reaches other users"},
        {"probe delete", "Hard-delete a finding (or --all)"},
        {"probe rules", "List/enable/disable scan rules; add, update or delete custom ones"},
        {"probe mode", "Get/set the scan mode (off, passive, active, aggressive)"},
      ])]
      private def self.cmd_probe(args : Array(String)) : Nil
        if (sub = args.first?) && (run = PROBE_SUBCOMMANDS[sub]?)
          run.call(args[1..])
        else
          cmd_probe_scan(args)
        end
      end

      private def self.cmd_probe_scan(args : Array(String)) : Nil
        proj = ProjectFlags.new
        query : String? = nil
        min_sev : Store::Severity? = nil
        fail_on : Store::Severity? = nil
        category : String? = nil
        format = :text
        active = false
        allow_unscoped = false
        unsafe = false
        aggressive = false
        insecure = false
        concurrency = Settings.probe_concurrency
        lenient = false
        strict = false
        in_scope = false
        persist = false
        persist_failed = false

        neg_terms, opt_args = prepare_query_args(args)
        positional = parse_args(opt_args, "gori run probe") do |p|
          p.banner = "Usage: gori run probe [QL query] [options]\n\n" \
                     "Scan captured History flows AND Repeater responses for issues —\n" \
                     "the headless equivalent of the TUI Probe tab. By default runs passive checks\n" \
                     "(zero outbound requests). Pass --active to also run active checks (reflected\n" \
                     "params, CORS/host-header reflection, open redirect, CRLF injection, 403/path/\n" \
                     "header access-control bypass, nginx & parameter traversal, GraphQL\n" \
                     "introspection, SSTI, etc.). QL filters apply to History only; all Repeater\n" \
                     "tabs with a stored response are scanned.\n\n" \
                     "Triage the findings the live scanner already persisted (the TUI Probe tab's\n" \
                     "list) with: probe issues · probe show · probe confirm · probe dismiss · probe promote ·\n" \
                     "probe delete.\n" \
                     "Manage which checks run with: probe rules · probe mode.\n" \
                     "Those words are reserved as the first argument — to scan with a QL query\n" \
                     "starting with one, pass it as --query."
          project_options(p, proj, "read")
          p.on("-qQL", "--query=QL", "Only scan flows matching this QL query (host: status:>=500 size: …)") { |v| query = once(query, v, "-q/--query") }
          p.on("--severity=LEVEL", "Only show issues at/above LEVEL (info|low|medium|high|critical)") { |v| min_sev = parse_severity(v) }
          p.on("--fail-on=LEVEL", "Exit 3 when a REPORTED issue is at/above LEVEL — a CI gate (the --severity/--category/--in-scope filters apply first)") { |v| fail_on = parse_severity(v, "--fail-on") }
          p.on("--category=CAT", "Only show issues in CAT (#{PROBE_CATEGORIES.join("|")})") { |v| category = parse_probe_category(v) }
          p.on("--in-scope", "Only show issues on hosts in the project's configured scope (the TUI's `s` lens; ALL flows are still scanned)") { in_scope = true }
          p.on("-a", "--active", "Include light-touch active checks (sends probe requests); exits 1 when no probe got an answer") { active = true }
          p.on("--allow-unscoped", "With --active, probe flows even when outside the project scope (default: only scope-included hosts)") { allow_unscoped = true }
          p.on("--unsafe", "With --active, ALSO probe unsafe methods (POST/PUT/PATCH/DELETE) — re-sends may mutate server data") { unsafe = true }
          p.on("--aggressive", "With --active, raise per-rule caps + wider bypass sets (implies --unsafe)") { aggressive = true }
          p.on("--concurrency=N", "With --active, hosts probed at the same time, each still one request at a time (default #{Settings.probe_concurrency}, max #{Settings::PROBE_CONCURRENCY_MAX})") { |v| concurrency = parse_probe_concurrency(v) }
          # Every other outbound `gori run` subcommand carries this; probe did not, so
          # `scan_all`'s `verify_upstream: true` default was unreachable from the CLI and an
          # internal target with a self-signed certificate failed every active probe with no
          # way to say otherwise.
          p.on("-k", "--insecure-upstream", "With --active, do not verify upstream TLS certificates") { insecure = true }
          p.on("--lenient", "Don't refuse a query naming an unknown field — search that token as text (old behaviour)") { lenient = true }
          p.on("--strict", "Refuse a query with a term QL would drop (an invalid value) instead of warning — MCP's strict:true") { strict = true }
          p.on("--persist", "Also write the findings into the project's persisted list (what `probe issues` and the TUI Probe tab show), merged as the live scanner merges them") { persist = true }
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end
        refresh_verify_upstream(!insecure)
        # A positional QL is accepted too ("gori run probe status:>=500" / "-status:200"),
        # mirroring history. `compose_history_query` owns the precedence, and it is shared rather
        # than re-spelled here because the local `query ||= (positional + neg_terms).join` this
        # replaces silently DISCARDED both halves whenever --query was also given: measured,
        # `probe --query='host:x' '-path:/drop'` scanned 2 flows where the positional form scanned
        # 1, and the summary line below printed the TRUNCATED query, so the widening was invisible
        # in the output. A negation is not even the operator's second spelling of an argument —
        # `prepare_query_args` reclassified it out of argv on their behalf.
        query, dropped = Run.compose_history_query(query, positional, neg_terms)
        Run.warn_dropped_query_terms("probe", dropped)
        # `--format=json delete 5` lands here because reserved verbs are recognised only
        # as args.first? (a leading `--project`/`--db` is moved past them first). `delete 5` is not a QL filter; it is the discarded mutation.
        if err = Run.reserved_query_verb_error(positional, "probe",
             PROBE_SUBCOMMANDS.keys.to_a, "issues, show, dismiss, promote, confirm, delete/rm, rules, mode")
          abort err
        end
        if err = probe_bare_id_error(positional, neg_terms)
          usage_abort err
        end
        Run.refuse_unknown_query_fields("probe", query, lenient)

        filter : QL::Filter? = nil
        if q = query
          # Shape-only: the store is not open yet (a bad query must not leave a handle behind),
          # and a `scope:` term compiles to a real clause under either lens. The filter is
          # recompiled with the project's lens below, once there is one.
          parsed = QL.parse(q, scope: QL::SCOPE_SHAPE_ONLY)
          # Both halves, not just invalid-regex: an UNRECOGNIZED field is dropped by QL and
          # broadens the scan, which is the direction that matters here — see Run.warn_query_terms.
          Run.warn_query_terms("probe", q, strict)
          # `--active` sends probes for every selected flow, so a dropped term that widened the
          # selection is refused rather than warned about.
          if active && !(unusable = QL.analyze(q, scope: QL::SCOPE_SHAPE_ONLY).ignored).empty?
            abort "gori run probe: --active refuses a query with terms QL cannot use (#{unusable.join(", ")}) — they would be dropped and probe more flows than asked"
          end
          # A query that compiles to NOTHING (e.g. `status:>=foo`) becomes the match-all EMPTY
          # filter — here that would scan every flow, the opposite of what was asked. Refuse it.
          if !q.strip.empty? && parsed == QL::EMPTY
            Run.usage_abort("gori run probe: query #{truncate_query(q).inspect} did not match any field (check syntax, e.g. status:>=500 host:example.com method:POST)", "QUERY_SYNTAX")
          end
          filter = parsed
        end

        # `long_running`: a scan walks every selected flow (and `--active` sends probes) before
        # its findings are written through this same handle.
        store = open_store(resolve_read_project(proj.name, proj.db), long_running: true)
        scope = Scope.load(store)
        # The one term that could not be compiled before the store opened. Off `scope`, which is
        # loaded here anyway, so a `scope:` query costs no extra read — and only when the query
        # names the field, since nothing else depends on the lens.
        if (q = query) && QL.uses_scope?(q)
          lens = scope.ql_lens
          filter = QL.parse(q, scope: lens)
          # An empty scan reads as CLEAN here — the same misreading the `--active` warning below
          # exists to prevent — so the state a `scope:` query is silently empty in gets named,
          # in the words `gori run history` uses.
          Run.scope_query_notes(q, lens, in_scope).each { |n| STDERR.puts "gori run probe: #{n}" }
        end
        # Read the Rules config HERE rather than letting the scan read it: the out-of-band
        # notice below has to answer "is this rule enabled" off exactly the set the scan will
        # gate on, and passing it down (`rules:`) keeps that to one read.
        cfg = Probe::Scan::RuleConfig.load(store)
        # --active with no scope include rule (and no --allow-unscoped) probes NOTHING
        # (matches_url? requires ≥1 include) — warn so an empty active result isn't mistaken
        # for "clean".
        no_scope = active && !allow_unscoped && scope.include_count == 0
        if no_scope
          STDERR.puts "gori run probe: --active has no scope include rules — active probes skipped (add a scope include rule or pass --allow-unscoped)"
        elsif n = oob_unreachable_note(store, cfg, active)
          STDERR.puts "gori run probe: #{n}"
        end
        coverage = active ? Probe::Active::Coverage.new : nil
        stopping = false
        scanned = 0
        interrupted = Run.install_interrupt_trap("probe-interrupt",
          "interrupted — stopping after the checks at work and reporting what was found…") { stopping = true }
        groups, flow_n, repeater_n = begin
          ids = begin
            Probe::Scan.flow_ids(store, filter, Store::QueryControl.new(-> { stopping }))
          rescue Store::QueryCancelled
            [] of Int64
          rescue ex
            failed_abort("gori run probe: query #{truncate_query(query).inspect} failed: #{ex.message}")
          end
          meter = STDERR.tty?
          # --aggressive implies --unsafe (it also raises caps + widens bypass sets).
          opts = Probe::Active::Options.new(allow_unsafe: unsafe || aggressive, aggressive: aggressive)
          # A scan now SKIPS an item that blows up instead of losing the whole batch, so the
          # skips have to be reported — otherwise a partial scan prints the same summary as a
          # complete one and reads as "clean".
          scan_errors = [] of String
          writer = persist ? Probe::Scan::Persist.new : nil
          draw = probe_progress_meter(meter)
          groups, rn = Probe::Scan.scan_all(store, ids, active: active, scope: scope,
            verify_upstream: !insecure,
            allow_unscoped: allow_unscoped, opts: opts, rules: cfg, stop: -> { stopping }, settle_stopped: true,
            progress: ->(i : Int32, total : Int32) { scanned += 1; draw.try(&.call(i, total)); nil },
            on_error: ->(where : String, ex : Exception) { scan_errors << "#{where}: #{ex.message}"; nil },
            persist: writer, coverage: coverage, concurrency: concurrency)
          STDERR.print "\r\e[K" if meter # clear the in-place meter before the summary line
          if w = writer
            # Every finding is written, before --severity/--category/--in-scope narrow the
            # report below — the same rule MCP `probe_scan{persist}` keeps.
            if w.committed?
              STDERR.puts "gori run probe: persisted #{Gori.plural(w.detections, "detection")} (see `gori run probe issues`)" \
                          "#{w.proofs > 0 ? "; #{Gori.plural(w.proofs, "proving request")} filed in History (src:probe)" : ""}"
            else
              persist_failed = true
              STDERR.puts "gori run probe: the findings were NOT persisted (store busy or unwritable) — the report below is complete; re-run with --persist to write them"
            end
          end
          unless scan_errors.empty?
            n = scan_errors.size
            STDERR.puts "gori run probe: #{Gori.plural(n, "item")} skipped after an error " \
                        "(results are INCOMPLETE) — first: #{scan_errors.first}"
          end
          coverage.try &.lines(unsafe: "--unsafe", aggressive: "--aggressive", enable: "`gori run probe rules enable ID`",
            unscoped: no_scope ? nil : "--allow-unscoped").each do |line|
            STDERR.puts "gori run probe: #{CLI::Output.term_line(line)}"
          end
          {groups, stopping ? scanned : ids.size, rn}
        ensure
          store.close
        end

        if ms = min_sev
          groups = groups.select { |g| g.severity.value >= ms.value }
        end
        if cat = category
          groups = groups.select { |g| g.category == cat }
        end
        # `--in-scope` narrows the REPORT to in-scope hosts — the same host-level lens the TUI
        # Probe tab applies (`ProbeController`), independent of `--active`/`--allow-unscoped`
        # which gate what gets SENT. Everything was still scanned; this is a view filter.
        if in_scope
          STDERR.puts "gori run probe: --in-scope, but no scope rules are configured — nothing is in scope" unless scope.configured?
          groups = groups.select { |g| scope.host_in_scope?(g.host) }
        end
        report_probe(groups, flow_n, repeater_n, format, query, min_sev, category, in_scope)
        # Ahead of every verdict below: a partial scan passes none of them.
        Run.report_interrupted(flow_n, "flow", "scanned") if interrupted.call
        # After the report, which is complete either way, and non-zero: a script that asked for
        # the write must not read exit 0 as "the findings are in the project".
        exit 1 if persist_failed
        exit_on_probe_findings(groups, fail_on)
        if note = coverage.try { |c| probe_untested_note(c) }
          STDERR.puts "gori run probe: #{note}"
          exit 1
        end
      end

      # `--active` that tested nothing, or nil when at least one probe got an answer. A scope that
      # names another host, a dead target and a query that selects nothing all used to exit 0, so
      # a CI job passed without a single check. The other sweeps exit 1 here too. Judged after
      # `--fail-on`: an issue the passive half found is still what that flag asked about.
      def self.probe_untested_note(coverage : Probe::Active::Coverage) : String?
        return nil if coverage.answered?
        what = coverage.unjudged.empty? ? "no active probe was sent" : "no active probe got an answer"
        "#{what}, so --active tested nothing — this is not evidence that the target is clean"
      end

      # `--fail-on=LEVEL` (#1388): a scan used to exit 0 whatever it found, so it could not gate
      # a CI job. Exit 3 — fuzz's `--fail-if-no-matches` verdict code — AFTER the report is
      # written, so the job log still shows what failed it; 1 stays "the scan itself failed".
      # Judged over the issues the command REPORTED, so `--category`/`--in-scope` narrow the
      # gate exactly as they narrow the listing.
      def self.probe_fail_count(groups : Array(Probe::Group), level : Store::Severity) : Int32
        groups.count { |g| g.severity.value >= level.value }
      end

      private def self.exit_on_probe_findings(groups : Array(Probe::Group), level : Store::Severity?) : Nil
        return unless level
        n = probe_fail_count(groups, level)
        return if n.zero?
        STDERR.puts "gori run probe: #{Gori.plural(n, "issue")} at or above #{level.to_s.downcase} (--fail-on)"
        exit 3
      end

      # The sentence an active scan owes an operator whose ENABLED out-of-band rules cannot run,
      # or nil when there is nothing to say. An OOB rule only plants when the project has an OAST
      # session to mint against, and the TUI's OAST tab is the ONLY surface that registers one —
      # `gori run oast listen` and the MCP `oast_start` are ad-hoc, their registration dying with
      # the process. So headless, `probe rules` lists the rule `[on]` and `--active` then sends
      # nothing to any interaction server and says nothing about it: absence of a finding reads
      # as "no blind (out-of-band) vulnerability" when it means "never looked". Same failure the
      # --active scope warning above exists to prevent, so it reads the same way.
      #
      # Silent unless the scan would otherwise have probed: nothing to warn about on a passive
      # run, on a rule the operator switched OFF, or under a degraded rule config (which skips
      # ACTIVE wholesale and reports that instead — see Scan::RuleConfig).
      private def self.oob_unreachable_note(store : Store, cfg : Probe::Scan::RuleConfig,
                                            active : Bool) : String?
        return nil unless active && !cfg.degraded
        on = Probe::OOB_RULE_IDS.select { |id| Probe.rule_enabled?(id, cfg.disabled) }
        return nil if on.empty? || Probe::OutOfBand.available?(store)
        "#{on.join(", ")} #{on.size == 1 ? "is" : "are"} enabled but this project has no OAST " \
        "session — out-of-band probes were NOT sent, so an empty result is not evidence that no " \
        "blind (out-of-band) vulnerability exists (`gori run oast listen --save`, or register a " \
        "listener in the TUI's OAST tab, then scan again)"
      end

      private def self.report_probe(groups : Array(Probe::Group), flow_n : Int32, repeater_n : Int32,
                                    format : Symbol, query : String?, min_sev : Store::Severity?,
                                    category : String?, in_scope : Bool = false) : Nil
        parts = [] of String
        parts << Gori.plural(flow_n, "flow")
        parts << Gori.plural(repeater_n, "repeater") if repeater_n > 0 || query.nil?
        STDERR.puts "scanned #{parts.join(" + ")} · #{Gori.plural(groups.size, "issue")}"
        if format == :json
          puts CLI::Output.probe_array_json(groups)
        elsif groups.empty?
          where = query ? " in flows matching #{query.inspect}" : ""
          # Distinguish "nothing found" from "filters removed everything" — else an empty result
          # under --severity/--category/--in-scope looks like the QL query itself matched no flows.
          STDERR.puts((min_sev || category || in_scope) ? "no issues match the --severity/--category/--in-scope filter#{where}" : "no issues#{where}")
          # No flow was scanned at all: the query is what found nothing, as `history` says it.
          if flow_n.zero? && (hint = query.try { |q| QL.searched_as_text_hint(q) })
            STDERR.puts "gori run probe: #{hint}"
          end
        else
          groups.each { |g| puts CLI::Output.probe_group_text(g) }
        end
      end

      # --- triage over PERSISTED findings -------------------------------------------------

      private def self.cmd_probe_issues(args : Array(String)) : Nil
        proj = ProjectFlags.new
        min_sev : Store::Severity? = nil
        category : String? = nil
        host : String? = nil
        include_closed = false
        format = :text

        leftover = parse_args(args, "gori run probe issues") do |p|
          p.banner = "Usage: gori run probe issues [options]\n\n" \
                     "List the findings the scanner already persisted — the same rows the TUI Probe\n" \
                     "tab shows, each with the id the dismiss/promote/delete subcommands take.\n" \
                     "Shows OPEN findings only by default (the TUI's default lens)."
          project_options(p, proj, "read")
          p.on("-a", "--all", "Also show dismissed/confirmed/resolved findings") { include_closed = true }
          p.on("--severity=LEVEL", "Only show findings at/above LEVEL (info|low|medium|high|critical)") { |v| min_sev = parse_severity(v) }
          p.on("--category=CAT", "Only show findings in CAT (#{PROBE_CATEGORIES.join("|")})") { |v| category = parse_probe_category(v) }
          p.on("--host=HOST", "Only show findings for this exact host") { |v| host = v }
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end
        refuse_list_leftovers(leftover, "probe issues", "show, dismiss, promote, delete/rm, list")

        issues = with_store(resolve_read_project(proj.name, proj.db), read_only: true) do |store|
          list = store.probe_issues(category, host.try(&.strip).presence, min_sev)
          include_closed ? list : list.select(&.status.open?)
        end

        if format == :json
          puts CLI::Output.probe_issue_array_json(issues)
        elsif issues.empty?
          STDERR.puts include_closed ? "no probe findings" : "no open probe findings (pass --all to include dismissed)"
        else
          STDERR.puts Gori.plural(issues.size, "finding")
          issues.each { |i| puts CLI::Output.probe_issue_text(i) }
        end
      end

      # `probe 4` read the id off `probe issues` as a text search, found nothing and said "no
      # issues". Only a lone positional: `-q 4` and `4 host:a` are searches somebody spelled out.
      def self.probe_bare_id_error(positional : Array(String), neg_terms : Array(String)) : String?
        return nil unless positional.size == 1 && neg_terms.empty?
        id = positional.first
        return nil unless id.lchop('#').matches?(/\A[0-9]{1,18}\z/)
        n = id.lchop('#')
        "gori run probe: '#{id}' looks like an id — `gori run probe show #{n}` shows finding ##{n}, " \
        "`gori run show #{n}` shows flow ##{n}. To scan flows containing the text, pass -q '#{id}'"
      end

      private def self.cmd_probe_show(args : Array(String)) : Nil
        proj = ProjectFlags.new
        format = :text
        positional = one_positional_list(args, "gori run probe show", "<id>") do |p|
          p.banner = "Usage: gori run probe show <id>\n\n" \
                     "Show one persisted finding: where it was seen, its evidence, how to fix it, and\n" \
                     "the flows behind it. Ids come from `gori run probe issues`."
          project_options(p, proj, "read")
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end
        id = parse_probe_issue_id(positional.first?, "gori run probe show") || usage_abort("gori run probe show: missing <id>")
        issue = with_store(resolve_read_project(proj.name, proj.db), read_only: true, &.get_probe_issue(id)) ||
                not_found_abort("gori run probe show", "no probe finding with id #{id}", format)
        puts format == :json ? JSON.build { |j| Probe.issue_json(j, issue) } : CLI::Output.probe_issue_detail_text(issue)
      end

      private def self.cmd_probe_dismiss(args : Array(String)) : Nil
        proj = ProjectFlags.new
        code : String? = nil
        host : String? = nil

        positional = one_positional_list(args, "gori run probe dismiss", "<id>") do |p|
          p.banner = "Usage: gori run probe dismiss <id> | --code=CODE | --host=HOST\n\n" \
                     "Mute findings. With <id>, TOGGLES that one finding dismissed ⇄ open; with\n" \
                     "--code/--host, bulk-mutes every OPEN finding sharing it. Reversible —\n" \
                     "a dismissed finding still lists under `probe issues --all`."
          project_options(p, proj, "write")
          p.on("--code=CODE", "Bulk-dismiss every open finding with this check code") { |v| code = v }
          p.on("--host=HOST", "Bulk-dismiss every open finding on this host") { |v| host = v }
        end

        id = parse_probe_issue_id(positional.first?, "gori run probe dismiss")
        selectors = [id, code, host].count { |v| !v.nil? }
        if selectors != 1
          abort "gori run probe dismiss: pass exactly one of <id>, --code=CODE, or --host=HOST"
        end

        with_store(resolve_read_project(proj.name, proj.db)) do |store|
          if c = code
            n = store.open_probe_issue_count(code: c)
            busy_abort("gori run probe dismiss", "NOT applied (project busy) — the findings are unchanged") unless store.dismiss_probe_by_code(c)
            puts "Dismissed #{n} open \"#{c}\" finding#{n == 1 ? "" : "s"}."
          elsif hst = host
            n = store.open_probe_issue_count(host: hst)
            busy_abort("gori run probe dismiss", "NOT applied (project busy) — the findings are unchanged") unless store.dismiss_probe_by_host(hst)
            puts "Dismissed #{n} open finding#{n == 1 ? "" : "s"} on #{hst}."
          elsif iid = id
            issue = store.get_probe_issue(iid) || not_found_abort("gori run probe dismiss", "no probe finding with id #{iid}", store: store)
            landed = Probe::Triage.toggle_dismiss(store, issue)
            busy_abort "gori run probe dismiss", "NOT applied (project busy) — finding ##{iid} is unchanged" if landed == issue.status
            puts "Finding ##{issue.id} is now #{landed.label}."
          end
        end
      end

      # The `--format json` reply of `probe promote`, the same object MCP `probe_promote`
      # returns, so a script reads the Issue id instead of scraping the sentence — on a retry
      # too, when the existing Issue can be found. A failed promote aborts non-zero before it
      # gets here, in either format.
      private def self.probe_promote_json(finding_id : Int64, res : Probe::Triage::Result) : String
        if res.promoted?
          {"id" => finding_id, "promoted" => true, "issue_id" => res.issue_id}.to_json
        else
          h = {"id" => finding_id, "promoted" => false, "reason" => "already promoted to an issue"} of String => String | Int64 | Bool
          res.issue_id.try { |i| h["issue_id"] = i }
          h.to_json
        end
      end

      private def self.cmd_probe_promote(args : Array(String)) : Nil
        proj = ProjectFlags.new
        format = :text

        positional = one_positional_list(args, "gori run probe promote", "<id>") do |p|
          p.banner = "Usage: gori run probe promote <id>\n\n" \
                     "Promote a machine finding to a human-confirmed Issue (see `gori run issues`),\n" \
                     "carrying its severity/host/sample evidence over. Marks the source finding\n" \
                     "Confirmed so a repeat call cannot mint a duplicate."
          project_options(p, proj, "write")
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end

        id = parse_probe_issue_id(positional.first?, "gori run probe promote")
        abort "gori run probe promote: <id> is required (see `gori run probe issues`)" unless id

        with_store(resolve_read_project(proj.name, proj.db)) do |store|
          issue = store.get_probe_issue(id) || not_found_abort("gori run probe promote", "no probe finding with id #{id}", store: store)
          res = Probe::Triage.promote(store, issue)
          case res.outcome
          in Probe::Triage::Outcome::Promoted
            puts(format == :json ? probe_promote_json(issue.id, res) : "Promoted finding ##{issue.id} to Issue ##{res.issue_id}.")
          in Probe::Triage::Outcome::AlreadyPromoted
            to = res.issue_id.try { |i| " (Issue ##{i})" } || " to an issue"
            puts(format == :json ? probe_promote_json(issue.id, res) : "Finding ##{issue.id} was already promoted#{to}.")
          in Probe::Triage::Outcome::Failed
            # Nothing was written — exit non-zero so a script retries rather than moving on.
            busy_abort("gori run probe promote", "finding ##{issue.id} NOT promoted (store busy or unwritable); it is unchanged")
          end
        end
      end

      private def self.cmd_probe_confirm(args : Array(String)) : Nil
        proj = ProjectFlags.new
        path = "/"
        yes = false
        save = true
        allow_unscoped = false
        insecure = false
        timeout = SmugglingConfirm::TIMEOUT
        format = :text

        positional = one_positional_list(args, "gori run probe confirm", "<id>") do |p|
          p.banner = "Usage: gori run probe confirm <id> --yes [options]\n\n" \
                     "Test whether a request smuggling finding (CL.TE, TE.CL, TE.TE, CL.0, H2.CL, H2.TE)\n" \
                     "reaches other users. It hides a GET for a page that does not exist in a request, then\n" \
                     "watches whether a normal request on ANOTHER connection gets that page's answer, and\n" \
                     "compares with a harmless twin of the same request. The result is one of:\n" \
                     "  confirmed        another connection got it: other users can be hit (critical)\n" \
                     "  connection_only  only your own connection did (medium)\n" \
                     "  pipelining       the server read an ordinary second request, not a flaw (info)\n" \
                     "  not_reproduced   nobody got it, which does not prove the server is safe\n" \
                     "  inconclusive     the check could not decide, and says why (exit 1)\n" \
                     "The first three set the finding's severity and file the two proving flows.\n\n" \
                     "#{SmugglingConfirm.consent.join('\n')}"
          project_options(p, proj, "write")
          p.on("--yes", "Required: send it, with the risk above (there is no interactive prompt here)") { yes = true }
          p.on("--path=PATH", "Path to attack and watch (default /), for a site where / answers like a missing page") { |v| path = v }
          p.on("--no-save", "Print the result and leave the finding as it is") { save = false }
          p.on("--allow-unscoped", "Send even if the target is outside the project scope (Sandbox/exclude still apply)") { allow_unscoped = true }
          p.on("-k", "--insecure-upstream", "Do not verify upstream TLS certificates") { insecure = true }
          p.on("--timeout=SEC", "Per-request connect + idle timeout in seconds (default #{SmugglingConfirm::TIMEOUT.total_seconds.to_i})") { |v| timeout = parse_count(v, "--timeout").seconds }
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end
        refresh_verify_upstream(!insecure)
        id = parse_probe_issue_id(positional.first?, "gori run probe confirm") || usage_abort("gori run probe confirm: missing <id> (see `gori run probe issues`)")

        project = resolve_read_project(proj.name, proj.db)
        decided = with_store(project) do |store|
          issue = store.get_probe_issue(id) || not_found_abort("gori run probe confirm", "no probe finding with id #{id}", format, store)
          target = SmugglingConfirm.target_for(store, issue, path)
          usage_abort("gori run probe confirm: #{target}", store: store) if target.is_a?(String)
          usage_abort(probe_confirm_refusal(target), "CONFIRM_REQUIRED", store: store) unless yes
          report = probe_confirm_run(store, project, target, allow_unscoped, !insecure, timeout)
          flows = SmugglingConfirm.save(store, issue, report) if save
          puts format == :json ? JSON.build { |j| SmugglingConfirm.report_json(j, id, report, flows) } : probe_confirm_text(id, report, flows)
          # Not `busy_abort`: its retryable object would follow the result under --format json, and a
          # retry takes the same risk to other users again.
          unsaved = save && flows.nil? && !report.verdict.severity.nil?
          STDERR.puts "gori run probe confirm: finding ##{id} NOT updated (deleted meanwhile, or the project is busy); the result above stands" if unsaved
          !unsaved && !report.verdict.inconclusive?
        end
        exit 1 unless decided
      end

      private def self.probe_confirm_refusal(target : SmugglingConfirm::Target) : String
        "gori run probe confirm: not sent. This checks #{target.technique.label} on #{CLI::Output.term_safe(target.url)}.\n" \
        "#{SmugglingConfirm.consent.join('\n')}\nPass --yes to send it."
      end

      private def self.probe_confirm_run(store : Store, project : Project, target : SmugglingConfirm::Target,
                                         allow_unscoped : Bool, verify : Bool, timeout : Time::Span) : SmugglingConfirm::Report
        outbound = project_outbound(project, allow_unscoped)
        sc = outbound.check_request(target.scheme, target.host, target.path, target.port)
        if sc.blocked?
          outbound.close
          store.close
          scope_abort("gori run probe confirm", Outbound.remedy(sc, "--allow-unscoped"))
        end
        stopping = false
        Run.install_interrupt_trap("probe-confirm-interrupt", "interrupted: no more requests are sent") { stopping = true }
        fresh, held = SmugglingConfirm.senders(target, outbound, verify, Gori::HostOverrides.load(store), timeout)
        report = begin
          SmugglingConfirm.check(target, fresh, held, -> { stopping })
        ensure
          fresh.close
          held.close
          outbound.close
        end
        return report if report
        store.close
        Run.report_interrupted(0, "finding", "updated")
      end

      private def self.probe_confirm_text(id : Int64, report : SmugglingConfirm::Report, flows : Array(Int64)?) : String
        text = report.lines.join('\n') { |line| CLI::Output.term_safe(line) }
        return text unless flows && (severity = report.verdict.severity)
        text += " Finding ##{id} is now #{severity.label}"
        text += ", proved by flows #{flows.join(" and ") { |f| "##{f}" }}" unless flows.empty?
        "#{text}."
      end

      private def self.cmd_probe_delete(args : Array(String)) : Nil
        proj = ProjectFlags.new
        all = false
        yes = false
        format = :text

        positional = one_positional_list(args, "gori run probe delete", "<id>") do |p|
          p.banner = "Usage: gori run probe delete <id> | --all --yes\n\n" \
                     "Delete <id>: also SUPPRESSES that (code, host) pair so the next scan does not\n" \
                     "immediately re-add it — prefer `probe dismiss` when you only want it out of\n" \
                     "the default lens.\n" \
                     "Delete --all: wipes every finding AND every suppression, so a rescan\n" \
                     "re-discovers everything. Needs --yes."
          project_options(p, proj, "write")
          p.on("--all", "Delete EVERY probe finding AND every suppression in the project") { all = true }
          p.on("--yes", "Required with --all (there is no interactive prompt here)") { yes = true }
          format_flag(p, [:text, :json], %(Output: text (default) | json — {"ok":true,"deleted":true,"id":…} ) +
                                         %((--all: "count":N), or the NOT_FOUND failure object)) { |f| format = f }
        end

        id = parse_probe_issue_id(positional.first?, "gori run probe delete")
        abort "gori run probe delete: pass <id> or --all" if id.nil? && !all
        abort "gori run probe delete: <id> and --all are mutually exclusive" if id && all

        with_store(resolve_read_project(proj.name, proj.db)) do |store|
          if all
            probe_delete_all(store, yes, format)
          elsif iid = id
            issue = store.get_probe_issue(iid) || not_found_abort("gori run probe delete", "no probe finding with id #{iid}", format)
            busy_abort("gori run probe delete", "finding ##{issue.id} NOT deleted (project busy)") unless store.delete_probe_issue(issue.id)
            puts format == :json ? deleted_json("id", issue.id) : "Deleted finding ##{issue.id}."
          end
        end
      end

      # `probe delete --all`: every finding and every suppression, behind `--yes`.
      private def self.probe_delete_all(store : Store, yes : Bool, format : Symbol) : Nil
        n = store.count_probe_issues
        unless yes
          usage_abort("gori run probe delete: refusing to delete #{Gori.plural(n, "finding")} (and every suppression) without --yes", "CONFIRM_REQUIRED")
        end
        busy_abort("gori run probe delete", "NOT cleared (project busy) — every finding is still there") unless store.clear_probe_issues
        puts format == :json ? deleted_count_json(n.to_i64) : "Deleted #{Gori.plural(n, "finding")} and cleared every suppression."
      end

      # --- scan rules + mode ----------------------------------------------------------------

      private def self.cmd_probe_rules(args : Array(String)) : Nil
        case sub = args.first?
        when "enable"       then cmd_probe_rule_enabled(args[1..], true)
        when "disable"      then cmd_probe_rule_enabled(args[1..], false)
        when "add"          then cmd_probe_rule_add(args[1..])
        when "update"       then cmd_probe_rule_update(args[1..])
        when "delete", "rm" then cmd_probe_rule_delete(args[1..])
        when "list"         then cmd_probe_rules_list(args[1..])
        else
          # Same guard, same reason as cmd_issues / cmd_links — see `verb_token?`.
          # `probe rules remove my-rule` (or `disble`) listed the rules and exited 0.
          if verb_token?(sub)
            abort "gori run probe rules: unknown subcommand '#{sub}' " \
                  "(add, update, enable, disable, delete/rm, list)"
          end
          cmd_probe_rules_list(args)
        end
      end

      private def self.cmd_probe_rules_list(args : Array(String)) : Nil
        proj = ProjectFlags.new
        kind : String? = nil
        format = :text

        leftover = parse_args(args, "gori run probe rules") do |p|
          p.banner = "Usage: gori run probe rules [list] [options]\n\n" \
                     "List every scan rule — built-in passive, built-in active, and custom match\n" \
                     "rules — with whether it is enabled. A scan on ANY surface (here, the TUI, or\n" \
                     "MCP) honours this config.\n\n" \
                     "Or run with a subcommand: add, update, enable, disable, delete/rm (each takes -h)"
          project_options(p, proj, "read")
          p.on("--kind=KIND", "Only list rules of this kind (passive|active|custom)") { |v| kind = parse_rule_kind(v) }
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end
        refuse_list_leftovers(leftover, "probe rules", "add, update, enable, disable, delete/rm")

        entries, mode = with_store(resolve_read_project(proj.name, proj.db), read_only: true) do |store|
          list = Probe::RuleCatalog.load(store)
          list = list.select { |e| e.kind == kind } if kind
          {list, store.probe_mode}
        end

        if format == :json
          puts JSON.build { |j| j.array { entries.each { |e| Probe::RuleCatalog.entry_json(j, e) } } }
          return
        end
        off = entries.count { |e| !e.enabled }
        STDERR.puts "mode: #{mode.label} · #{Gori.plural(entries.size, "rule")}#{off > 0 ? " (#{off} disabled)" : ""}"
        entries.each { |e| puts CLI::Output.probe_rule_text(e) }
      end

      private def self.cmd_probe_rule_enabled(args : Array(String), enabled : Bool) : Nil
        verb = enabled ? "enable" : "disable"
        proj = ProjectFlags.new

        positional = one_positional_list(args, "gori run probe rules #{verb}", "<rule-id>") do |p|
          p.banner = "Usage: gori run probe rules #{verb} <rule-id>\n\n" \
                     "Turn a scan rule on/off for this project (ids from `probe rules`).\n" \
                     "Disabling a built-in stops NEW detections; findings it already produced stay."
          project_options(p, proj, "write")
        end

        id = positional.first? || abort("gori run probe rules #{verb}: <rule-id> is required (see `gori run probe rules`)")
        with_store(resolve_read_project(proj.name, proj.db)) do |store|
          entry = Probe::RuleCatalog.load(store).find { |e| e.id == id } ||
                  not_found_abort("gori run probe rules #{verb}", "no scan rule with id '#{id}' (see `gori run probe rules`)")
          # Both writers now answer whether the toggle COMMITTED, so this stops claiming a
          # scan rule was muted (or unmuted) over a busy/locked project that kept the old
          # setting — the same refusal `probe dismiss` and `probe delete` already make in this
          # file. A silently-ignored `disable` leaves a rule firing on every later scan; a
          # silently-ignored `enable` leaves a class of finding switched off.
          ok =
            if entry.kind == "custom"
              abort "gori run probe rules #{verb}: '#{id}' is a GLOBAL custom rule (stored in settings.json, shared across projects) — it cannot be toggled per project" if entry.scope == "global"
              row_id = probe_custom_row_id(id) || abort("gori run probe rules #{verb}: malformed custom rule id '#{id}'")
              if enabled && (row = store.probe_custom_rules.find { |r| r.id == row_id }) && Probe::CustomRule.inert?(row.side, row.region, row.kind)
                abort "gori run probe rules #{verb}: '#{id}' uses a side/region/kind this gori does not know (#{row.side}/#{row.region}/#{row.kind}) — it is inert and cannot be enabled"
              end
              store.set_probe_custom_rule_enabled(row_id, enabled)
            else
              store.set_probe_rule_enabled(id, enabled)
            end
          busy_abort("gori run probe rules #{verb}", "NOT applied (project busy) — rule '#{id}' is unchanged") unless ok
          puts "Rule '#{id}' is now #{enabled ? "enabled" : "disabled"}."
        end
      end

      # Last-flag-wins would store a regex as a command every scan then runs, or the reverse.
      private def self.probe_rule_match_kind(regex : Bool, exec : Bool) : String
        abort "gori run probe rules add: --regex and --exec are mutually exclusive" if regex && exec
        regex ? "regex" : exec ? "exec" : "string"
      end

      private def self.cmd_probe_rule_add(args : Array(String)) : Nil
        proj = ProjectFlags.new
        title : String? = nil
        pattern : String? = nil
        description = ""
        side = "response"
        region = "body"
        regex_flag = exec_flag = false
        sev_s = "info"
        format = :text

        parse_no_positionals(args, "gori run probe rules add",
          "pass the rule as --title TEXT and --pattern P — quote them, a value with spaces is one argument") do |p|
          p.banner = "Usage: gori run probe rules add --title=T --pattern=P [options]\n\n" \
                     "Add a PROJECT custom match rule: a string or regex tested against one region\n" \
                     "of every captured flow, emitting a finding on a hit."
          project_options(p, proj, "write")
          p.on("-tTITLE", "--title=TITLE", "Rule name, shown as the finding title (required)") { |v| title = v }
          p.on("-pPATTERN", "--pattern=PATTERN", "String to look for, a regex with --regex, or a command with --exec (required)") { |v| pattern = v }
          p.on("--description=TEXT", "What the rule is for") { |v| description = v }
          p.on("--side=SIDE", "request|response (default response)") { |v| side = v.strip.downcase }
          p.on("--region=REGION", "whole|header|body (default body)") { |v| region = v.strip.downcase }
          p.on("--regex", "Treat --pattern as a regex instead of a literal string") { regex_flag = true }
          p.on("--exec", "Treat --pattern as a COMMAND: the region goes to it on stdin, exit 0 = " \
                         "match, stdout = evidence. Run with no shell and with your own privileges") { exec_flag = true }
          p.on("-sSEVERITY", "--severity=SEVERITY", "info|low|medium|high|critical (default info)") { |v| sev_s = v }
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end

        match_kind = probe_rule_match_kind(regex_flag, exec_flag)
        t = title
        abort "gori run probe rules add: --title is required" if t.nil? || t.blank?
        pat = pattern
        abort "gori run probe rules add: --pattern is required" if pat.nil? || pat.blank?
        if err = probe_rule_shape_error(side, region, match_kind, pat)
          abort "gori run probe rules add: #{err}"
        end
        severity = Store::Severity.parse?(sev_s.strip) || abort("gori run probe rules add: invalid --severity '#{sev_s}' (info|low|medium|high|critical)")

        with_store(resolve_read_project(proj.name, proj.db)) do |store|
          id = store.insert_probe_custom_rule(t, description, side, region, match_kind, pat, severity)
          busy_abort("gori run probe rules add", "failed to persist the rule (store busy or unwritable)") if id == 0
          puts probe_rule_added_output(store, id, format)
        end
      end

      # Why a custom rule's side/region/kind/pattern cannot be saved, or nil — `add`'s and
      # `update`'s checks, against the `Probe::CustomRule` sets and `valid_pattern?` MCP's
      # `create_probe_rule`/`update_probe_rule` judge with.
      private def self.probe_rule_shape_error(side : String, region : String, kind : String, pattern : String) : String?
        return "invalid --side '#{side}' (#{Probe::CustomRule::SIDES.join("|")})" unless Probe::CustomRule::SIDES.includes?(side)
        return "invalid --region '#{region}' (#{Probe::CustomRule::REGIONS.join("|")})" unless Probe::CustomRule::REGIONS.includes?(region)
        # A regex PCRE rejects would match nothing forever while reporting the rule saved fine.
        return nil if Probe::CustomRule.valid_pattern?(pattern, kind)
        return "invalid regex --pattern (PCRE rejected it#{SafeRegexp.compile_error(pattern).try { |m| ": #{m}" }})" unless kind == "exec"
        "--pattern is the command to run for --exec and it does not tokenize " \
        "(it is exec'd directly — there is no shell, so quote arguments, not pipelines)"
      end

      # `probe rules update`'s flags. nil = not given, so the rule keeps its value.
      class ProbeRuleUpdateFlags
        property title : String? = nil
        property pattern : String? = nil
        property description : String? = nil
        property side : String? = nil
        property region : String? = nil
        property match_kind : String? = nil
        property severity : String? = nil

        # `--string`/`--regex`/`--exec` are one setting: two that disagree are refused.
        def kind=(v : String) : Nil
          if (k = @match_kind) && k != v
            abort "gori run probe rules update: --string, --regex and --exec are mutually exclusive"
          end
          @match_kind = v
        end
      end

      # The rule `probe rules update` writes — each given flag over `prev`'s field — or the
      # refusal (without the prefix). Public so a spec can pin it: the command ends in `abort`.
      def self.probe_rule_update(f : ProbeRuleUpdateFlags, prev : Store::ProbeCustomRule) : Store::ProbeCustomRule | String
        if [f.title, f.pattern, f.description, f.side, f.region, f.match_kind, f.severity].all?(Nil)
          return "nothing to change — pass --title, --pattern, --description, --side, --region, " \
                 "--string/--regex/--exec or --severity"
        end
        if blank = Probe::CustomRule.blank_update_field(f.title, f.pattern)
          return "--#{blank} must not be blank (omit it to keep the current #{blank})"
        end
        side = f.side.try(&.strip.downcase) || prev.side
        region = f.region.try(&.strip.downcase) || prev.region
        kind = f.match_kind || prev.kind
        pattern = f.pattern || prev.pattern
        if err = probe_rule_shape_error(side, region, kind, pattern)
          return err
        end
        severity = prev.severity
        if s = f.severity
          severity = Store::Severity.parse?(s.strip) || return "invalid --severity '#{s}' (info|low|medium|high|critical)"
        end
        Store::ProbeCustomRule.new(prev.id, f.title || prev.title, f.description || prev.description,
          side, region, kind, pattern, severity, prev.enabled?)
      end

      # `gori run probe rules update <custom-rule-id>`: edit a project custom rule in place —
      # the headless `update_probe_rule`. A flag left out keeps the stored value.
      private def self.cmd_probe_rule_update(args : Array(String)) : Nil
        cmd = "gori run probe rules update"
        proj = ProjectFlags.new
        f = ProbeRuleUpdateFlags.new

        positional = one_positional_list(args, cmd, "<custom-rule-id>") do |p|
          p.banner = "Usage: #{cmd} <custom-rule-id> [options]\n\n" \
                     "Edit a project custom rule in place. A flag left out keeps the stored value."
          project_options(p, proj, "write")
          p.on("-tTITLE", "--title=TITLE", "New rule name") { |v| f.title = v }
          p.on("-pPATTERN", "--pattern=PATTERN", "New string, regex or command") { |v| f.pattern = v }
          p.on("--description=TEXT", "What the rule is for ('' clears it)") { |v| f.description = v }
          p.on("--side=SIDE", "request|response") { |v| f.side = v }
          p.on("--region=REGION", "whole|header|body") { |v| f.region = v }
          p.on("--string", "Treat --pattern as a literal string") { f.kind = "string" }
          p.on("--regex", "Treat --pattern as a regex") { f.kind = "regex" }
          p.on("--exec", "Treat --pattern as a COMMAND (see `probe rules add --help`)") { f.kind = "exec" }
          p.on("-sSEVERITY", "--severity=SEVERITY", "info|low|medium|high|critical") { |v| f.severity = v }
        end

        id = positional.first? || abort("#{cmd}: <custom-rule-id> is required (see `gori run probe rules`)")
        row_id = probe_custom_row_id(id) ||
                 abort("#{cmd}: '#{id}' is not a project custom rule (only project custom rules are editable)")
        with_store(resolve_read_project(proj.name, proj.db)) do |store|
          prev = store.probe_custom_rules.find { |r| r.id == row_id } || not_found_abort(cmd, "no custom rule with id '#{id}'", store: store)
          r = probe_rule_update(f, prev)
          abort_closing(store, "#{cmd}: #{r}") if r.is_a?(String)
          unless store.update_probe_custom_rule(row_id, r.title, r.description, r.side, r.region, r.kind, r.pattern, r.severity)
            busy_abort(cmd, "custom rule '#{id}' NOT updated (project busy) — it keeps its previous pattern", store)
          end
          puts "Custom rule '#{id}' updated."
        end
      end

      # What `probe rules add` prints once the insert committed. `--format json` (#1117) is the
      # rule's `probe rules --format json` entry, through the same `RuleCatalog.entry_json` and
      # read back through the listing's own `RuleCatalog.load`. So `id` is the rule's CODE
      # (`custom_p_7`), not the bare row number: that is the id the listing prints and every
      # sibling verb takes (`probe rules disable custom_p_7`), and the bare number is refused
      # there. A rule a peer removed in that instant has no entry, and the command refuses
      # rather than print one the listing never shows.
      private def self.probe_rule_added_output(store : Store, id : Int64, format : Symbol) : String
        code = "custom_p_#{id}"
        return "Custom rule '#{code}' created." unless format == :json
        entry = Probe::RuleCatalog.load(store).find { |e| e.id == code } ||
                not_found_abort("gori run probe rules add", "rule '#{code}' was created, but it was gone before it could be read back", store: store)
        JSON.build { |j| Probe::RuleCatalog.entry_json(j, entry) }
      end

      private def self.cmd_probe_rule_delete(args : Array(String)) : Nil
        proj = ProjectFlags.new
        format = :text

        positional = one_positional_list(args, "gori run probe rules delete", "<custom-rule-id>") do |p|
          p.banner = "Usage: gori run probe rules delete <custom-rule-id>\n\n" \
                     "Delete a project custom rule. A built-in can only be DISABLED, never deleted."
          yes_flag(p)
          project_options(p, proj, "write")
          format_flag(p, [:text, :json], delete_format_help) { |f| format = f }
        end

        id = positional.first? || abort("gori run probe rules delete: <custom-rule-id> is required")
        row_id = probe_custom_row_id(id) || abort("gori run probe rules delete: #{probe_rule_delete_refusal(id)}")

        with_store(resolve_read_project(proj.name, proj.db)) do |store|
          unless store.probe_custom_rules.any? { |r| r.id == row_id }
            not_found_abort("gori run probe rules delete", "no custom rule with id '#{id}'", format, store)
          end
          busy_abort("gori run probe rules delete", "custom rule '#{id}' NOT deleted (project busy)") unless store.delete_probe_custom_rule(row_id)
          puts format == :json ? deleted_json("id", id) : "Custom rule '#{id}' deleted."
        end
      end

      private def self.cmd_probe_mode(args : Array(String)) : Nil
        db_path : String? = nil
        project_name : String? = nil
        modes = Probe::Mode.values.map(&.label)

        positional = one_positional_list(args, "gori run probe mode", "<mode>") do |p|
          p.banner = "Usage: gori run probe mode [#{modes.join("|")}]\n\n" \
                     "Get (no argument) or set the project's scan mode:\n" \
                     "  off         no analysis at all\n" \
                     "  passive     zero-request checks on captured traffic (default)\n" \
                     "  active      passive plus light-touch probes that SEND requests to\n" \
                     "              scope-included targets\n" \
                     "  aggressive  active with raised caps, wider bypass sets, and UNSAFE\n" \
                     "              methods (POST/PUT/PATCH/DELETE) — authorized targets only\n\n" \
                     "This arms the AUTOMATIC pipeline for live captures, not just one scan."
          p.on("--project=NAME", "Project to read/write (#{DEFAULT_PROJECT_HELP})") { |v| project_name = once(project_name, v, "--project") }
          p.on("--db=PATH", "Explicit SQLite db file") { |v| db_path = once(db_path, v, "--db") }
        end

        want = positional.first?.try(&.strip.downcase)
        # Mode.from_setting silently falls back to Passive on an unknown label — that would
        # report success for a typo, so validate against the labels first.
        abort "gori run probe mode: invalid mode '#{want}' (#{modes.join("|")})" if want && !modes.includes?(want)

        with_store(resolve_read_project(project_name, db_path), read_only: want.nil?) do |store|
          if w = want
            mode = Probe::Mode.from_setting(w)
            store.set_probe_mode(mode) || busy_abort("gori run probe mode", "project is busy (write did not commit) — try again", store)
            puts "Scan mode set to #{mode.label}."
          else
            puts store.probe_mode.label
          end
        end
      end

      private def self.parse_rule_kind(v : String) : String
        k = v.strip.downcase
        %w[passive active custom].includes?(k) ? k : abort("gori run probe rules: invalid --kind '#{v}' (passive|active|custom)")
      end

      # Why `rules delete` cannot take a non-project-custom id. Only a real built-in is pointed
      # at `disable`: an unknown id sent there just fails a second time.
      def self.probe_rule_delete_refusal(id : String) : String
        if Probe::RuleCatalog.builtin?(id)
          "'#{id}' is a built-in rule — it can only be disabled (`gori run probe rules disable #{id}`)"
        elsif id.starts_with?("custom_g_")
          "'#{id}' is a global custom rule (settings.json), not this project's"
        else
          "no project custom rule with id '#{id}' (see `gori run probe rules`)"
        end
      end

      # "custom_p_12" → 12. nil for a built-in id or a GLOBAL custom rule ("custom_g_…"),
      # neither of which is a project DB row.
      private def self.probe_custom_row_id(id : String) : Int64?
        return nil unless id.starts_with?("custom_p_")
        id[9..].to_i64?
      end

      private def self.parse_probe_issue_id(v : String?, ctx : String) : Int64?
        return nil unless v
        id_value(v) || abort("#{ctx}: invalid finding id #{v.inspect} (expected an integer — see `gori run probe issues`)")
      end

      # A live progress callback for Probe::Scan (an in-place "scanned i/n flows" meter,
      # throttled to every 64th flow), or nil when STDERR isn't a TTY.
      private def self.probe_progress_meter(meter : Bool) : Proc(Int32, Int32, Nil)?
        return nil unless meter
        ->(i : Int32, n : Int32) do
          if (i & 0x3F) == 0
            STDERR.print "\r[probe] scanned #{i + 1}/#{n} flows"
            STDERR.flush
          end
          nil
        end
      end

      # A malformed QL query can be arbitrarily large (a raw regex term, say) — don't dump
      # the whole thing into an error message. Keep enough to identify the query, not replay it.
      QUERY_ECHO_LIMIT = 200

      private def self.truncate_query(q : String?) : String?
        return q unless q && q.size > QUERY_ECHO_LIMIT
        "#{q[0, QUERY_ECHO_LIMIT]}…"
      end

      private def self.parse_probe_concurrency(v : String) : Int32
        n = parse_count(v, "--concurrency")
        max = Settings::PROBE_CONCURRENCY_MAX
        usage_abort "gori run probe: --concurrency takes at most #{max} hosts, not #{n}" if n > max
        n
      end

      private def self.parse_severity(v : String, flag : String = "--severity") : Store::Severity
        Store::Severity.parse?(v) || abort "gori run probe: invalid #{flag} '#{v}' (info|low|medium|high|critical)"
      end

      private def self.parse_probe_category(v : String) : String
        d = v.downcase
        PROBE_CATEGORIES.includes?(d) ? d : abort("gori run probe: invalid --category '#{v}' (#{PROBE_CATEGORIES.join("|")})")
      end
    end
  end
end
