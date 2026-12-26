require "json"
require "../../ql"
require "../../scope"
require "../../probe"
require "../../smuggling_confirm"
require "../../plural"

module Gori
  module MCP
    class Tools
      # Active mode sends real requests per flow inline (unlike the async fuzz/mine jobs),
      # so cap how many flows an active scan touches. Passive mode is request-free and uncapped.
      PROBE_ACTIVE_MAX_FLOWS = 500

      # How `list_probe_rules{kind}` narrows the catalog: the two built-in families plus the
      # operator's own. Not a Probe enum — `RuleCatalog` stores this as a plain string per
      # entry — so the list lives here, read by the reader's refusal AND by the schema.
      PROBE_RULE_KINDS = %w[passive active custom]

      PROBE_SCAN_LIMIT = PageLimit.new(200, 2000)

      # How many of a finding's affected URLs a probe_scan / probe_issues row lists, beside the
      # full `affected_count`. The store keeps up to PROBE_AFFECTED_CAP per finding, and on a
      # wide capture those lists were 86% of a reply that filled REPLY_ROWS_BUDGET at 20 of 50
      # findings; the agent asks for the rest of one finding's URLs by raising this.
      PROBE_AFFECTED_LIMIT = PageLimit.new(5, Store::PROBE_AFFECTED_CAP)

      # probe_scan — the MCP surface for the Probe scanner (parity with `gori run probe`).
      # PASSIVE by default (zero outbound requests): scans captured History flows (optional
      # QL filter) + Repeater tabs and returns grouped issues. active:true also runs the
      # light-touch active checks that SEND requests — gated on write access AND project scope
      # (the same two-layer `Gori::Outbound` model as the CLI/TUI: an allowlist filter per flow
      # + a per-send Sandbox/exclude hard block inside the sender).
      @[Tool("probe_scan", read_only: false, env_refresh: true, permission: "write", feature: "probe")]
      private def probe_scan(h) : Result
        dropped = [] of String
        filter = probe_scan_filter(h, dropped)
        return filter if filter.is_a?(Result)

        if e = bad_severity(str(h, "severity"))
          return e
        end
        category = probe_scan_category(h)
        return category if category.is_a?(Result)

        active = bool_arg(h, "active", false)
        if refusal = probe_active_widening(active, dropped)
          return refusal
        end
        # Read up here, not in the result expression it feeds. `limit` only trims the REPORT,
        # so reading it last looked free — until an unreadable value became a refusal, at which
        # point `probe_scan{active:true, limit:"all"}` sent the whole active scan at the target
        # and then threw every detection away with an argument error. Same rule as
        # `send_request`'s `max_body_bytes` and `minimize_repeater`'s `apply`.
        limit = clamp(optional_int_arg(h, "limit"), PROBE_SCAN_LIMIT)
        affected_limit = clamp(optional_int_arg(h, "affected_limit"), PROBE_AFFECTED_LIMIT)
        allow_unscoped = bool_arg(h, "allow_unscoped", false)
        # --aggressive implies unsafe (it also raises caps + widens bypass sets).
        aggressive = bool_arg(h, "aggressive", false)
        unsafe = bool_arg(h, "unsafe", false) || aggressive
        gate = probe_active_gate(active, allow_unscoped)
        return gate if gate.is_a?(Result)
        scope, scope_configured = gate
        # Refused up here, before a single flow is read, for the reason `limit` is read up
        # here: a scan that ran and was then refused its write would have spent the work (and,
        # under active:true, the sends) for nothing.
        persist = probe_persist_arg(h)
        return persist if persist.is_a?(Result)

        concurrency = clamp(optional_int_arg(h, "concurrency"), Settings.probe_concurrency, Settings::PROBE_CONCURRENCY_MAX)

        opts = Probe::Active::Options.new(allow_unsafe: unsafe, aggressive: aggressive)
        ids = probe_flow_ids(filter)
        # Cap only the ACTIVE sends (network volume); the request-free PASSIVE scan always
        # covers every flow. (An earlier version truncated `ids`, which silently dropped
        # passive coverage of the newest flows under active:true.)
        # A scan SKIPS an item that blows up rather than losing the batch; count the skips so the
        # agent can tell an incomplete result from a clean one (surfaced as `scan_errors`).
        scan_errors = 0
        # The budget is built here so `capped` can report whether it actually STOPPED a send,
        # rather than guessing from the pre-filter id count — see `Scan::Budget#exhausted?`.
        budget = Probe::Scan::Budget.new(active ? PROBE_ACTIVE_MAX_FLOWS : nil)
        # `insecure` is the ACTIVE path's `gori run probe -k`: a lab / staging origin with a
        # self-signed certificate is the ordinary case for a scan, and without this the active
        # checks simply failed there with a TLS error that named nothing actionable.
        verify_upstream = !bool_arg(h, "insecure", false) && @verify_upstream
        # Loaded HERE and handed to the scan, rather than letting `scan_all` load its own: the
        # out-of-band notice below has to describe the run that actually happened, and a config
        # read a second time could disagree with it (a rule toggled between the two reads, or a
        # busy store making only one of them `degraded`).
        rules = Probe::Scan::RuleConfig.load(store)
        # `stop:` is what makes a cancelled call stop SENDING (#1103). An active scan is the
        # one tool here whose runaway cost is a third party's server, and a cancel used to buy
        # only silence: the client stopped waiting and up to PROBE_ACTIVE_MAX_FLOWS flows of
        # real probes went out anyway. Polled between flows, so the bound is "at most one more
        # flow's probes" on each host at work. Nothing is written mid-scan, so a stopped scan leaves no partial
        # state to reconcile — and it is owed no response, so there is no partial report to
        # shape either.
        coverage = Probe::Active::Coverage.new if active
        found, repeater_n = Probe::Scan.scan_all(store, ids, active: active, verify_upstream: verify_upstream,
          scope: scope, allow_unscoped: allow_unscoped, opts: opts, active_budget: budget, rules: rules,
          stop: cancel_signal, persist: persist, coverage: coverage, concurrency: concurrency,
          on_error: ->(_where : String, _ex : Exception) { scan_errors += 1; nil })
        capped = budget.exhausted?

        groups = probe_filter_groups(found, severity_from(str(h, "severity")), category.as(String?))
        groups = probe_scope_lens(groups, scope) if bool_arg(h, "in_scope", false)
        Result.new(probe_scan_json(groups, ids.size, repeater_n, active, allow_unscoped,
          scope_configured, capped, unsafe, aggressive, limit, affected_limit, scan_errors,
          oob_inert: oob_inert_rules(store, rules, active), persist: persist, dropped: dropped, coverage: coverage,
          query: str(h, "query")))
      end

      # None once the call is cancelled: `scan_all` stops on the same signal, and the report says so.
      private def probe_flow_ids(filter : QL::Filter?) : Array(Int64)
        Probe::Scan.flow_ids(store, filter, read_control)
      rescue ex : Store::QueryCancelled
        raise ex unless cancelled?
        [] of Int64
      end

      # `in_scope` narrows the REPORT to in-scope hosts — the same host-level lens the TUI Probe
      # tab applies, independent of `active`/`allow_unscoped` which gate what gets SENT.
      # Everything was still scanned. `scope` from the gate is nil on a passive scan, so it is
      # loaded here then. Empty result when no scope rules are configured.
      private def probe_scope_lens(groups : Array(Probe::Group), scope : Scope?) : Array(Probe::Group)
        lens = scope || Scope.load(store)
        groups.select { |g| lens.host_in_scope?(g.host) }
      end

      # `persist:true`'s writer, nil for a report-only scan, or the --read-only refusal.
      private def probe_persist_arg(h) : Probe::Scan::Persist? | Result
        return nil unless bool_arg(h, "persist", false)
        return Probe::Scan::Persist.new if @allow_actions
        err("persist:true writes the findings into the project (disabled by gori mcp --read-only); " \
            "drop persist for a report-only scan", "TOOL_DISABLED", field: "persist")
      end

      # The enabled out-of-band rule ids this scan could NOT plant a payload for, or an empty
      # list. An OOB rule closes its loop through a third-party interaction server rather than
      # on the sending socket, so it needs an `oast_sessions` row to mint against
      # (`Probe::OutOfBand::StoreMinter`); with none it plans nothing, sends nothing and finds
      # nothing — and an agent reading an empty `issues` array records "no blind SSRF" for a
      # check that never ran.
      #
      # `gori run probe` prints this as a notice and the TUI's Rules sub-tab badges it as
      # "needs OAST". MCP was the one surface that stayed silent, and it is the surface where a
      # clean-looking result is believed without a human reading the run. It joins
      # `scan_errors` and `active_flows_capped` for the same reason: all three say the coverage
      # was narrower than the empty result suggests.
      #
      # `available?` rather than `oast_sessions.empty?` — the same call `Scan.with_oob` makes,
      # so this cannot claim a plant the scan could not perform (a row whose kind no longer
      # parses is not a session either). Silent on a passive run (nothing plants), on a rule the
      # operator switched OFF, and under a degraded config (which skips ACTIVE wholesale and
      # reports that instead) — the same three gates the CLI's notice uses.
      private def oob_inert_rules(store : Store, rules : Probe::Scan::RuleConfig,
                                  active : Bool) : Array(String)
        return [] of String if !active || rules.degraded || Probe::OutOfBand.available?(store)
        Probe::OOB_RULE_IDS.select { |id| Probe.rule_enabled?(id, rules.disabled) }
      end

      # --- persisted probe issues + triage (parity with the TUI Probe tab) -------------------
      #
      # probe_scan is a STATELESS rescan; these read and mutate the `probe_issues` table the
      # live Analyzer fills — the same rows a human triages in the TUI. Without them an agent
      # could produce findings (probe_scan, send_request) but never dismiss or promote one.

      PROBE_ISSUES_LIMIT = PageLimit.new(100, 500)

      # probe_issues — list persisted findings. Defaults to OPEN only, mirroring the TUI's
      # default open-only lens; include_closed:true is the `a` toggle.
      @[Tool("probe_issues", feature: "probe")]
      private def probe_issues(h) : Result
        if e = bad_severity(str(h, "severity"))
          return e
        end
        category = probe_scan_category(h)
        return category if category.is_a?(Result)

        include_closed = bool_arg(h, "include_closed", false)
        pg = page_args(h, PROBE_ISSUES_LIMIT)
        affected_limit = clamp(optional_int_arg(h, "affected_limit"), PROBE_AFFECTED_LIMIT)
        # Page and total in SQL. This used to read EVERY matching row, filter `status.open?`
        # in Crystal (parsing each row's `affected` JSON on the way), and then slice a hundred
        # out of it — so answering a default `probe_issues` call on a wide crawl materialised
        # hundreds of thousands of rows to return 100. The emitted fields are unchanged: the
        # `total`/`has_more` contract this tool already published is exactly what makes the
        # bounded read safe here.
        page, total = store.probe_issues_page(
          category.as(String?), str(h, "host").try(&.strip).presence,
          severity_from(str(h, "severity")),
          open_only: !include_closed, limit: pg.limit, offset: pg.offset)
        parts, codes = fit_probe_rows(page) do |rj, i|
          Probe.issue_json(rj, i, affected_limit: affected_limit, rule_text: false)
        end
        cut = parts.size < page.size
        page = page.first(parts.size)
        Result.new(JSON.build do |j|
          j.object do
            j.field("issues") { raw_rows(j, parts) }
            j.field("codes") { j.raw codes }
            emit_page(j, pg, page.size, total, cut: cut)
            j.field "include_closed", include_closed
          end
        end)
      end

      # probe_dismiss — mute a finding. Either one `id` (toggles dismissed ⇄ open, same rule as
      # the TUI's `c`), or a bulk `code`/`host` mute of every OPEN issue sharing it.
      @[Tool("probe_dismiss", gated: true, agent_action: true, permission: "write", open_world: false, feature: "probe")]
      private def probe_dismiss(h) : Result
        code = str(h, "code").try(&.strip).presence
        host = str(h, "host").try(&.strip).presence
        id = int(h, "id")
        return Result.new(id_error(h, "id"), is_error: true) if id.nil? && present?(h, "id")

        selectors = [id, code, host].count { |v| !v.nil? }
        if selectors != 1
          return err("pass exactly one of 'id' (single issue), 'code' (bulk by check code), or 'host' (bulk by host)",
            "INVALID_ARGUMENT", field: "id")
        end

        if code
          n = store.open_probe_issue_count(code: code)
          return busy("dismiss NOT applied (store busy or unwritable); the findings are unchanged") unless store.dismiss_probe_by_code(code)
          return Result.new({"dismissed" => n, "code" => code}.to_json)
        end
        if host
          n = store.open_probe_issue_count(host: host)
          return busy("dismiss NOT applied (store busy or unwritable); the findings are unchanged") unless store.dismiss_probe_by_host(host)
          return Result.new({"dismissed" => n, "host" => host}.to_json)
        end

        # The selector count above guarantees `id` is the one that was given.
        return err("pass exactly one of 'id', 'code', or 'host'", "INVALID_ARGUMENT", field: "id") unless id
        issue = store.get_probe_issue(id)
        return not_found("no probe issue with id #{id}") unless issue
        landed = Probe::Triage.toggle_dismiss(store, issue)
        return busy("dismiss NOT applied (store busy or unwritable); finding #{id} is unchanged") if landed == issue.status
        Result.new({"id" => issue.id, "status" => landed.label}.to_json)
      end

      # probe_promote — turn a machine finding into a human-confirmed Issue (the Issues report).
      @[Tool("probe_promote", gated: true, agent_action: true, permission: "write", open_world: false, feature: "probe")]
      private def probe_promote(h) : Result
        id = required_id(h, "id")
        issue = store.get_probe_issue(id)
        return not_found("no probe issue with id #{id}") unless issue
        res = Probe::Triage.promote(store, issue)
        case res.outcome
        in Probe::Triage::Outcome::AlreadyPromoted
          # The desired end state already holds, so not an error — but say so rather than
          # reporting a promotion that did not happen.
          reply = {"id" => issue.id, "promoted" => false, "reason" => "already promoted to an issue"} of String => String | Int64 | Bool
          res.issue_id.try { |i| reply["issue_id"] = i }
          Result.new(reply.to_json)
        in Probe::Triage::Outcome::Failed
          # Nothing was written. This IS an error: unlike AlreadyPromoted, retrying is correct.
          busy("probe finding #{issue.id} NOT promoted (store busy or unwritable); it is unchanged")
        in Probe::Triage::Outcome::Promoted
          Result.new({"id" => issue.id, "promoted" => true, "issue_id" => res.issue_id}.to_json)
        end
      end

      # probe_confirm — whom a request smuggling finding reaches (`SmugglingConfirm`), the twin of
      # the TUI's Confirm smuggling… card and `gori run probe confirm`.
      @[Tool("probe_confirm", gated: true, agent_action: true, requires: ["probe_issues"], permission: "send", feature: "probe")]
      private def probe_confirm(h) : Result
        id = required_id(h, "id")
        issue = store.get_probe_issue(id)
        return not_found("no probe issue with id #{id}") unless issue
        target = SmugglingConfirm.target_for(store, issue, str(h, "path") || "/")
        return err("finding #{id} cannot be checked: #{target}", "INVALID_ARGUMENT", field: "id") if target.is_a?(String)
        unless bool_arg(h, "confirm", false)
          return err("not sent: this checks #{target.technique.label} on #{Serialize.text(target.url)}. " \
                     "#{SmugglingConfirm.consent.join(' ')} Pass confirm:true to send it.",
            "CONFIRM_REQUIRED", field: "confirm")
        end
        save = bool_arg(h, "save", true)
        ob = outbound(bool_arg(h, "allow_unscoped", false))
        begin
          sc = ob.check_request(target.scheme, target.host, target.path, target.port)
          return scope_blocked(sc) if sc.blocked?
          report = run_smuggling_confirm(h, target, ob)
        ensure
          ob.close
        end
        return err("the check was stopped; nothing was saved", "INTERNAL") unless report
        if (why = report.blocked_reason) && report.sent == 0 && Outbound.budget_refusal?(why)
          return budget_refused(why)
        end
        flows = save_smuggling(issue, report) if save
        Log.info { "probe_confirm id=#{id} verdict=#{report.verdict.token} sent=#{report.sent}" }
        Result.new(JSON.build { |j| SmugglingConfirm.report_json(j, id, report, flows) })
      end

      # Not a retryable error when it could not be saved: a second run would take the same risk to
      # other users again.
      private def save_smuggling(issue : Store::ProbeIssue, report : SmugglingConfirm::Report) : Array(Int64)?
        return nil unless report.verdict.severity
        flows = SmugglingConfirm.save(store, issue, report)
        report.note = "The finding was NOT updated: it was deleted meanwhile, or the project is busy. " \
                      "Do not run the check again just to save it." unless flows
        flows
      end

      private def run_smuggling_confirm(h, target : SmugglingConfirm::Target, ob : Outbound) : SmugglingConfirm::Report?
        fresh, held = SmugglingConfirm.senders(target, ob, bool_arg(h, "verify", true) && @verify_upstream,
          HostOverrides.load(store), fuzz_timeout(h) || SmugglingConfirm::TIMEOUT)
        SmugglingConfirm.check(target, fresh, held, -> { cancelled? })
      ensure
        fresh.try(&.close)
        held.try(&.close)
      end

      # probe_delete — hard-delete one finding, or clear them all.
      #
      # The two forms behave OPPOSITELY on suppressions: deleting one finding records a
      # (code, host) suppression so the next scan does not immediately re-add it, whereas
      # all:true calls Store#clear_probe_issues, which wipes every suppression too — so a
      # rescan re-discovers everything. all:true is therefore gated on confirm:true.
      @[Tool("probe_delete", gated: true, agent_action: true, permission: "write", open_world: false, feature: "probe")]
      private def probe_delete(h) : Result
        id = int(h, "id")
        return Result.new(id_error(h, "id"), is_error: true) if id.nil? && present?(h, "id")
        all = bool_arg(h, "all", false)
        # Reject the ambiguous combination rather than silently letting `all` win — an agent
        # that sets `all` defensively alongside a specific `id` would lose the whole table.
        # (The CLI refuses the same input.)
        if all && id
          return err("pass 'id' (one finding) or all:true (clear every finding), not both",
            "INVALID_ARGUMENT", field: "all")
        end
        if all
          n = store.count_probe_issues
          unless bool_arg(h, "confirm", false)
            return err("refusing to delete #{Gori.plural(n, "finding")} without confirm:true — this also clears every hard-delete suppression, so a rescan re-discovers them",
              "CONFIRM_REQUIRED", field: "confirm", details: JSON.parse({"findings" => n}.to_json))
          end
          return busy("findings NOT cleared (store busy or unwritable); every one is still there") unless store.clear_probe_issues
          return Result.new({"deleted" => n, "all" => true, "suppressions_cleared" => true}.to_json)
        end
        return err("pass 'id' (one finding) or all:true (clear every finding)", "INVALID_ARGUMENT", field: "id") unless id
        issue = store.get_probe_issue(id)
        return not_found("no probe issue with id #{id}") unless issue
        return busy("finding NOT deleted (store busy or unwritable); it is unchanged") unless store.delete_probe_issue(id)
        Result.new({"deleted" => 1, "id" => id}.to_json)
      end

      # --- scan rules + mode (parity with the TUI Probe tab's Rules sub-tab) -----------------

      # list_probe_rules — every built-in (passive + active) and custom rule, with its enabled
      # state. The ids here are what set_probe_rule_enabled / delete_probe_rule take.
      @[Tool("list_probe_rules", feature: "probe")]
      private def list_probe_rules(h) : Result
        kind = str(h, "kind").try(&.strip.downcase).presence
        if kind && !PROBE_RULE_KINDS.includes?(kind)
          return err("invalid kind '#{kind}' (#{PROBE_RULE_KINDS.join("|")})", "INVALID_ARGUMENT", field: "kind")
        end
        entries = Probe::RuleCatalog.load(store)
        entries = entries.select { |e| e.kind == kind } if kind
        Result.new(JSON.build do |j|
          j.object do
            j.field "mode", store.probe_mode.label
            j.field("rules") { j.array { entries.each { |e| Probe::RuleCatalog.entry_json(j, e) } } }
            j.field "total", entries.size
            j.field "disabled_count", entries.count { |e| !e.enabled }
          end
        end)
      end

      # set_probe_rule_enabled — turn one rule on/off. Built-ins live in the project's
      # disabled-id set; a custom rule carries its own enabled flag (project rules only —
      # a GLOBAL custom rule lives in the user's settings.json, outside this project).
      @[Tool("set_probe_rule_enabled", gated: true, agent_action: true, permission: "write", idempotent: true, feature: "probe")]
      private def set_probe_rule_enabled(h) : Result
        id = required_str(h, "id", "(see list_probe_rules)")
        enabled = optional_bool_arg(h, "enabled")
        return err("missing required 'enabled'", "INVALID_ARGUMENT", field: "enabled") if enabled.nil?

        entry = Probe::RuleCatalog.load(store).find { |e| e.id == id }
        return not_found("no scan rule with id '#{id}' (see list_probe_rules)") unless entry

        if entry.kind == "custom"
          if entry.scope == "global"
            return err("'#{id}' is a GLOBAL custom rule (stored in settings.json, shared across projects) — it cannot be toggled per project",
              "INVALID_ARGUMENT", field: "id")
          end
          row_id = custom_rule_row_id(id)
          return err("malformed custom rule id '#{id}'", "INVALID_ARGUMENT", field: "id") unless row_id
          if enabled && (refused = custom_enable_refusal(id, row_id))
            return refused
          end
          ok = store.set_probe_custom_rule_enabled(row_id, enabled)
        else
          ok = store.set_probe_rule_enabled(id, enabled)
        end
        # Both writers report whether the toggle COMMITTED. Returning `{enabled: false}` over a
        # rolled-back batch tells an agent a scan rule is muted while it keeps firing on every
        # later scan — the same refusal the CLI twin makes (cli/run/probe.cr).
        # `busy`, not a bare `err`: a rolled-back batch is transient, so the Result must carry
        # `retryable: true` the way every other PROJECT_BUSY refusal in this server does.
        return busy("scan rule '#{id}' NOT updated (store busy or unwritable); it is unchanged") unless ok
        Result.new({"id" => id, "enabled" => enabled, "kind" => entry.kind}.to_json)
      end

      # Why a project custom rule may not be switched ON: an inert row (a side/region/kind this
      # build does not know) never runs, and an exec rule needs the exec permission.
      private def custom_enable_refusal(id : String, row_id : Int64) : Result?
        row = store.probe_custom_rules.find { |r| r.id == row_id }
        return nil unless row
        if Probe::CustomRule.inert?(row.side, row.region, row.kind)
          return err("'#{id}' uses a side/region/kind this gori does not know (#{row.side}/#{row.region}/#{row.kind}) — it is inert and cannot be enabled",
            "INVALID_ARGUMENT", field: "id")
        end
        exec_refusal(row.pattern) if row.kind == "exec"
      end

      # create_probe_rule — add a PROJECT custom match rule (string/regex over one region of a
      # flow). Global rules are a settings.json concern and are not writable here.
      @[Tool("create_probe_rule", gated: true, agent_action: true, permission: "write", feature: "probe")]
      private def create_probe_rule(h) : Result
        fields = custom_rule_fields(h)
        return fields if fields.is_a?(Result)
        title, description, side, region, kind, pattern, severity = fields
        if kind == "exec" && (denied = exec_refusal(pattern))
          return denied
        end
        id = store.insert_probe_custom_rule(title, description, side, region, kind, pattern, severity)
        # `busy`, not a bare `err(…, "STORE_ERROR")`: a rolled-back write is transient (a
        # capturing peer holds SQLite's single writer slot), so the refusal has to carry
        # PROJECT_BUSY / retryable — the same contract every other create on this surface
        # (create_issue, create_rule, create_color_rule) already gives an agent's retry policy.
        return busy("failed to persist the rule (store busy or unwritable)") if id == 0
        Result.new({"id" => "custom_p_#{id}", "row_id" => id, "title" => title}.to_json)
      end

      @[Tool("update_probe_rule", gated: true, agent_action: true, permission: "write", feature: "probe")]
      private def update_probe_rule(h) : Result
        id = required_str(h, "id", "(see list_probe_rules)")
        row_id = custom_rule_row_id(id)
        return err("'#{id}' is not a project custom rule (only project custom rules are editable)",
          "INVALID_ARGUMENT", field: "id") unless row_id
        prev = store.probe_custom_rules.find { |r| r.id == row_id }
        return not_found("no custom rule with id '#{id}'") unless prev

        # Blank is refused, not read as omitted: the old rule went on scanning under a reply that
        # said it was updated. `gori run probe rules update` refuses it too.
        if blank = Probe::CustomRule.blank_update_field(str(h, "title"), str(h, "pattern"))
          return err("'#{blank}' must not be blank (omit it to keep the current #{blank})", "INVALID_ARGUMENT", field: blank)
        end
        # Partial, like every other update_* tool: an omitted field keeps its stored value
        # rather than snapping back to create's default (string / info / response / body).
        fields = custom_rule_fields(h, prev)
        return fields if fields.is_a?(Result)
        title, description, side, region, kind, pattern, severity = fields
        # ANY edit of an exec rule, not only a switch to one: its side and region choose what
        # the command is fed, and its pattern is the command. `update_rule`'s twin.
        if kind == "exec" && (denied = exec_refusal(pattern))
          return denied
        end
        # The store answers whether the edit COMMITTED, same as the `set_probe_rule_enabled`
        # twin above. Echoing the new title over a rolled-back batch tells an agent the rule
        # now carries its new pattern while every later scan still runs the OLD one — a
        # false negative it was told not to expect. `busy`, not a bare `err`: a rolled-back
        # batch is transient, so the Result carries `retryable: true`.
        unless store.update_probe_custom_rule(row_id, title, description, side, region, kind, pattern, severity)
          return busy("custom rule '#{id}' NOT updated (store busy or unwritable); it keeps its previous pattern")
        end
        Result.new({"id" => id, "title" => title}.to_json)
      end

      @[Tool("delete_probe_rule", gated: true, agent_action: true, permission: "write", open_world: false, feature: "probe")]
      private def delete_probe_rule(h) : Result
        id = required_str(h, "id", "(see list_probe_rules)")
        row_id = custom_rule_row_id(id)
        unless row_id
          # Only a real built-in is pointed at the toggle: an unknown id would just fail there too.
          return not_found("no project custom rule with id '#{id}' (see list_probe_rules)") unless Probe::RuleCatalog.builtin?(id)
          return err("'#{id}' is a built-in rule — it can only be DISABLED (set_probe_rule_enabled), never deleted",
            "INVALID_ARGUMENT", field: "id")
        end
        return not_found("no custom rule with id '#{id}'") unless store.probe_custom_rules.any? { |r| r.id == row_id }
        # Checked, like every other single-item delete on this surface (delete_color_rule,
        # delete_extract_rule, probe_delete) and like the CLI twin (cli/run/probe.cr): a
        # busy/locked store rolls the DELETE back, and reporting `{"deleted":1}` over that told
        # an agent the rule was gone while every later scan still fired it — and, because this
        # is an AGENT_ACTION_TOOLS verb, logged `delete_probe_rule ok` into the human's Activity
        # feed for a delete that never landed. `busy`, so the refusal is retryable.
        return busy("custom rule '#{id}' NOT deleted (store busy or unwritable); it is unchanged") unless store.delete_probe_custom_rule(row_id)
        Result.new({"deleted" => 1, "id" => id}.to_json)
      end

      # set_probe_mode — the per-project scan mode. Raising it to active/aggressive arms the
      # AUTOMATIC probe pipeline for a live capture, so it is gated like any outbound action.
      @[Tool("set_probe_mode", gated: true, agent_action: true, permission: "write", feature: "probe")]
      private def set_probe_mode(h) : Result
        label = str(h, "mode").try(&.strip.downcase).presence
        return err("missing required 'mode' (off|passive|active|aggressive)", "INVALID_ARGUMENT", field: "mode") unless label
        # Mode.from_setting silently falls back to Passive on an unknown label — that would
        # report success for a typo, so validate against the labels first.
        valid = Probe::Mode.values.map(&.label)
        unless valid.includes?(label)
          return err("invalid mode '#{label}' (#{valid.join("|")})", "INVALID_ARGUMENT", field: "mode")
        end
        mode = Probe::Mode.from_setting(label)
        # Echoing the REQUESTED mode as fact would misreport a dropped write — and the
        # direction that matters is lowering the mode to STOP active probing, where a live
        # capture instance keeps the persisted mode and keeps sending.
        unless store.set_probe_mode(mode)
          return busy("scan mode NOT persisted (store busy or unwritable); the mode is unchanged")
        end
        Result.new({"mode" => mode.label, "scanning" => mode.scanning?,
                    "probes_actively" => mode.probes_actively?}.to_json)
      end

      # "custom_p_12" → 12. Returns nil for a built-in id or a GLOBAL custom rule ("custom_g_…"),
      # neither of which is a project DB row.
      private def custom_rule_row_id(id : String) : Int64?
        return nil unless id.starts_with?("custom_p_")
        id[9..].to_i64?
      end

      # Validate + normalize the shared create/update field set. `prev` (update) supplies every
      # omitted field; without it (create) title and pattern are required and the rest default.
      private def custom_rule_fields(h, prev : Store::ProbeCustomRule? = nil) : {String, String, String, String, String, String, Store::Severity} | Result
        title = prev ? (str(h, "title").try(&.strip).presence || prev.title) : required_str(h, "title")
        # As given: a space at either end is part of what to look for. `update_probe_rule` refused a
        # blank one already.
        pattern = str(h, "pattern") || prev.try(&.pattern) || required_str(h, "pattern")
        required_str(h, "pattern") if pattern.blank?

        spec = custom_rule_match_spec(h, pattern, prev)
        return spec if spec.is_a?(Result)
        side, region, kind = spec

        sev_s = str(h, "severity")
        if e = bad_severity(sev_s)
          return e
        end
        {title, str(h, "description").try(&.strip) || prev.try(&.description) || "", side, region, kind, pattern,
         severity_from(sev_s) || prev.try(&.severity) || Store::Severity::Info}
      end

      # The {side, region, match_kind} triple, each defaulted and checked against its allowed
      # set, plus the pattern's own compile check. Split out of custom_rule_fields to stay
      # under the cyclomatic-complexity bar.
      private def custom_rule_match_spec(h, pattern : String, prev : Store::ProbeCustomRule?) : {String, String, String} | Result
        side = (str(h, "side").try(&.strip.downcase).presence || prev.try(&.side) || "response")
        unless Probe::CustomRule::SIDES.includes?(side)
          return err("invalid side '#{side}' (#{Probe::CustomRule::SIDES.join("|")})", "INVALID_ARGUMENT", field: "side")
        end
        region = (str(h, "region").try(&.strip.downcase).presence || prev.try(&.region) || "body")
        unless Probe::CustomRule::REGIONS.includes?(region)
          return err("invalid region '#{region}' (#{Probe::CustomRule::REGIONS.join("|")})", "INVALID_ARGUMENT", field: "region")
        end
        kind = (str(h, "match_kind").try(&.strip.downcase).presence || prev.try(&.kind) || "string")
        unless Probe::CustomRule::KINDS.includes?(kind)
          return err("invalid match_kind '#{kind}' (#{Probe::CustomRule::KINDS.join("|")})", "INVALID_ARGUMENT", field: "match_kind")
        end
        # A regex that PCRE rejects would match nothing forever while reporting success (the
        # rule's own #matches? rescues to false) — refuse it here instead, the same way the
        # TUI's rule overlay validates before it saves. SafeRegexp.compile RAISES on a bad
        # pattern, it does not return nil.
        unless Probe::CustomRule.valid_pattern?(pattern, kind)
          # An `exec` rule's pattern is an argv, not a regex, so it fails for a different reason
          # and has to say so — "PCRE rejected it" about a command line sends the operator
          # looking for a regex bug in something that is not a regex.
          return err(kind == "exec" \
                              ? "'pattern' is the command to run for match_kind=exec and it does not tokenize — " \
                                "it is exec'd directly with no shell, so quote arguments, not pipelines" : "invalid regex pattern (PCRE rejected it#{SafeRegexp.compile_error(pattern).try { |m| ": #{m}" }})",
            "INVALID_ARGUMENT", field: "pattern")
        end
        {side, region, kind}
      end

      # The QL filter (History only; blank/absent → nil = scan all), or a QUERY_SYNTAX Result.
      # An active scan SENDS probes for every selected flow, so a term that was dropped — and
      # widened the selection — is refused before anything goes out. `ignored_terms` on the
      # reply would name it only after the traffic had been sent.
      private def probe_active_widening(active : Bool, dropped : Array(String)) : Result?
        return nil unless active && !dropped.empty?
        err("query term(s) #{dropped.join(", ")} cannot be used and would be dropped, widening " \
            "an ACTIVE scan to more flows than asked — fix or remove them (ql_explain shows why)",
          "QUERY_SYNTAX", field: "query")
      end

      private def probe_scan_filter(h, dropped : Array(String)) : QL::Filter? | Result
        query = str(h, "query").try(&.strip).presence
        return nil unless query
        ql_filter_or_error(h, query, dropped)
      end

      # The validated category slug (or nil), or an INVALID_ARGUMENT Result.
      private def probe_scan_category(h) : String? | Result
        category = str(h, "category").try(&.strip.downcase).presence
        return nil unless category
        return category if Probe::FILTER_CATEGORIES.includes?(category)
        err("invalid category '#{category}' (#{Probe::FILTER_CATEGORIES.join("|")})", "INVALID_ARGUMENT", field: "category")
      end

      # Resolve the scope for an active scan: {scope, scope_configured}. Passive → {nil, false}.
      # Refuses (Result) an active run without write access, or with no configured scope unless
      # allow_unscoped — every captured host would otherwise be probed. Probe::Scan turns the
      # returned scope into the `Gori::Outbound` decision its senders dial through.
      private def probe_active_gate(active : Bool, allow_unscoped : Bool) : {Scope?, Bool} | Result
        return {nil, false} unless active
        return err("active probe scan is disabled (gori mcp --read-only); pass active:false for a passive scan", "TOOL_DISABLED") unless @allow_actions
        scope = Scope.load(store)
        # Layer-1 (the Outbound ALLOWLIST gate) sends an active probe only to a scope-INCLUDED
        # flow, so with zero include rules every flow is gated out and active mode would run
        # nothing. Refuse up front (mirrors `gori run probe`'s include-count check) — an
        # excludes-only scope counts as "no includes" here, not as a configured allowlist.
        if scope.include_count == 0 && !allow_unscoped
          return err("active probe scan needs a scope INCLUDE rule#{waiver_spelling.try { |w| " (or #{w})" }}; with no include rule every active probe is gated out, so outbound requests are refused by default",
            "SCOPE_BLOCKED", field: "active", details: JSON.parse({"scope_decision" => "unscoped"}.to_json))
        end
        {scope, scope.configured?}
      end

      private def probe_filter_groups(groups : Array(Probe::Group), min_sev : Store::Severity?,
                                      category : String?) : Array(Probe::Group)
        groups = groups.select { |g| g.severity.value >= min_sev.value } if min_sev
        groups = groups.select { |g| g.category == category } if category
        groups
      end

      # `codes` in a probe_scan / probe_issues reply: each finding code's rule text — its
      # `remediation` and `cwe_name` — once per reply rather than on every row. It is the same
      # sentence on every row of a code, and was a third of a small scan's reply. A code with
      # neither (a custom rule) is left out. Rows keep `cwe`, which is short and filterable.
      private def probe_codes_json(rows : Array(Probe::Group) | Array(Store::ProbeIssue)) : String
        JSON.build do |j|
          j.object do
            rows.map(&.code).uniq!.each do |code|
              rem = Probe.remediation(code).presence
              name = Probe.cwe_name(code)
              next unless rem || name
              j.field(code) do
                j.object do
                  j.field "remediation", rem if rem
                  j.field "cwe_name", name if name
                end
              end
            end
          end
        end
      end

      # `fit_rows` for probe rows: a row is charged its code's `codes` entry too, the first time
      # that code appears, so the budget holds the rows and the table that rides with them.
      private def fit_probe_rows(rows : Array(T), & : JSON::Builder, T ->) : {Array(String), String} forall T
        budget = RowBudget.new
        seen = Set(String).new
        rows.each do |r|
          part = JSON.build { |rj| yield rj, r }
          extra = seen.includes?(r.code) ? 0 : probe_codes_json([r]).bytesize
          break unless budget.add(part, extra)
          seen << r.code
        end
        {budget.parts, probe_codes_json(rows.first(budget.parts.size))}
      end

      private def probe_scan_json(groups : Array(Probe::Group), flows_scanned : Int32, repeater_n : Int32,
                                  active : Bool, allow_unscoped : Bool, scope_configured : Bool,
                                  capped : Bool, unsafe : Bool, aggressive : Bool, limit : Int32,
                                  affected_limit : Int32, scan_errors : Int32 = 0,
                                  oob_inert : Array(String) = [] of String,
                                  persist : Probe::Scan::Persist? = nil,
                                  dropped : Array(String) = [] of String,
                                  coverage : Probe::Active::Coverage? = nil,
                                  *,
                                  query : String?) : String
        JSON.build do |j|
          j.object do
            j.field "flows_scanned", flows_scanned
            emit_ignored_terms(j, dropped, query)
            j.field "repeaters_scanned", repeater_n
            # Only present when something was skipped: coverage is INCOMPLETE, so a clean-looking
            # empty result must not be read as "nothing found".
            j.field "scan_errors", scan_errors if scan_errors > 0
            j.field "active", active
            if active
              j.field "scope_configured", scope_configured
              j.field "active_scope_gated", !allow_unscoped # per-flow include-filter applied unless bypassed
              # false: no probe got an answer, so an empty `issues` says nothing (`coverage` says why).
              coverage.try { |c| j.field "active_tested", c.answered? }
              j.field "active_flows_capped", true if capped
              j.field "active_unsafe_methods", true if unsafe # POST/PUT/PATCH/DELETE re-sent
              j.field "active_aggressive", true if aggressive # raised caps + wider bypass sets
              # The out-of-band rules that were ENABLED and still sent nothing — see
              # `oob_inert_rules`. Present only when it happened, and carrying the sentence
              # rather than only the ids: the whole hazard is a reader treating the empty
              # `issues` array as an answer about blind vulnerabilities, and a bare id list
              # invites exactly that reading.
              unless oob_inert.empty?
                j.field("out_of_band") do
                  j.object do
                    j.field "session", false
                    j.field("inert_rules") { j.array { oob_inert.each { |id| j.string id } } }
                    j.field "note", "#{oob_inert.join(", ")} #{oob_inert.size == 1 ? "is" : "are"} " \
                                    "enabled but this project has no OAST session to mint payloads " \
                                    "against, so no out-of-band probe was sent — an empty result is " \
                                    "NOT evidence that no blind (out-of-band) vulnerability exists. " \
                                    "Start a listener (oast_start with persist:true, or the TUI's " \
                                    "OAST tab) and scan again."
                  end
                end
              end
            end
            # What the scan did not establish: checks that did not run, ran narrowed, or got no
            # answer. Absent when there is nothing to say.
            if (c = coverage) && !c.empty?
              j.field("coverage") { c.to_json(j) }
            end
            j.field "issue_count", groups.size
            emit_probe_persisted(j, persist) if persist
            # Under REPLY_ROWS_BUDGET (#1649) as well as `limit`. A scan has no cursor (a second
            # call would scan, and on active:true send, again), so a cut says `truncated` and
            # `persist:true` + probe_issues is where the rest page.
            parts, codes = fit_probe_rows(groups.first(limit)) do |rj, g|
              Probe.group_json(rj, g, affected_limit: affected_limit, rule_text: false)
            end
            j.field("issues") { raw_rows(j, parts) }
            j.field("codes") { j.raw codes }
            j.field "truncated", true if groups.size > parts.size
            emit_cut(j, parts.size < {groups.size, limit}.min)
          end
        end
      end

      # What `persist:true` wrote. The report is returned whether or not the write landed — the
      # scan is the expensive half, and refusing it over a busy writer would throw it away — so
      # a failed write is a field, carrying the retry, rather than an error. Every detection is
      # written, before the severity/category/in_scope/limit lenses narrow the REPORT: those
      # shape what this call shows, and triage is a separate read (`probe_issues`).
      private def emit_probe_persisted(j : JSON::Builder, persist : Probe::Scan::Persist) : Nil
        j.field "persisted", persist.committed?
        unless persist.attempted?
          # The scan was stopped before its findings would have been written — not a busy store.
          j.field "persist_skipped", "the scan was stopped before its findings were written"
          return
        end
        j.field "persisted_detections", persist.detections if persist.committed?
        j.field "proof_flows", persist.proofs if persist.proofs > 0
        unless persist.committed?
          j.field "persist_error", "the findings were NOT written (store busy or unwritable); the report " \
                                   "below is complete — call again with persist:true to write them"
        end
      end

      # The tools/list schemas for the Probe tools, kept beside the handlers that
      # implement them. `Tools#list` composes every one of these; the action gate is applied
      # here rather than around one long block, so a new write tool cannot be added on the
      # wrong side of it by landing in the wrong place in a 1,300-line method.
      private def list_probe_tools(j : JSON::Builder) : Nil
        # Under a profile that serves the scan passive-only (`ToolFilter::RECON_WITHHELD`) the
        # description drops the active half with the arguments, or it would advertise a mode
        # the schema then refuses.
        passive_only = !@tool_filter.try(&.withheld_args("probe_scan")).nil?
        active_text =
          if passive_only
            "Served PASSIVE-only here (zero outbound requests). "
          else
            "PASSIVE by default (zero outbound requests). active:true also SENDS light-touch " \
            "checks (reflection, CORS, open redirect, CRLF, access-control bypass, traversal, " \
            "GraphQL introspection, SSTI), scope-gated. "
          end
        tool j, "probe_scan",
          "Scan captured History flows + Repeater tabs for issues. #{active_text}Returns " \
          "{flows_scanned, repeaters_scanned, issue_count, issues:[…], codes}, highest severity " \
          "first; `codes` maps a row's `code` to its remediation and cwe_name (absent when a code " \
          "has neither). Rows OMIT `cwe` when no CWE applies. Reports only unless " \
          "persist:true; probe_issues then pages what `truncated:true` left out." do |s|
          s.field "query", strprop("QL filter over History flows only (Repeater tabs are always scanned)")
          s.field "strict", boolprop("refuse a query with an invalid term (else it is dropped, BROADENING the result, and named in `ignored_terms`)")
          s.field "lenient", boolprop("free-text an unknown `field:` instead of refusing")
          s.field "active", boolprop("also SEND active checks; needs write access + a configured scope")
          s.field "severity", enumprop("only issues at/above this level", SEVERITIES)
          s.field "category", enumprop("only issues in this category", Probe::FILTER_CATEGORIES)
          s.field "in_scope", boolprop("only issues on in-scope hosts (all flows are still scanned; empty without scope rules)")
          s.field "allow_unscoped", boolprop("with active:true, run even outside — or without — a configured scope")
          s.field "unsafe", boolprop("with active:true, ALSO probe POST/PUT/PATCH/DELETE — may mutate server data")
          s.field "aggressive", boolprop("with active:true, raise caps and widen bypass sets (implies unsafe); authorized targets only")
          s.field "insecure", boolprop("with active:true, skip upstream TLS verification")
          s.field "concurrency", intprop("with active:true, hosts probed at once, one request each (default #{Settings.probe_concurrency}, max #{Settings::PROBE_CONCURRENCY_MAX})")
          s.field "limit", limitprop("max issue groups to return", PROBE_SCAN_LIMIT)
          s.field "affected_limit", limitprop("affected URLs listed per row; affected_count stops at #{Store::PROBE_AFFECTED_CAP} (affected_capped:true)", PROBE_AFFECTED_LIMIT)
          s.field "persist", boolprop("also WRITE findings to the persisted list (probe_issues), merged by (code, host); refused under --read-only. Dismissed stays dismissed; rescans raise hit_count")
        end

        tool j, "probe_issues",
          "List PERSISTED probe findings (triage state, unlike probe_scan's stateless rescan), " \
          "each with a stable `id` for probe_dismiss/probe_promote/probe_delete. Open only by " \
          "default. Returns {issues, codes, returned, offset, total, has_more}, not a bare " \
          "array; `codes` as probe_scan's." do |s|
          s.field "include_closed", boolprop("also dismissed/confirmed/resolved ones")
          s.field "severity", enumprop("only findings at/above this level", SEVERITIES)
          s.field "category", enumprop("only findings in this category", Probe::FILTER_CATEGORIES)
          s.field "host", strprop("only findings for this exact host")
          s.field "limit", limitprop("max rows", PROBE_ISSUES_LIMIT)
          s.field "offset", intprop("start row (default 0)")
          s.field "affected_limit", limitprop("affected URLs listed per row; affected_count stops at #{Store::PROBE_AFFECTED_CAP} (affected_capped:true)", PROBE_AFFECTED_LIMIT)
        end

        tool j, "list_probe_rules",
          "List every scan rule (built-in passive/active and custom) with its enabled state, " \
          "plus the project's scan `mode`. Row `id`s feed set_probe_rule_enabled / " \
          "update_probe_rule / delete_probe_rule." do |s|
          s.field "kind", enumprop("only rules of this kind", PROBE_RULE_KINDS)
        end

        return unless @allow_actions

        tool j, "probe_dismiss",
          "Mute probe findings. Pass ONE: `id` toggles one dismissed ⇄ open; `code`/`host` " \
          "bulk-mutes every OPEN finding sharing it. Reversible (include_closed:true lists " \
          "them)." do |s|
          s.field "id", intprop("probe finding id to toggle")
          s.field "code", strprop("bulk-dismiss every open finding with this check code")
          s.field "host", strprop("bulk-dismiss every open finding on this host")
          s.requires_one_of "id", "code", "host"
        end

        tool j, "probe_promote",
          "Promote a probe finding (id from probe_issues) to a confirmed Issue: severity/host " \
          "carry over, affected flows are linked as evidence, notes hold CWE, detail, rule text " \
          "and URLs. Marks the finding Confirmed; a repeat call returns {promoted: false} " \
          "rather than a duplicate." do |s|
          s.field "id", intprop("probe finding id"), required: true
        end

        tool j, "probe_confirm",
          "Test whether a REQUEST SMUGGLING finding (CL.TE, TE.CL, TE.TE, CL.0, H2.CL, H2.TE) " \
          "reaches other users: hides a GET for a missing path in a request and watches who gets " \
          "its answer, against a harmless control. `verdict`: confirmed (another connection got " \
          "it), connection_only, pipelining (not a flaw), not_reproduced (NOT proof of safety) or " \
          "inconclusive (see `note`). The first three set the finding's severity and proof flows. " \
          "ACTIVE, up to #{SmugglingConfirm::MAX_REQUESTS} requests; a real flaw can hand one other user a 404." do |s|
          s.field "id", intprop("probe finding id"), required: true
          s.field "confirm", boolprop("required: true once the operator accepts that risk")
          s.field "path", strprop("path to attack and watch (default /), when / answers like a missing page")
          s.field "save", boolprop("write the result to the finding (default true)")
          s.field "verify", boolprop("verify upstream TLS certificates (default true)")
          s.field "timeout_ms", intprop("per-request connect + idle timeout in ms (default #{SmugglingConfirm::TIMEOUT.total_milliseconds.to_i})")
          s.field "allow_unscoped", boolprop("send outside the configured scope, or when none is configured (else refused)")
        end

        tool j, "probe_delete",
          "Hard-delete probe findings. Deleting ONE also SUPPRESSES its (code, host) so " \
          "rescans skip it — probe_dismiss just hides. all:true is the OPPOSITE: wipes every " \
          "finding AND suppression; needs confirm:true, not with `id`." do |s|
          s.field "id", intprop("probe finding id to delete")
          s.field "all", boolprop("delete EVERY probe finding AND every suppression")
          s.field "confirm", boolprop("required with all:true; without it the call is refused")
          s.requires_one_of "id", "all"
        end

        tool j, "set_probe_rule_enabled",
          "Turn one scan rule on/off for this project. Disabling stops NEW detections; " \
          "existing findings stay. GLOBAL custom rules (settings.json) cannot be toggled here." do |s|
          s.field "id", strprop("rule id from list_probe_rules"), required: true
          s.field "enabled", boolprop("true to enable, false to disable"), required: true
        end

        tool j, "create_probe_rule",
          "Add a PROJECT custom match rule: a string or regex tested against one region of each " \
          "captured flow, raising a finding on a hit. A regex PCRE rejects is refused." do |s|
          s.field "title", strprop("rule name, shown as the finding title"), required: true
          s.field "pattern", strprop("string, regex (match_kind=regex) or COMMAND argv (match_kind=exec)"), required: true
          s.field "description", strprop("what the rule is for")
          s.field "side", enumprop("half of the exchange read (default response)", Probe::CustomRule::SIDES)
          s.field "region", enumprop("part of that half matched (default body)", Probe::CustomRule::REGIONS)
          s.field "match_kind", enumprop("how `pattern` is read (default string). exec RUNS A LOCAL COMMAND (argv, no shell) with the operator's privileges, refused when \"Run local commands\" is off: the region goes to stdin, exit 0 raises the finding, the first stdout line is the evidence; a spawn failure or timeout raises nothing (a warn event says so)", Probe::CustomRule::KINDS)
          s.field "severity", enumprop("severity of the raised finding (default info)", SEVERITIES)
        end

        tool j, "update_probe_rule",
          "Edit a project custom rule (fields as in create_probe_rule); an omitted field keeps " \
          "its value. Built-ins are not editable — use set_probe_rule_enabled." do |s|
          s.field "id", strprop("custom rule id from list_probe_rules (custom_p_…)"), required: true
          s.field "title", strprop("short rule name")
          s.field "pattern", strprop("string, regex or COMMAND argv (match_kind=exec)")
          s.field "description", strprop("what the rule is for")
          s.field "side", enumprop("half of the exchange read", Probe::CustomRule::SIDES)
          s.field "region", enumprop("part of that half matched", Probe::CustomRule::REGIONS)
          s.field "match_kind", enumprop("how `pattern` is read. exec RUNS A LOCAL COMMAND with the operator's privileges (see create_probe_rule)", Probe::CustomRule::KINDS)
          s.field "severity", enumprop("severity of the raised finding", SEVERITIES)
        end

        tool j, "delete_probe_rule",
          "Delete a project custom rule. A built-in can only be DISABLED." do |s|
          s.field "id", strprop("custom rule id from list_probe_rules (custom_p_…)"), required: true
        end

        tool j, "set_probe_mode",
          "Set the project's AUTOMATIC scan mode for live captures: passive = zero-request " \
          "checks (default); active = also SENDS light probes to in-scope targets; aggressive " \
          "= active with raised caps, wider bypass sets and UNSAFE methods — authorized " \
          "targets only." do |s|
          s.field "mode", enumprop("how much scanning the project does", Probe::Mode.values.map(&.label)), required: true
        end
      end
    end
  end
end
