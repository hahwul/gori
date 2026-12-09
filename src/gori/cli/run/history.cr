# `gori run history` (alias ls) and `gori run show <id>` — list / QL-query captured
# flows, and print one flow's request/response (text, json, raw bytes, or HAR).
module Gori
  module CLI
    module Run
      # Takes a leading `ls` / `list` off `positional` — the listing itself (#1625), not a search
      # for "ls" — and THEN refuses a reserved verb the dispatcher did not see first
      # (`--format=json delete 42`): `delete` is not QL, and searching for it would exit 0 with
      # the flow still on disk.
      def self.history_verb_error(positional : Array(String)) : String?
        positional.shift if positional[0]?.in?("ls", "list")
        reserved_query_verb_error(positional, "history", ["delete", "rm", "clear", "show"], "delete/rm, clear, show")
      end

      # `delete`/`clear`/`show`/`ls`/`list` are reserved as the first positional (same convention
      # as `gori run probe`); a QL query starting with one goes through --query. `ls`/`list`
      # name the default listing (#1625), as `issues list` and the top-level `ls` do. `history show
      # <id>` is the top-level `gori run show <id>`, spelled the way the History tab reads.
      @[Subcommand("history", "ls", help: [
        {"history (ls)", "List / QL-query captured flows"},
        {"history delete", "Hard-delete captured flows by id (one or more), or every match of -q QL (needs --yes)"},
        {"history clear", "Delete ALL captured flows in the project (needs --yes)"},
      ])]
      private def self.cmd_history(args : Array(String)) : Nil
        case args.first?
        when "delete", "rm" then cmd_history_delete(args[1..])
        when "clear"        then cmd_history_clear(args[1..])
        when "show"         then cmd_show(args[1..])
        else                     cmd_history_list(args)
        end
      end

      # Hard-delete captured flows: ONE by id, or EVERY flow a QL query names.
      #
      # The id form is single and explicit, so it needs no extra confirmation. The `-q` form
      # is not: the operator typed a QUERY and the set it names is whatever the store says it
      # is, which is why it requires --yes exactly as `clear` does — without it we print the
      # count and refuse, so the query can be tried before it is run.
      #
      # Neither an id nor `-q` is refused rather than treated as "all": that command is
      # `history clear --yes`, and a delete that quietly widened to the whole project because
      # an argument went missing from a script is the one failure this file must not have.
      private def self.cmd_history_delete(args : Array(String)) : Nil
        proj = ProjectFlags.new
        query : String? = nil
        yes = false
        format = :text

        # Use the same query argument rules as the listing.
        neg_terms, opt_args = prepare_query_args(args)
        positional = parse_args(opt_args, "gori run history delete") do |p|
          p.banner = "Usage: gori run history delete <id>…\n" \
                     "       gori run history delete -q QL --yes\n\n" \
                     "Hard-delete the captured flows named by id (every id must exist, or nothing is " \
                     "deleted), or every flow a QL query matches. " \
                     "This can't be undone."
          project_options(p, proj, "update")
          p.on("-qQL", "--query=QL", "Delete every flow matching this QL query (host: status:>=500 method: …)") { |v| query = once(query, v, "-q/--query") }
          p.on("--yes", "Actually delete the query's matches (required — there is no interactive prompt here)") { yes = true }
          format_flag(p, [:text, :json], delete_format_help("ids")) { |f| format = f }
        end
        query, dropped = Run.compose_history_query(query, [] of String, neg_terms)
        Run.warn_dropped_query_terms("history delete", dropped)

        if err = delete_selector_error(positional, query)
          abort "gori run history delete: #{err}"
        end
        if q = query
          delete_by_query(q, yes, proj.name, proj.db, format)
        else
          delete_by_id(positional, proj.name, proj.db, format)
        end
      end

      # Why this invocation names no deletable set, or nil when it names exactly one.
      #
      # "Neither" is a refusal and not a synonym for "all": that command is
      # `history clear --yes`, and a delete that quietly widened to the whole project because
      # an argument went missing from a script is the one failure this file must not have.
      # "Both" is a refusal because the two selectors disagree about scope and there is no
      # reading of the pair that is obviously what was meant — an id is one flow, a query is
      # however many match.
      private def self.delete_selector_error(positional : Array(String), query : String?) : String?
        if q = query
          return nil if positional.empty?
          "name a flow id OR a -q query, not both (got the id#{positional.size == 1 ? "" : "s"} " \
          "#{positional.join(" ").inspect} beside #{q.inspect})"
        else
          return nil unless positional.empty?
          "nothing selected — give a flow id, or -q QL to delete every match. " \
          "To delete EVERY flow: `gori run history clear --yes`"
        end
      end

      # `history delete <id>…` — the explicit form, one id or several (#1388).
      #
      # It took exactly one, and refused `1 2 3` so as not to delete only #1 and exit 0 — right
      # at the time, and still the half that matters: every id is checked BEFORE anything is
      # deleted, and one that names no flow refuses the whole command, so a typo in a list
      # never becomes "two of three gone, success". The rest go in ONE transaction
      # (`Store#delete_flows`), so a busy project deletes all of them or none.
      private def self.delete_by_id(positional : Array(String), project_name : String?,
                                    db_path : String?, format : Symbol = :text) : Nil
        ids = positional.map { |v| parse_flow_id(v, "gori run history delete") }.uniq!

        with_store(resolve_read_project(project_name, db_path)) do |store|
          # flow_row is the row-only read; get_flow would materialize both BLOBs to answer
          # "does this exist?" — a 40 MB response would be read and discarded.
          missing = ids.reject { |id| store.flow_row(id) }
          unless missing.empty?
            not_found_abort("gori run history delete", "no flow with id #{missing.join(", ")}" \
                                                       "#{ids.size > 1 ? " — nothing was deleted" : ""}", format)
          end
          unless store.delete_flows(ids)
            busy_abort("gori run history delete", "#{ids.size == 1 ? "flow ##{ids[0]}" : "flows"} NOT deleted (project busy) — try again")
          end
          puts format == :json ? deleted_json(ids) : ids.size == 1 ? "Flow ##{ids[0]} deleted." : "#{ids.size} flows deleted (#{ids.map { |id| "##{id}" }.join(", ")})."
        end
      end

      # `history delete -q QL [--yes]` — every flow the query names.
      private def self.delete_by_query(q : String, yes : Bool, project_name : String?,
                                       db_path : String?, format : Symbol = :text) : Nil
        # BEFORE the store is opened, so a refusal costs nothing and cannot be confused with
        # a store error. The listing only WARNS about these; a delete must not.
        if err = delete_query_error(q)
          abort "gori run history delete: #{err}"
        end

        store = open_store(resolve_read_project(project_name, db_path))
        # Compiled only now, because a `scope:` term needs the project's scope rules and they
        # live in the store this just opened. The shape checks above stay where they are: they
        # answer identically under either lens (see `QL::SCOPE_SHAPE_ONLY`), and a refusal that
        # costs no store open is worth keeping.
        lens = Scope.ql_lens(store)
        if err = delete_scope_error(q, lens)
          abort_closing(store, "gori run history delete: #{err}")
        end
        filter = QL.parse(q, scope: lens)
        # A `body:`/free-text delete drains the trigram index first, because an under-reporting
        # query here means SILENTLY SPARING flows the operator asked to delete — and refuses the
        # whole delete when the drain did not finish. Under-deleting while printing a count is
        # the one direction this command cannot degrade in.
        if err = fts_backlog_error(store, filter,
             "#{q.inspect} cannot see all of them and this delete would silently spare some. " \
             "NOTHING was deleted;")
          abort_closing(store, "gori run history delete: #{err}")
        end
        ids = begin
          matching_flow_ids(store, filter)
        rescue ex
          abort_closing(store, "gori run history delete: query #{q.inspect} failed: #{ex.message}")
        end

        begin
          if ids.empty?
            STDERR.puts "gori run history delete: no flows match #{q.inspect} — nothing deleted"
            puts deleted_json(ids) if format == :json
            return
          end
          if err = delete_confirmation_error(q, ids.size, yes)
            abort "gori run history delete: #{err}"
          end
          deleted = 0
          # Batched, not one transaction for the whole match set: a query can name every flow
          # in the project, and `clear` is the command for that. Each chunk that commits is
          # counted, so a mid-run failure reports what actually went rather than all-or-nothing.
          ids.each_slice(DELETE_BATCH) do |chunk|
            unless store.delete_flows(chunk)
              busy_abort("gori run history delete", "stopped after #{Gori.plural(deleted, "flow")} " \
                                                    "(project busy) — the rest are still there; re-run to continue")
            end
            deleted += chunk.size
          end
          puts format == :json ? deleted_json(ids) : "Deleted #{Gori.plural(deleted, "flow")} matching #{q.inspect}."
        ensure
          store.close
        end
      end

      # The refusal a `-q` delete owes an operator whose query asks about a scope the project does
      # not have — the one guard that cannot be part of `delete_query_error`, because it needs the
      # store that guard deliberately runs before opening.
      #
      # `scope:in` there compiles to a never-match and would delete nothing, which is harmless.
      # `-scope:in` is that never-match NEGATED, which is EVERY flow, and it passes every other
      # guard: the match-all test compares the compiled SQL against `1`, and `NOT (0)` is not
      # that string. So a project's whole history could go over a term that had nothing to answer
      # with. Refused rather than narrowed, because which of the two the operator meant is not
      # knowable from here — and this is the command that cannot be undone.
      private def self.delete_scope_error(q : String, lens : QL::ScopeLens) : String?
        return nil unless QL.uses_scope?(q) && !lens.configured?
        "query #{q.inspect} asks about scope, but this project has NO scope rules — nothing is in " \
        "scope, so a scope term matches nothing and a NEGATED one matches every flow. " \
        "Add scope rules (`gori run project scope add`) or drop the term."
      end

      # The refusal a `-q` delete owes an operator who did not pass --yes, or nil when they did.
      # Separate from the delete itself so the COUNT is in the sentence: the whole point of the
      # gate is that the query can be tried before it is run, and "refusing to delete 4812
      # flows" is the number that stops a hand from moving. Mirrors `history clear`'s gate,
      # which is the same decision one scope wider.
      private def self.delete_confirmation_error(q : String, count : Int32, yes : Bool) : String?
        return nil if yes
        "refusing to delete #{Gori.plural(count, "flow")} matching #{q.inspect} without --yes"
      end

      # Drain the off-commit trigram index for a `body:`/free-text query, and return the refusal
      # the operator is owed when the drain did not finish — nil when the query is safe to run
      # (including every query that never touches the index at all).
      #
      # Trigram indexing runs off the capture commit (Store V4), so draining is what makes a
      # one-shot answer exact instead of "whatever happened to be indexed". `drain_fts!`, not
      # a bare `index_pending!`: that one reports a batch that lost SQLite's single writer slot
      # to a capturing peer as "0 indexed" and returns NORMALLY with rows still dirty, so every
      # caller read it as success and printed a short answer with no marker on it. `drain_fts!`
      # answers what is still dirty and RETRIES a contended attempt first, which is what keeps
      # this from refusing a query for a collision that was over a millisecond later.
      #
      # `consequence` is the caller's own sentence for what a partial index would do to ITS
      # answer — a listing omits rows, a delete spares flows, a tree loses endpoints, and those
      # are three different things to be warned about. The head is shared so the cause is worded
      # once. Lives in this file, with the other `*_error` guards, because two of its three call
      # sites are here; `cmd_sitemap_tree` is the third (same `Run` module).
      private def self.fts_backlog_error(store : Store, filter : QL::Filter,
                                         consequence : String) : String?
        return nil unless filter.uses_fts?
        pending = store.drain_fts!
        return nil if pending.zero?
        "#{Gori.plural(pending, "flow")} could not be indexed for free-text search " \
        "(this project's writer is busy — another gori is capturing it), so #{consequence} " \
        "Retry in a moment."
      end

      # Flows per delete transaction. Big enough that a routine cleanup is one or two fsyncs,
      # small enough that "delete everything on this host" doesn't build one transaction the
      # size of the project (P6 — never stall the data path; live capture shares this writer).
      DELETE_BATCH = 500

      # Rows are paged, not fetched with one enormous LIMIT, for the same reason the delete is
      # batched: the match set is the operator's to choose and can be the whole table. Only the
      # ids are kept — a `FlowRow` per match would be the projection of every row in the project
      # held at once, and nothing here reads a field off them.
      #
      # `before_id` (not OFFSET) is the cursor: it is stable while live capture appends, and
      # nothing is deleted until the whole set is known, so no page can shift under the walk.
      private def self.matching_flow_ids(store : Store, filter : QL::Filter) : Array(Int64)
        ids = [] of Int64
        cursor : Int64? = nil
        loop do
          page = store.search(filter, DELETE_BATCH, before_id: cursor, raise_on_error: true)
          break if page.empty?
          page.each { |r| ids << r.id }
          break if page.size < DELETE_BATCH
          cursor = page.last.id
        end
        ids
      end

      # Why a `history delete -q` query must not be run, or nil when it is safe to.
      #
      # The listing WARNS about these and carries on, which is right there: a broader or
      # narrower result set on screen costs a second look. Here the same query is a
      # destructive SELECTOR, so each one is a refusal instead — and they point in opposite
      # directions, which is why none of them can be left to the operator to notice:
      #
      #   * an unknown field (`methd:GET`, a typo of `method:`) is not dropped and is not an
      #     error — BOTH compilers free-text the whole token, so it becomes a literal
      #     substring search over method/host/target. The delete then quietly matches
      #     NOTHING and exits 0, against a query the operator believes they ran. Nothing in
      #     `analyze` reports it (the term compiled — to the wrong thing), which is why this
      #     check is `QL.fields_used` + `QL.known_field?`, the same pair
      #     `Colormarker.unknown_fields` refuses a colour rule with.
      #   * an invalid regex compiles to a never-match clause: silently nothing, again.
      #   * a term QL DROPS (`status:>=foo`, `proto:zzz`) folds out of an AND-chain, so the
      #     delete is BROADER than what was typed — and a query that is ONLY such a term
      #     collapses to the match-all filter, i.e. every flow in the project.
      #
      # Ordered worst-consequence-first among the ones a single query can trip together, so
      # the sentence the operator reads names the thing that would actually have happened.
      private def self.delete_query_error(q : String) : String?
        return "empty -q query — to delete EVERY flow use `gori run history clear --yes`" if q.strip.empty?
        # `known_field?`, not `QL::FIELDS.includes?`: FIELDS is the pool the surfaces OFFER,
        # and QL accepts spellings it does not offer (`res.body`, `req.size` — FIELD_ALIASES).
        unknown = QL.fields_used(q).map(&.name).uniq!.reject! { |n| QL.known_field?(n) }
        unless unknown.empty?
          return "unknown field#{unknown.size == 1 ? "" : "s"} #{unknown.map { |n| "`#{n}:`" }.join(", ")} — " \
                 "QL free-texts a field it does not know (or drops it, under a `req.`/`resp.` prefix), " \
                 "so this would delete something other than what the query says " \
                 "(fields: #{QL::FIELDS.join(" ")})"
        end
        unless (bad = QL.invalid_regex_terms(q)).empty?
          return "invalid regex in #{bad.map(&.inspect).join(", ")} — that term matches nothing, " \
                 "so this would delete nothing while reporting a query that ran"
        end
        # Compiled the way the delete compiles it, so what is judged match-all is what would RUN.
        # BEFORE the dropped-term check, so a query whose EVERY term was dropped names the worse
        # consequence: it selects the whole project, not merely one term fewer.
        #
        # `SCOPE_SHAPE_ONLY` because the real lens lives in a store this guard runs before
        # opening, and the two answer identically for every question asked here. Without it a
        # `scope:` term reads as DROPPED, so `scope:in` folded to match-all and this refused
        # `delete -q scope:in` — on a project whose scope rules would have answered it perfectly
        # — with "matches EVERY flow". What no lens can catch is `-scope:in` on a project with no
        # rules, which really IS every flow; `delete_scope_error` has it, once there is a store.
        if QL.reject_empty?(q, QL.parse(q, scope: QL::SCOPE_SHAPE_ONLY))
          return "query #{q.inspect} matches EVERY flow — to delete every flow use `gori run history clear --yes`"
        end
        unless (dropped = QL.analyze(q, scope: QL::SCOPE_SHAPE_ONLY).ignored).empty?
          return "#{dropped.map(&.inspect).join(", ")} is not a value that field takes — QL drops what " \
                 "it cannot compile, so this would delete MORE than the query asks for"
        end
        nil
      end

      # Wipe EVERY captured flow in the project. The TUI puts a danger confirm in front of
      # this; headless, --yes is that confirm — without it we print the count and refuse, so
      # a mistyped command can't empty a capture session.
      private def self.cmd_history_clear(args : Array(String)) : Nil
        proj = ProjectFlags.new
        yes = false
        format = :text

        parse_no_positionals(args, "gori run history clear",
          "this deletes ALL flows, not those ids. To delete one flow: `gori run history delete <id>`") do |p|
          p.banner = "Usage: gori run history clear --yes\n\n" \
                     "Delete ALL captured flows in the project. This can't be undone."
          project_options(p, proj, "update")
          p.on("--yes", "Actually do it (required — there is no interactive prompt here)") { yes = true }
          format_flag(p, [:text, :json], delete_format_help("count")) { |f| format = f }
        end

        with_store(resolve_read_project(proj.name, proj.db)) do |store|
          n = store.count?
          busy_abort("gori run history clear", "could not count the flows (project busy) — nothing deleted") unless n
          unless yes
            abort "gori run history clear: refusing to delete #{Gori.plural(n, "flow")} without --yes"
          end
          busy_abort("gori run history clear", "NOT cleared (project busy) — every flow is still there") unless store.clear_flows
          puts format == :json ? deleted_count_json(n) : "Deleted #{Gori.plural(n, "flow")}."
        end
      end

      private def self.cmd_history_list(args : Array(String)) : Nil
        proj = ProjectFlags.new
        query : String? = nil
        limit = 50
        format = :text
        lenient = false
        strict = false
        in_scope = false
        hide_static = false
        include_sensitive = false
        view_name : String? = nil
        column_specs = [] of String
        no_columns = false
        count_only = false
        limit_given = false
        rank = nil.as(Store::Rank?)
        since_id = nil.as(Int64?)
        before_id = nil.as(Int64?)
        redaction = RedactFlags.new

        neg_terms, opt_args = prepare_query_args(args)
        positional = parse_args(opt_args, "gori run history") do |p|
          p.banner = "Usage: gori run history [QL query] [options]   (alias: ls)\n\n" \
                     "Subcommands: history show <id> · history delete <id> · history clear --yes"
          project_options(p, proj, "read")
          p.on("-qQL", "--query=QL", "Filter with a QL query (host: status:>=500 size:>10000 dur:>500 header: body~rx …)") { |v| query = once(query, v, "-q/--query") }
          p.on("-nN", "--limit=N", "Max rows, newest first (oldest first with --since) (default 50)") { |v| limit = parse_count(v, "--limit"); limit_given = true }
          p.on("--count", "Print how many flows match (the same filters as the listing) instead of listing them") { count_only = true }
          p.on("--sort=RANK", "List the top -n matches by slowest (duration) or largest (request + response bytes) instead of newest first") do |v|
            rank = Store::Rank.parse?(v) || usage_abort("gori run history: --sort is slowest or largest, got #{v.inspect}")
          end
          p.on("--since=ID", "Tail newer: only flows with id > ID, OLDEST first (0 = from the start). Pass the last row's id back for the next page") { |v| since_id = history_cursor(v, "--since") }
          p.on("--before-id=ID", "Page older: only flows with id < ID, newest first. Pass the last row's id back for the next page") { |v| before_id = history_cursor(v, "--before-id") }
          p.on("--view=NAME", "Apply a saved History view — ANDed with -q, like the TUI's `v` picker (see `gori run views`)") { |v| view_name = v }
          p.on("--in-scope", "Only flows in the project's configured scope (the TUI's `s` lens; capture still records everything)") { in_scope = true }
          p.on("--hide-static", "Leave out static assets — images, fonts, media (the TUI's hide-static lens; same as -q -static:true)") { hide_static = true }
          p.on("--lenient", "Don't refuse a query naming an unknown field — search that token as text (old behaviour)") { lenient = true }
          p.on("--strict", "Refuse a query with a term QL would drop (an invalid value) instead of warning — MCP's strict:true") { strict = true }
          p.on("--column=SPEC", "Show an extracted value per row: [LABEL=][req|res:]kind:selector — e.g. header:x-request-id, RID=jsonpath:data.id, position:0:32 (repeatable; replaces this project's configured History columns)") { |v| column_specs << v }
          p.on("--no-columns", "Don't draw this project's configured History columns (see the TUI's Columns… on the History tab)") { no_columns = true }
          format_flag(p, [:text, :json, :jsonl, :har], "Output: text (default) | json (one array) | jsonl (one object per line) | har (one HAR 1.2 log)") { |f| format = f }
          p.on("--include-sensitive", "Emit Authorization/Cookie/Set-Cookie/API-key values in --format json's per-row headers instead of [REDACTED]") { include_sensitive = true }
          redact_options(p, redaction)
        end
        if err = history_verb_error(positional)
          usage_abort(err)
        end
        # Accept a positional QL too ("gori run history status:404" / "-status:404"),
        # mirroring the TUI's `/` bar — otherwise a positional query was silently dropped
        # and EVERY flow dumped.
        query, dropped = Run.compose_history_query(query, positional, neg_terms)
        Run.warn_dropped_query_terms("history", dropped)
        # BEFORE the store is opened: `abort` skips ensure blocks, so a refused query must not
        # leave a handle behind (the EMPTY-filter abort below has to `store.close` for exactly
        # that reason, and this one has nothing to close).
        Run.refuse_unknown_query_fields("history", query, lenient)
        # BEFORE the store is opened, for the same reason the query refusal above is: `abort`
        # skips ensure blocks, so a refused `--column` must not leave a handle behind.
        # Refused, not resolved by declaration order: the two flags state opposite intentions,
        # and this command aborts on an unknown query field and on a malformed `--column` spec
        # one line down rather than picking one reading of a contradictory command line.
        if !column_specs.empty? && no_columns
          usage_abort("gori run history: --column and --no-columns contradict each other — pass one")
        end
        # `--count` prints a number (#1648); the flags that shape ROWS contradict it. Before the
        # `--redact` refusal below, which would otherwise send `--count --redact` to `--format har`.
        usage_abort("gori run history: --sort ranks a listing, and a HAR log is written oldest first — drop one") if rank && format == :har
        if err = history_cursor_clash(since_id, before_id, rank, count_only)
          Run.usage_abort(err)
        end
        if count_only
          usage_abort("gori run history: --sort ranks rows and --count prints none — pass one") if rank
          if err = history_count_clash(column_specs, no_columns, format, !redaction.mode.nil?, include_sensitive)
            usage_abort(err)
          end
          STDERR.puts "gori run history: --limit does not apply to --count" if limit_given
        end
        ad_hoc = DisplayColumns.parse_specs(column_specs)
        usage_abort("gori run history: #{ad_hoc}") if ad_hoc.is_a?(String)
        # A flag that does nothing says so, keyed off the FLAG and not off derived state — the
        # same discipline as the `--column is not carried by --format har` note below. Below the
        # `--column` abort, though, and not beside the refusals above it: the note describes a
        # run, and narrating a flag on an invocation that then aborts is noise.
        #
        # It says only which format the flag changes. It used to add "the text listing prints
        # no header values", which is FALSE — a `header:`/`cookie:` History column prints its
        # value on the text row too, and the configured set is drawn by default. `--format har`
        # is untouched on purpose (an interchange document has to carry the message in full to
        # be replayable), but that is a paragraph for the docs, not a claim to make here.
        if include_sensitive && !format.in?(:json, :jsonl)
          STDERR.puts "gori run history: --include-sensitive only changes a --format json/jsonl listing"
        end
        # Refused rather than ignored. A profile redacts BODIES, and `--format har` is the only
        # listing format that carries one — so `--redact` on the text/json listing would hand
        # back a document that is identical to the unredacted one while saying it was sanitized,
        # which is the single most dangerous thing this feature could do. The one exception, a
        # `--column` that reads the body, is decided once the column set is known, below.
        if redaction.preview? && format != :har
          abort "gori run history: --redact-preview lists what a body redaction replaces, which only " \
                "--format har carries — pass --format har, or use `gori run show <id> --redact-preview` for one flow"
        end

        # `body:` drains FTS, which is a write. Everything else is a read (#752).
        #
        # A `--view` forces the writable open even when `-q` needs nothing: the view's own query
        # can contain `body:`, and it is not knowable until the store is open (a PROJECT view
        # lives in this database). Opening read-only and discovering that afterwards would leave
        # the listing silently short of whatever the off-commit index had not caught up on —
        # exactly what `fts_backlog_error` refuses to let a one-shot answer do.
        with_store(resolve_read_project(proj.name, proj.db),
          read_only: !query_uses_fts?(query) && view_name.nil?) do |store|
          # Judged against the highest id this project has EVER issued, as MCP `list_history`
          # judges `since`: a cursor at a deleted flow still tails, one past the mark was not
          # issued here and would answer `[]` until capture climbed past it.
          if (cur = since_id) && cur > 0 && (issued = store.flow_id_high_water) && cur > issued
            Run.usage_abort("gori run history: --since #{cur} is ahead of every flow id this project has issued (#{issued}) — restart from --since 0", store: store)
          end
          # The scope lens, opt-in and independent of the persisted `s` flag — the same per-flow
          # include/exclude filter the TUI History lens applies, so `--in-scope` here shows the
          # same set. Capture is untouched; this narrows only the VIEW. Empty (nothing in scope)
          # when no scope rules are configured, matching `sitemap --in-scope`.
          # The `scope:` lens is read whether or not `--in-scope` was passed: the flag is a lens
          # over the whole listing, the term is one clause of the query, and an operator can ask
          # for either or both. Hoisted out of the query branch below so the VIEW compiles under
          # the same lens the bar does — a `scope:in` written inside a view has to mean what
          # `scope:in` means when typed.
          lens = Scope.ql_lens(store)

          # `--view NAME`: a saved query ANDed over everything else, exactly as the TUI's `v`
          # picker ANDs it over the filter bar. Resolved project > global > builtin, the same
          # precedence `SavedViews.resolve_by_name` gives every surface.
          view_filter = QL::EMPTY
          # The RESOLVED name of a view that actually narrowed, for the empty-listing message
          # below. Resolved rather than as-typed (`--view errors` is the `Errors` view), and nil
          # for `All`, whose query is empty: naming a lens that excluded nothing would send an
          # operator looking at a view for an answer the view had no part in.
          view_label : String? = nil
          if vn = view_name
            unless view = SavedViews.resolve_by_name(store, vn)
              known = SavedViews.names(store).join(", ")
              abort_closing(store, "gori run history: no view named #{vn.inspect} (known: #{known})")
            end
            # A view whose query compiles to nothing is REFUSED, not applied. `QL.and` folds an
            # EMPTY side away, so applying it would list EVERY flow while the command line says
            # a view is narrowing — the same failure the query refusal below exists to stop.
            f = SavedViews.filter(view, scope: lens) || abort_closing(store, "gori run history: view #{view.name.inspect} is not a usable query (#{view.query.inspect}) — fix it with `gori run views set`")
            view_filter = f
            view_label = view.name if view.narrowing?
          end

          # `--hide-static`: the one compiled spelling every surface ANDs (`QL.hide_static`). Like
          # `--in-scope`, explicit — never read from the TUI's persisted toggle, so a script's
          # answer does not change because somebody pressed a key in the TUI.
          static_filter = hide_static ? QL.hide_static : QL::EMPTY

          scope_unconfigured = false
          scope_filter = QL::EMPTY
          if in_scope
            scope = Scope.load(store)
            if scope.configured?
              scope_filter = scope.filter(force: true)
            else
              STDERR.puts "gori run history: --in-scope, but no scope rules are configured — nothing is in scope"
              scope_unconfigured = true
            end
          end
          # The filter every branch below compiles, and what to call it when it fails to run: the
          # listing and `--count` read the SAME one, so the number and the rows cannot disagree.
          # nil with no lens and no query: `recent_flows`, and every flow for the count.
          combined = nil.as(QL::Filter?)
          failed = "listing"
          if scope_unconfigured
          elsif q = query
            filter = QL.parse(q, scope: lens)
            Run.warn_query_terms("history", q, strict, store)
            # Two states where a `scope:` query runs CLEAN and lists nothing; an empty listing
            # cannot say which. Worded once, in `Run`, so the next surface to want them cannot
            # word them differently.
            Run.scope_query_notes(q, lens, in_scope).each { |n| STDERR.puts "gori run history: #{n}" }
            # A query that fails to compile to ANY clause (e.g. `status:>=foo`)
            # yields the match-all EMPTY filter — silently dumping every flow,
            # the opposite of what the user asked. Refuse it instead.
            if !q.strip.empty? && filter == QL::EMPTY
              Run.usage_abort("gori run history: query #{q.inspect} did not match any field (check syntax, e.g. status:>=500 host:example.com method:POST)", "QUERY_SYNTAX", store)
            end
            # The hide-static lens LAST, after the operator's own terms, the way the TUI and MCP
            # order it: a cheap `host LIKE` rejects a row before the lens is consulted.
            combined = QL.and(QL.and(QL.and(scope_filter, view_filter), filter), static_filter)
            failed = "query #{q.inspect}"
            # Trigram indexing is off-commit (Store V4), so a `body:`/free-text query run
            # right after a capture — or against a db a killed process left behind — would
            # under-report until the backlog drains. A one-shot answer must be exact, so
            # wait for it here rather than silently returning fewer rows.
            #
            # And a drain that did not FINISH is a refusal, not a short listing: see
            # `fts_backlog_error`. Refused rather than warned, because this listing IS the
            # answer — a caveat on STDERR is gone the moment the rows are piped to a file.
            if err = fts_backlog_error(store, combined,
                 "#{q.inspect} would silently omit them. Nothing was #{count_only ? "counted" : "listed"};")
              abort_closing(store, "gori run history: #{err}")
            end
          elsif in_scope || view_filter != QL::EMPTY || hide_static
            # `view_filter` belongs in this condition and not only in the AND above: without
            # it a `--view` with no `-q` and no `--in-scope` falls through to `recent_flows`,
            # which takes no filter at all — the command would accept the view and list
            # everything.
            combined = QL.and(QL.and(scope_filter, view_filter), static_filter)
            failed = "view #{view_name.inspect}" if view_name
            # Same drain-or-refuse the query branch runs, for the same reason: a view is free
            # to use `body:`, and this listing IS the answer.
            if err = fts_backlog_error(store, combined,
                 "the #{view_name.inspect} view would silently omit them. Nothing was #{count_only ? "counted" : "listed"};")
              abort_closing(store, "gori run history: #{err}")
            end
          end
          if count_only
            emit_history_count(store, scope_unconfigured, combined, failed, format, query)
            next
          end
          # The rescue covers a query or view that PARSES but SQLite still refuses to run (a
          # hand-edited settings.json, a peer's write): a raw Crystal backtrace is not an answer
          # an operator can act on.
          rows =
            if scope_unconfigured
              [] of Store::FlowRow
            elsif by = rank
              # The same top-N `list_history{sort}` reads (`Store#ranked`), filtered or not.
              begin
                store.ranked(combined, by, limit_probe(limit))
              rescue ex
                abort_closing(store, "gori run history: #{failed} failed: #{ex.message}")
              end
            elsif c = combined
              begin
                store.search(c, limit_probe(limit), before_id, since_id, raise_on_error: true)
              rescue ex
                abort_closing(store, "gori run history: #{failed} failed: #{ex.message}")
              end
            else
              store.recent_flows(limit_probe(limit), before_id, since_id)
            end
          # The over-read row is the CUT, not a row to print — drop it before anything reads
          # `rows` (the HAR writer, the per-row `--column` reads and the counts all take the
          # page).
          rows, truncated = limit_page(rows, limit)
          cursor_flag = since_id ? "--since" : before_id ? "--before-id" : nil
          cursor_note = since_id.try { |sid| "after id #{sid}" } || before_id.try { |bid| "before id #{bid}" }
          # Ad-hoc `--column` specs REPLACE the project's set rather than adding to it: the flag
          # is the operator saying "this listing, these values", and a set half-configured in
          # the TUI and half on the command line is a row whose meaning depends on a file the
          # reader of the output cannot see.
          columns =
            if !ad_hoc.empty?
              ad_hoc.map_with_index { |sp, i| sp.to_column(i) }
            elsif no_columns
              [] of Store::DisplayColumn
            else
              # The project's configured set by DEFAULT, so a headless listing shows what the
              # TUI's History tab shows — which is the whole of the parity ask. `--no-columns`
              # is the way back to the plain listing.
              DisplayColumns.load(store)
            end
          prepared = DisplayColumns::Prepared.new(columns)
          matcher = nil.as(Redact::Matcher?)
          if format != :har
            m = history_columns_redaction(store, prepared, redaction)
            abort_closing(store, m) if m.is_a?(String)
            matcher = m
          end
          if format == :har
            # Said out loud rather than dropped: a HAR log has no per-row field to carry an
            # extracted value, and a `--column` that silently did nothing is the shape of silent
            # failure this CLI refuses everywhere else.
            #
            # Keyed off the FLAG and not off `prepared`, which also holds the project's
            # configured set: naming a flag the operator never passed would print this on every
            # `--format har` run in any project that has a column, which is stderr noise in a
            # script rather than a warning about anything they did.
            STDERR.puts "gori run history: --column is not carried by --format har (the values are in each entry's headers/content)" unless column_specs.empty?
            # `emit_har` writes the page oldest first by reversing a newest-first one; a
            # `--since` page already is oldest first.
            emit_har(store, since_id ? rows.reverse : rows, query, view_label, limit, truncated, redaction, hide_static, cursor_flag)
          elsif format.in?(:json, :jsonl)
            # Said on STDERR in the streaming formats too, for the reason the empty note below
            # gives: STDOUT is a pipe, and the consumer reading it cannot see the flags the
            # command was invoked with.
            (note = history_truncation_note(truncated, limit, rank, cursor_flag)) && STDERR.puts("gori run history: #{note}")
            # The same sentence the text and HAR branches print, on the same channel. JSON-Lines
            # answered an empty listing with ZERO bytes and a silent STDERR — so "I saw no
            # traffic" and "a standing --view/--in-scope lens excluded all of it" read identically
            # to the one consumer that cannot see the flags it was invoked with. STDOUT stays a
            # pure stream either way (this is STDERR), so a pipe is unaffected.
            STDERR.puts empty_listing_note(query, view_label, in_scope, hide_static, cursor_note) if rows.empty?
            # One extra read per row for the head the projection does not carry — that is what
            # buys `headers` on the row (`Output.flow_row_fields`). Heads are small and
            # this streams row by row, so a large `-n` costs queries, not memory.
            #
            # `json` is ONE array and `jsonl` one object per line (#1386). `json` used to be
            # JSON-Lines here and an array everywhere else, so `history --format json | jq
            # length` measured each row instead of counting them. The array is still streamed,
            # element by element, rather than built whole. Each row is encoded before its
            # separator and the array closes in `ensure`, so a read that raises mid-stream still
            # leaves the rows before it as one valid document, as the fuzz stream does.
            array = format == :json
            CLI::Output.bulk do
              print '[' if array
              begin
                store.with_errors(rows).each_with_index do |r, i|
                  cols, cols_redacted = row_columns(store, r, prepared, include_sensitive, matcher) || {nil, false}
                  line = CLI::Output.flow_row_json(r, store.request_head(r.id), cols,
                    include_sensitive: include_sensitive, columns_redacted: cols_redacted)
                  print ',' if array && i > 0
                  array ? print(line) : puts(line)
                end
              ensure
                if array
                  begin
                    puts ']'
                  rescue IO::Error # a closed pipe: nothing is reading the close either
                  end
                end
              end
            end
          elsif rows.empty?
            STDERR.puts empty_listing_note(query, view_label, in_scope, hide_static, cursor_note)
          else
            (note = history_truncation_note(truncated, limit, rank, cursor_flag)) && STDERR.puts("gori run history: #{note}")
            # `include_sensitive: true` on purpose — the text listing is out of #1002's scope
            # (it is the interactive read, not the feed a script or an agent captures) and the
            # note above promises the flag changes `--format json` alone. Stated at the call
            # site rather than defaulted, so the choice is visible where it is made.
            CLI::Output.bulk do
              rows.each { |r| puts CLI::Output.flow_row_text(r, row_columns(store, r, prepared, include_sensitive: true, matcher: matcher).try(&.[0])) }
            end
          end
        end
      end

      # The profile a text/json listing's columns read bodies through, or the refusal to print
      # (#1671). The listing's one way to a body is a column that reads it (`body_scoped?`), so
      # such a column reads the sanitized derivative `show` prints under the same profile — the
      # configured default, or `--redact`/`--no-redact` — as MCP `list_history` does. Without
      # one, `--redact` is refused for the reason `cmd_history_list` gives, and no profile is
      # resolved, so a broken one cannot fail a listing it would not touch. With no flag the
      # configured default is `Policy.ambient`, MCP's own call: it fails closed onto the built-in
      # profile when the active one is gone, where `redact_choice` would refuse — and a plain
      # `gori run history` over a configured body column must not abort on a stale setting. An
      # explicit flag keeps `redact_choice`, so `--redact=typo` is still refused. Split out
      # because `abort` is not spec-able.
      def self.history_columns_redaction(store : Store, prepared : DisplayColumns::Prepared,
                                         redaction : RedactFlags) : Redact::Matcher | String?
        unless prepared.body_scoped?
          return if redaction.mode.nil?
          return "gori run history: --redact/--no-redact apply to bodies, which only --format har " \
                 "or a --column reading the body carries — pass --format har, or use " \
                 "`gori run show <id> --redact` for one flow"
        end
        return Redact::Policy.ambient(store) if redaction.mode.nil?
        choice = redact_choice(store, redaction)
        choice.error.try { |e| return "gori run history: #{e}" }
        choice.matcher
      end

      # A non-negative flow id: `--since 0` tails from the first flow.
      private def self.history_cursor(v : String, flag : String) : Int64
        n = v.to_i64?
        usage_abort "gori run history: invalid #{flag} #{v.inspect} (expected a flow id, 0 or more)" unless n && n >= 0
        n
      end

      # Why the cursor flags cannot run as given, or nil. Split out because `abort` is not
      # spec-able. The clashes MCP `list_history` refuses: one direction at a time, and neither
      # beside a ranking or a count, which have no page to continue.
      def self.history_cursor_clash(since_id : Int64?, before_id : Int64?, rank : Store::Rank?,
                                    count_only : Bool) : String?
        return unless since_id || before_id
        flag = since_id ? "--since" : "--before-id"
        if since_id && before_id
          "gori run history: pass only one of --since (tail newer, oldest first) or --before-id (page older, newest first)"
        elsif rank
          "gori run history: --sort returns a ranking with no page to continue, so #{flag} does not apply — drop one"
        elsif count_only
          "gori run history: --count counts every match, so #{flag} does not apply — drop one"
        end
      end

      # Why `--count` cannot run beside these flags, or nil (#1648). Split out of
      # `cmd_history_list` because `abort` is not spec-able. Every flag here shapes the ROWS a
      # listing prints, which a number does not have.
      def self.history_count_clash(column_specs : Array(String), no_columns : Bool, format : Symbol,
                                   redact : Bool, include_sensitive = false) : String?
        clash = if !column_specs.empty?
                  "--column"
                elsif no_columns
                  "--no-columns"
                elsif format == :har
                  "--format har"
                elsif redact
                  "--redact/--no-redact"
                elsif include_sensitive
                  "--include-sensitive"
                end
        clash && "gori run history: --count prints a number, so #{clash} does not apply — drop it"
      end

      # `--count` (#1648): the number of flows `combined` matches — every flow when nil — as a bare
      # number, or `{"count": N}` under --format json/jsonl. `--in-scope` with no rules is 0, as
      # the listing is empty; the note saying so was already printed.
      private def self.emit_history_count(store : Store, scope_unconfigured : Bool,
                                          combined : QL::Filter?, failed : String, format : Symbol,
                                          query : String? = nil) : Nil
        n =
          begin
            scope_unconfigured ? 0_i64 : store.count_matching(combined || QL::EMPTY)
          rescue ex
            abort_closing(store, "gori run history: #{failed} failed: #{ex.message}")
          end
        puts format.in?(:json, :jsonl) ? {count: n}.to_json : n
        if n.zero? && (hint = query.try { |q| QL.missing_colon_hint(q) })
          STDERR.puts "gori run history: #{hint}"
        end
      end

      # One row's user-column values as `{label, value}` pairs plus whether any value was
      # withheld, or nil when no column is defined.
      #
      # ONE capped read per PRINTED row and none at all for a set that reads only heads — the
      # same P8 discipline the TUI row loop keeps, applied to a listing that is already bounded
      # by `--limit`. A flow a peer deleted between the search and this read yields blanks rather
      # than dropping the row: the row matched, and the listing has to say so.
      #
      # A column extracting a sensitive header (`DisplayColumns.sensitive?`) is `[REDACTED]`
      # under the same `--include-sensitive` the `headers` block obeys, and for a reason the
      # `headers` block alone could not fix: the project's CONFIGURED columns are drawn by
      # default, so a `req:header:authorization` set once in the TUI printed the credential on
      # every later `--format json` run — in the same object as the
      # `sensitive_headers_redacted: true` the redacted `headers` block had just asserted. Only
      # an EMPTY value is left alone, so a column that found nothing still reads as nothing
      # rather than claiming a secret was there.
      #
      # Applied here, where the column DESCRIPTORS are: `Output.columns_json` sees only
      # `{label, value}` and cannot tell a header column from a jsonpath one.
      private def self.row_columns(store : Store, row : Store::FlowRow,
                                   prepared : DisplayColumns::Prepared,
                                   include_sensitive : Bool,
                                   matcher : Redact::Matcher?) : {Array({String, String}), Bool}?
        return nil if prepared.empty?
        values = prepared.row_values(store, row.id, matcher)
        redacted = false
        pairs = prepared.columns.map_with_index do |c, i|
          v = values[i]? || ""
          if !include_sensitive && !v.empty? && DisplayColumns.sensitive?(c)
            redacted = true
            v = DisplayColumns.redacted(c, v)
          end
          {c.label, v}
        end
        {pairs, redacted}
      end

      # The sentence an empty listing prints. It names EVERY lens that narrowed the answer, not
      # just the query: a `--view` that matched nothing used to print a bare "no flows", so the
      # one surface with a channel for WHY stayed silent about the newest reason a listing can
      # be short — while `--in-scope` right beside it said so, and while the TUI's empty state
      # names the view outright. "I saw no traffic" and "a standing filter excluded it" must not
      # read the same on a security proxy.
      #
      # `view` is the RESOLVED name and is nil for `All`, whose query is empty — naming a lens
      # that excluded nothing would send an operator looking at a view for an answer it had no
      # part in.
      #
      # Public for the reason `view_row` is: the command ends in `exit`, so the printed shape is
      # the only part of it a spec can pin.
      def self.empty_listing_note(query : String?, view : String?, in_scope : Bool,
                                  hide_static : Bool = false, cursor : String? = nil) : String
        scoped = "#{cursor.try { |c| " #{c}" }}#{in_scope ? " in scope" : ""}"
        viewed = view ? " in the #{view.inspect} view" : ""
        static = hide_static ? " (static assets hidden)" : ""
        # Not `QL.query_hint`: a split value is a DROPPED term, and `Run.query_terms_warning`
        # already named it on the way in.
        hint = query.try { |q| QL.missing_colon_hint(q) }.try { |h| " (#{h})" }
        "no flows#{query ? " match #{query.inspect}" : ""}#{scoped}#{viewed}#{static}#{hint}"
      end

      # The sentence a listing cut by `--limit` prints, or nil when the page WAS the whole
      # answer. The empty-listing note above says why a listing is short at the bottom end;
      # this is the same duty at the top, and it was the one lens on this command that never
      # spoke: `gori run history` returned exactly `-n` rows and said nothing, so a project
      # holding 50 matches and one holding 5,000 printed the identical page. Both of the other
      # surfaces already answer it — MCP's `list_history` carries `has_more`/`next_before_id`,
      # and `gori run fuzz show`, in this same tree, prints "showing 1-200 of 5000".
      #
      # No total: counting the matches of an arbitrary QL filter is a second full query over
      # the same rows, and this listing is already the answer. What the reader needs is that
      # there IS more and which flag moves it, which the over-read below establishes exactly.
      #
      # Pure and public for the reason `empty_listing_note` is: the command ends in `exit`.
      #
      # `cursor` is the cursor flag the page was read with: that page continues from its own
      # last row, so that is the move to name, and a `--since` page holds the OLDEST rows.
      def self.history_truncation_note(truncated : Bool, limit : Int32, rank : Store::Rank? = nil,
                                       cursor : String? = nil) : String?
        return nil unless truncated
        if cursor
          return "showing the #{cursor == "--since" ? "oldest" : "newest"} #{limit} — more rows match. " \
                 "Pass the last row's id back as #{cursor} for the next page."
        end
        "showing the #{rank.try(&.to_s.downcase) || "newest"} #{limit} — more rows match. Raise -n/--limit, or narrow with -q."
      end

      # One row past the page, so the cut is a FACT rather than the `rows.size >= limit` guess
      # a scan-shaped cap (`gori run sitemap`) has to settle for: a query matching exactly
      # `--limit` rows must not claim there are more. Clamped at `Int32::MAX`, which
      # `parse_count` accepts and `+ 1` would wrap to a negative limit.
      def self.limit_probe(limit : Int32) : Int32
        limit == Int32::MAX ? limit : limit + 1
      end

      # Split an over-read back into {the page, was there more}. Generic because the three
      # branches that fill `rows` return the same shape and none of them should have to
      # remember to drop the probe row.
      def self.limit_page(rows : Array(T), limit : Int32) : {Array(T), Bool} forall T
        rows.size > limit ? {rows.first(limit), true} : {rows, false}
      end

      # The HAR half of the same sentence — parenthesised rather than prose because it trails a
      # `gori run history:` prefix, and both lenses for the same reason as above: an export that
      # is empty because a standing view excluded everything must not read like one taken against
      # a project with no traffic.
      def self.empty_har_note(query : String?, view : String?, hide_static : Bool = false) : String
        why = [query ? "query #{query.inspect}" : nil, view ? "view #{view.inspect}" : nil,
               hide_static ? "static assets hidden" : nil].compact
        "no flows written to the HAR#{why.empty? ? "" : " (#{why.join(", ")})"}"
      end

      # The whole QL result set as ONE HAR 1.2 log (#495).
      #
      # Flows are materialized one at a time — a HAR needs the head/body BLOBs an `ls` row
      # deliberately doesn't carry — so a large `-n` streams instead of holding every body in
      # memory at once. OLDEST first: the listing is newest-first for reading, but a HAR log's
      # entries are chronological, which is what every reader assumes when it renders a
      # waterfall.
      #
      # STDOUT stays a pure HAR document (pipe it straight to a file); every caveat — flows
      # skipped, bodies capped — goes to STDERR, because a silently short export is exactly
      # the failure this file keeps having to fix.
      # The HAR writer's transcript lookup: under a profile, the sanitized copy made beside the
      # flow's report (never a second store read); otherwise the store's.
      private def self.har_ws_lookup(store : Store, matcher : Redact::Matcher?,
                                     clean_ws : Hash(Int64, Array(Store::WsMessage))) : Int64 -> Array(Store::WsMessage)
        return ->(id : Int64) { store.ws_messages(id) } unless matcher
        ->(id : Int64) { clean_ws.delete(id) || [] of Store::WsMessage }
      end

      private def self.emit_har(store : Store, rows : Array(Store::FlowRow), query : String?,
                                view : String?, limit : Int32, truncated : Bool,
                                redaction : RedactFlags = RedactFlags.new,
                                hide_static : Bool = false, cursor : String? = nil) : Nil
        # Resolved (and refused) while the store is still open, exactly as `cmd_show` does: the
        # project's own profiles live on a settings row in this database.
        choice = redact_choice(store, redaction)
        if err = choice.error
          abort_closing(store, "gori run history: #{err}")
        end
        matcher = choice.matcher
        # The per-flow reports, kept so the ONE line at the end can total them. Reports, not
        # whole flows: a report is a handful of `Hit`s, and holding the sanitized bodies of a
        # 5000-flow export in memory is what `details` streams to avoid.
        reports = [] of {Int64?, Redact::Report}
        # A flow's sanitized transcript, made beside its report so the count includes the
        # frames, and handed to the writer's lookup below (which takes it back out). Under a
        # profile that lookup never goes back to the store, so there is still one transcript
        # read per flow; a preview keeps only the hits, since nothing is written.
        clean_ws = {} of Int64 => Array(Store::WsMessage)
        details = rows.reverse.each.compact_map do |r|
          d = store.get_flow(r.id)
          next nil if d.nil?
          next d unless m = matcher
          clean, report = Redact::Wire.flow(d, m)
          frames, hits = Redact::Wire.ws_messages(store.ws_messages(r.id), m)
          clean_ws[r.id] = frames unless frames.empty? || redaction.preview?
          reports << {r.id.as(Int64?), report.copy_with(frames: hits)}
          clean
        end
        # The transcript lookup. `Export::Har.log` calls this for EVERY flow, including the
        # ones that are plainly HTTP — deliberately, and it is the point of #742: "does this
        # flow have a transcript" is a question only the rows can answer, and the status test
        # that used to gate the call is exactly what went blind to WebSocket-over-h2 (an RFC
        # 8441 extended CONNECT is answered `200`, so the lookup was never made and #733's
        # frames never reached a HAR).
        #
        # What that costs, measured (5k/20k HTTP-only flows, --release, warm cache): the
        # lookup is a COVERING-index point read (`idx_ws_messages_flow`), ~1.2–1.6 µs per
        # flow. On 20k flows the whole export step goes 162 ms → 195 ms; on 5k, 41 ms → 47 ms.
        # It is linear and it is next to a `get_flow` per flow (the BLOBs, above) that this
        # command already pays, plus the JSON encoding, which dominates both.
        #
        # `count_ws_messages` first and a fetch only when non-zero was the obvious way to buy
        # it back, and it does not pay: the count is the same index read, 3.6 ms of that 32 ms
        # on 20k flows, and it costs a SECOND query for every flow that IS a socket. One
        # unconditional query is both cheaper overall and the shape with no predicate in it.
        if matcher && redaction.preview?
          # A preview writes rows, not a HAR, so the document is never built: `details` is a
          # lazy iterator and forcing it here is what fills `reports`.
          details.each { }
          print_redact_preview(reports, choice, "history")
          return
        end
        report = Export::Har.log(STDOUT, details, ws: har_ws_lookup(store, matcher, clean_ws))
        STDOUT.puts
        redact_notes(reports, choice, "history")
        report.notes.each { |n| STDERR.puts "gori run history: #{n}" }
        if report.written == 0
          STDERR.puts "gori run history: #{empty_har_note(query, view, hide_static)}"
          # ...and, if the page was CUT, that the export never saw the rest. An empty HAR is
          # normally "this project has nothing exportable", and for a project of imported URLs
          # or in-flight flows the newest `-n` can all lack a response while older ones carry
          # one: `--format har -n 50` then said only "no flows written to the HAR" and sent its
          # operator away from 150 flows that `-n 200` would have exported. The cut is a fact
          # here (`limit_probe`), so say it rather than let the empty note stand for it.
          if note = history_truncation_note(truncated, limit, nil, cursor)
            STDERR.puts "gori run history: #{note}"
          end
        elsif truncated
          # A file handed to someone else must not quietly be the newest 50 of 5000.
          #
          # `truncated` and not `rows.size >= limit`: the old test could not tell a cut page
          # from a complete one that happened to be exactly `--limit` long, so
          # `--format har -n 123` against a project holding exactly 123 flows told its
          # operator to raise `-n` for flows that do not exist. The listing over-reads by one
          # row (`limit_probe`), which answers it outright.
          #
          # A cursor page continues from its own last entry (`_goriFlowId`), not from a bigger -n.
          STDERR.puts "gori run history: #{cursor ? history_truncation_note(truncated, limit, nil, cursor) : "stopped at the --limit of #{Gori.plural(limit, "flow")}; raise -n to export more"}"
        end
      end

      # --- show --------------------------------------------------------------

      @[Subcommand("show", help: [
        {"show <id>", "Print a flow's request/response (text, json, raw bytes, HAR, curl/python/fetch/go/httpie, or a CSRF PoC)"},
      ])]
      private def self.cmd_show(args : Array(String)) : Nil
        proj = ProjectFlags.new
        format = :text
        req_only = false
        resp_only = false
        redaction = RedactFlags.new
        headers_only = false
        max_body : Int32? = nil
        ws_spec : String? = nil
        original = false
        find = ShowFind.new

        positional = parse_args(args, "gori run show") do |p|
          p.banner = "Usage: gori run show <flow-id> [options]"
          project_options(p, proj, "read")
          format_flag(p, [:text, :json, :raw, :har, :curl, :python, :fetch, :go, :httpie, :csrf, :transcript], "Output: text (default) | json | raw (exact bytes) | har (a one-entry HAR 1.2 log) | curl | python | fetch | go | httpie (the request as runnable client code) | csrf (a self-submitting HTML CSRF PoC) | transcript (an LLM API call as Markdown: each message, then the reply)") { |f| format = f }
          p.on("--request-only", "Only the request side") { req_only = true }
          p.on("--response-only", "Only the response side") { resp_only = true }
          p.on("--headers-only", "text/json: print the request line/status line and headers only — each body is replaced by a line naming its size, and the sections derived from bodies (decoded views, gRPC messages, WebSocket frames, SSE events) are left out, named with their counts where they have one") { headers_only = true }
          p.on("--max-body=BYTES", "text/json: print at most BYTES of each decoded body, then a marker naming its full size; the sections derived from bodies are left out as with --headers-only") { |v| max_body = parse_count(v, "--max-body") }
          p.on("--original", "Show each side as it was BEFORE Match&Replace or an Intercept edit changed it (the client's request, the origin's response), in any --format; a side nothing changed is shown as stored") { original = true }
          p.on("--ws-match=QUERY", "Only the WebSocket messages matching QUERY, as the QL ws term matches them: ws:needle (case-insensitive), ws~regex, or a bare needle") { |v| ws_spec = v }
          redact_options(p, redaction)
          show_find_options(p, find)
        end
        if err = show_preflight_error(format, req_only, resp_only, find, redaction,
             {"--original" => original, "--headers-only" => headers_only, "--max-body" => !max_body.nil?, "--ws-match" => !ws_spec.nil?})
          abort "gori run show: #{err}"
        end
        cap = body_cap(headers_only, max_body, "gori run show")
        if err = show_cap_error(format, cap)
          abort "gori run show: #{err}"
        end
        id = take_flow_id(positional, "show")
        ws_match = ws_spec.try do |spec|
          QL.ws_match(spec) || abort "gori run show: --ws-match #{spec.inspect} #{QL::WS_MATCH_REFUSED}"
        end

        # Close the store before any abort (abort/exit skip ensure blocks); get_flow
        # has already loaded the BLOBs we need. A WebSocket flow also carries a ws_messages
        # log — fetch it now while the store is open (`show_ws_messages`).
        #
        # The redaction choice is resolved in here too, and for the same reason: it reads this
        # project's own profiles off the settings row, and its refusal ("no profile named …")
        # has to be reported AFTER the close.
        detail, ws_msgs, choice, interims, ws_total, unchanged = with_store(resolve_read_project(proj.name, proj.db), read_only: true) do |store|
          d = store.get_flow(id)
          o = original_detail(store, d, original)
          {o || d, show_ws_messages(store, d, ws_match), redact_choice(store, redaction), d.try { store.interims(id) },
           ws_match && d ? store.count_ws_messages(id) : 0, original && o.nil?}
        end
        not_found_abort("gori run show", "no flow ##{id}", format) unless detail
        return show_find(detail, find, req_only, format == :json, choice) if find.pattern
        detail, ws_msgs, redact_report, previewed = show_redaction(detail, ws_msgs, choice, redaction)
        return if previewed

        show_request = !resp_only
        show_response = !req_only
        announce_original(id, original, unchanged, !detail.row.rewritten_by.nil?, format)
        show_format(format, detail, show_request, show_response, ws_msgs, cap, interims)
        # On STDERR after the document, like the redaction notes, so a narrowed transcript is
        # never read as the whole socket and `--format json > out.json` stays pure.
        STDERR.puts "gori run show: --ws-match kept #{ws_msgs.size} of #{Gori.plural(ws_total, "WebSocket message")}" if ws_match
        # After the document, like every other caveat this command reports, and on STDERR so
        # `--format har > evidence.har` still writes a pure HAR.
        redact_notes(redact_one(redact_report), choice, "show")
      end

      # `--find` and the flags that shape it. Defaults match MCP `get_response_body_chunk{find}`.
      class ShowFind
        property pattern : String? = nil
        property from = 0_i64
        property max = 20
        property context = 40
        property? raw = false
        property? include_sensitive = false
        property? tuned = false
      end

      private def self.show_find_options(p : OptionParser, f : ShowFind) : Nil
        p.on("--find=REGEX", "Print the matches of REGEX (as QL body~) in the response body, or the request with --request-only, as offset/length/snippet; offsets are get_response_body_chunk offsets for the same part") { |v| f.pattern = v }
        p.on("--find-from=OFFSET", "--find: start at this byte offset (a previous run's next_offset)") { |v| f.tuned = true; f.from = parse_nonneg(v, "--find-from").to_i64 }
        p.on("--find-max=N", "--find: at most N matches (default 20)") { |v| f.tuned = true; f.max = parse_count(v, "--find-max") }
        p.on("--find-context=BYTES", "--find: snippet bytes either side of a match (default 40, max #{BodyFind::CONTEXT_MAX})") { |v| f.tuned = true; f.context = parse_nonneg(v, "--find-context") }
        p.on("--find-raw", "--find: search the response's stored wire bytes, not its content-decoded body") { f.tuned = true; f.raw = true }
        p.on("--include-sensitive", "--find: also search a request head or chunked trailers carrying a credential (withheld otherwise, as MCP paging withholds them)") { f.tuned = true; f.include_sensitive = true }
      end

      # `given` names the other view flags and whether each was passed; `--find` refuses them.
      private def self.show_preflight_error(format : Symbol, req_only : Bool, resp_only : Bool,
                                            find : ShowFind, redaction : RedactFlags,
                                            given : Hash(String, Bool)) : String?
        show_side_error(format, req_only, resp_only) ||
          preview_format_error(redaction, format) ||
          show_find_error(find, format, redaction, given.select { |_, on| on }.keys)
      end

      # `--redact-preview` prints its own table and no document, so `--format json` beside it
      # handed a script a text table on STDOUT, exit 0.
      private def self.preview_format_error(redaction : RedactFlags, format : Symbol) : String?
        "--redact-preview prints a text table, not --format #{format}" if redaction.preview? && format != :text
      end

      # `others`: the view flags passed beside `--find`. Each reshapes or swaps the bytes shown
      # (`--original` searches pre-Match&Replace bytes), so none can keep the pager's offsets.
      def self.show_find_error(f : ShowFind, format : Symbol, redaction : RedactFlags,
                               others : Array(String) = [] of String) : String?
        unless pattern = f.pattern
          return f.tuned? ? "--find-from/--find-max/--find-context/--find-raw/--include-sensitive need --find" : nil
        end
        return "--find needs a non-empty REGEX" if pattern.empty?
        return "--find prints text or json, not --format #{format}" unless format.in?(:text, :json)
        # Offsets index the captured bytes the MCP pager serves; a redacted copy has other offsets.
        return "--find searches the captured bytes; --redact does not apply" if redaction.mode
        "--find searches the stored bytes at get_response_body_chunk offsets; #{others.join(", ")} cannot apply" unless others.empty?
      end

      # A redaction profile ON BY DEFAULT redacts plain `show` with no flag, and `--find` cannot
      # honour it (its snippets are captured bytes at the pager's offsets), so it is refused
      # rather than skipped; so is a configured profile that does not resolve.
      def self.show_find_choice_error(choice : Redact::Policy::Choice) : String?
        return choice.error if choice.error
        return nil unless m = choice.matcher
        "redaction is on by default here (profile #{m.profile.name}) and --find prints captured " \
        "bytes; pass --no-redact to search them"
      end

      # One side's matches over the bytes `get_response_body_chunk` would page for it
      # (`MCP::Serialize.page_view`), so each offset is one an agent can page from.
      private def self.show_find(d : Store::FlowDetail, f : ShowFind, request : Bool, json : Bool,
                                 choice : Redact::Policy::Choice, io : IO = STDOUT) : Nil
        pattern = f.pattern || return
        if err = show_find_choice_error(choice)
          abort "gori run show: #{err}"
        end
        head, stored, truncated = show_find_source(d, request)
        view = MCP::Serialize.page_view(head, stored, request: request, raw: f.raw?,
          include_sensitive: f.include_sensitive?) { |h, s| Proxy::Codec::ContentDecode.decode_full(h, s) }
        page = begin
          BodyFind.run(view.bytes, pattern, f.from, f.max, f.context)
        rescue ex : ArgumentError
          abort "gori run show: invalid --find regex: #{ex.message}"
        end
        capped = !view.decode_complete && view.decoded? && view.bytes.size >= Proxy::Codec::ContentDecode::MAX_OUT
        if json
          io.puts show_find_json(d.row.id, request, pattern, f.from, view, page, capped, truncated)
        else
          page.matches.each { |m| io.puts "#{m.offset}\t#{m.length}\t#{m.snippet.inspect}" }
        end
        show_find_notes(page, view, truncated, capped, json)
      end

      # What MCP's pager loads for one side: {the head to decode by, the stored bytes, whether
      # the capture cap cut them}. A request is its whole wire message, head and body.
      private def self.show_find_source(d : Store::FlowDetail, request : Bool) : {Bytes?, Bytes, Bool}
        unless request
          head = d.response_head || abort("gori run show: flow ##{d.row.id} has no response captured")
          return {head, d.response_body || Bytes.new(0), d.response_body_truncated?}
        end
        {nil, MCP::Serialize.request_wire(d.request_head, d.request_body), d.request_body_truncated?}
      end

      # MCP `get_response_body_chunk{find}`'s object, without its reply-budget cut.
      private def self.show_find_json(id : Int64, request : Bool, pattern : String, from : Int64,
                                      view : MCP::Serialize::PageView, page : BodyFind::Page,
                                      capped : Bool, truncated : Bool) : String
        JSON.build do |j|
          j.object do
            j.field "flow_id", id
            j.field "part", request ? "request" : "response"
            j.field "origin", request ? "client" : "target"
            j.field "find", pattern
            j.field "offset", from
            j.field "total_bytes", view.bytes.size
            j.field "representation", view.decoded? ? "decoded" : "raw"
            j.field "decode_note", view.decode_note if view.decode_note
            j.field "head_omitted", true if view.head_omitted?
            j.field "trailers_omitted", true if view.trailers_omitted?
            j.field "decode_capped", true if capped
            unless view.decode_complete
              j.field "decode_truncated", true
              unless capped
                j.field "decode_truncated_warning",
                  "decoding stopped before the end of the stream (see decode_note), so this range is not " \
                  "the whole body. Re-run with --find-raw to search the stored bytes"
              end
            end
            j.field "source_truncated", true if truncated
            j.field "returned", page.matches.size
            j.field "matches" do
              j.array do
                page.matches.each do |m|
                  j.object do
                    j.field "offset", m.offset
                    j.field "length", m.length
                    j.field "snippet", m.snippet
                  end
                end
              end
            end
            j.field "has_more", page.has_more?
            j.field "next_offset", page.next_offset
            j.field "stopped", BodyFind::STOPPED if page.stopped
          end
        end
      end

      # The caveats of a `--find`, on STDERR so `--format json` stays one pure document.
      private def self.show_find_notes(page : BodyFind::Page, view : MCP::Serialize::PageView,
                                       truncated : Bool, capped : Bool, json : Bool) : Nil
        unless json
          STDERR.puts "gori run show: no match" if page.matches.empty? && !page.stopped
          STDERR.puts "gori run show: more matches — continue with --find-from=#{page.next_offset}" if page.has_more? && !page.stopped
        end
        if page.stopped
          resume = page.next_offset.try { |n| " (--find-from=#{n} retries after the last match shown)" }
          STDERR.puts "gori run show: #{BodyFind::STOPPED}#{resume}"
        end
        show_find_view_notes(view, truncated, capped)
      end

      private def self.show_find_view_notes(view : MCP::Serialize::PageView, truncated : Bool, capped : Bool) : Nil
        STDERR.puts "gori run show: the request head carries a credential and was not searched (--include-sensitive searches it)" if view.head_omitted?
        STDERR.puts "gori run show: the chunked trailers carry a credential and were not searched (--include-sensitive searches them)" if view.trailers_omitted?
        STDERR.puts "gori run show: the decoded body is capped at #{Proxy::Codec::ContentDecode::MAX_OUT} bytes; --find-raw searches the wire bytes" if capped
        STDERR.puts "gori run show: decoding stopped before the end of the stream; --find-raw searches the stored bytes" if !view.decode_complete && !capped
        STDERR.puts "gori run show: the capture cap cut this body; the rest was never stored" if truncated
      end

      # `--original` (#1589): the flow with each side swapped for its bytes before Match&Replace or
      # the operator's Intercept edit (`Interceptor.original`). A flow with no original is nil,
      # which the caller refuses once the store is closed (`announce_original`).
      private def self.original_detail(store : Store, d : Store::FlowDetail?, original : Bool) : Store::FlowDetail?
        return nil unless original && d
        req = Gori::Interceptor.original(store, d, Store::RuleTarget::Request)
        resp = Gori::Interceptor.original(store, d, Store::RuleTarget::Response)
        return nil unless req || resp
        req_head, req_body = req || {d.request_head, d.request_body}
        resp_head, resp_body = resp || {d.response_head, d.response_body}
        Store::FlowDetail.new(d.row, d.http_version, req_head, req_body, resp_head, resp_body,
          d.h2_conn_id, d.h2_stream_id, d.request_body_truncated?, d.response_body_truncated?,
          d.error, d.sni)
      end

      # `--original` on a flow nothing changed is refused; on one that was, the text view says so
      # above the bytes.
      private def self.announce_original(id : Int64, original : Bool, unchanged : Bool, rewritten : Bool,
                                         format : Symbol) : Nil
        return unless original
        if unchanged
          abort "gori run show: flow ##{id} keeps no original — the bytes its Match&Replace rules replaced " \
                "were not kept (a WebSocket message's never are)" if rewritten
          abort "gori run show: flow ##{id} has no original — no Match&Replace rule or Intercept edit changed it"
        end
        puts "=== ORIGINAL (before Match&Replace or an Intercept edit) ===\n\n" if format == :text
      end

      # `--format` to the writer for it. Split out of `cmd_show` so the command body stays
      # argument handling, and so every writer below is reached from exactly one place — which
      # is what makes sanitizing the detail ONCE, before this call, cover all ten of them.
      private def self.show_format(format : Symbol, detail : Store::FlowDetail,
                                   show_request : Bool, show_response : Bool,
                                   ws_msgs : Array(Store::WsMessage),
                                   cap : BodyCap = BodyCap.new, interims : Store::Interims? = nil) : Nil
        case format
        when :raw                                 then show_raw(detail, show_request, show_response, interims)
        when :har                                 then show_har(detail, ws_msgs)
        when :curl                                then show_curl(detail, ws_msgs)
        when :python, :fetch, :go, :httpie, :csrf then show_code(detail, ws_msgs, format)
        when :transcript                          then show_transcript(detail)
        when :json                                then puts show_json(detail, show_request, show_response, ws_msgs, cap, interims)
        else                                           show_text(detail, show_request, show_response, ws_msgs, cap, interims)
        end
      end

      # Apply the invocation's redaction choice to the flow that is about to be printed.
      #
      # Sanitizing happens ONCE, here, and every format below renders from the result. The
      # alternative — a redaction step inside each of the nine `show_*` writers — is nine
      # chances to forget, on the one feature where forgetting means printing the secret.
      #
      # Returns the detail to render, the report to report (nil when this invocation is not
      # redacting), and whether the command is DONE: `--redact-preview` prints its rows from
      # here, because there is no document left to build.
      #
      # The WebSocket transcript goes through the same profile: every writer below prints it,
      # and a login frame carries the credential an HTTP body would (MCP `get_flow` already did).
      private def self.show_redaction(detail : Store::FlowDetail, ws_msgs : Array(Store::WsMessage),
                                      choice : Redact::Policy::Choice,
                                      flags : RedactFlags) : {Store::FlowDetail, Array(Store::WsMessage), Redact::Report?, Bool}
        # After the store closed (`abort` skips `ensure`), which is why the resolve above hands
        # its refusal back rather than aborting where it is made.
        abort "gori run show: #{choice.error}" if choice.error
        matcher = choice.matcher
        return {detail, ws_msgs, nil, false} unless matcher
        clean, report = Redact::Wire.flow(detail, matcher)
        frames, hits = Redact::Wire.ws_messages(ws_msgs, matcher)
        report = report.copy_with(frames: hits)
        return {clean, frames, report, false} unless flags.preview?
        print_redact_preview(redact_one(report), choice, "show")
        {clean, frames, report, true}
      end

      # The flow's REQUEST as a runnable `curl` command — headless "Copy as → cURL".
      #
      # `Export::Curl`, the very same serializer the TUI copy menu calls: a second curl
      # writer here would drift from the clipboard's the first time either learned a flag,
      # and the shell-quoting it does is the part that must not be re-derived (a captured
      # body is arbitrary bytes, and every naive quoting of those is wrong in a way that
      # only shows up on the operator's terminal).
      #
      # Body included, so the command reproduces the request rather than a GET-shaped sketch of
      # it — with every caveat reported on STDERR, never mixed into the command on STDOUT: a body
      # cut at the capture cap would be re-sent SHORT, and a SOCKET flow's command is the upgrade
      # handshake and none of the frames (`socket_curl_note`). The caveats the BYTES impose are
      # the serializer's and travel inside the command as `#` comments, so a paste still runs: a
      # NUL no shell argument can carry (`Export::Curl.data_argument` / `nul_header_note`), and
      # the chunk framing curl would otherwise apply a second time.
      private def self.show_curl(detail : Store::FlowDetail, ws_msgs : Array(Store::WsMessage),
                                 io : IO = STDOUT) : Nil
        row = detail.row
        command = curl_command_for(detail)
        unless command
          abort "gori run show: flow ##{row.id} has no request line to build a URL from — " \
                "its captured head is empty (use --format raw to see the bytes)"
        end
        io.puts command
        if note = socket_curl_note(detail, ws_msgs)
          STDERR.puts "gori run show: #{note}"
        end
        if detail.request_body_truncated?
          STDERR.puts "gori run show: flow ##{row.id}'s request body was truncated at the capture cap — " \
                      "this command sends the SHORT body"
        end
        omitted_body_note(detail, :curl).try { |n| STDERR.puts "gori run show: #{n}" }
      end

      # An LLM API call as a Markdown transcript (#1912), the headless twin of the TUI's
      # "Copy as → LLM transcript" row. Model-authored text: badged on a live terminal, as
      # written into a file or a pipe, where a report wants the tabs of a code block kept.
      private def self.show_transcript(detail : Store::FlowDetail, io : IO = STDOUT) : Nil
        text = LlmCall.transcript(detail.request_head, detail.request_body, detail.response_head, detail.response_body)
        unless text
          abort "gori run show: flow ##{detail.row.id} has no LLM transcript — gori reads no LLM API call from it " \
                "(not one, an embeddings request, or a request body cut short or past #{LlmCall::MAX_BODY // (1024 * 1024)} MiB)"
        end
        io.puts io.tty? ? CLI::Output.term_safe_multiline(text) : text
      end

      # The flow's REQUEST serialized as client code — the headless twin of the TUI's
      # "Copy as → Python / fetch / Go / httpie / CSRF PoC" rows, and the same surface-neutral
      # `Export::*` serializers those rows call (so the CLI output is byte-identical to the
      # clipboard). Same shape as `show_curl`: the caveats travel on STDERR, never mixed into the
      # code on STDOUT. A socket flow's snippet is the upgrade handshake and none of the frames
      # (`socket_curl_note`, phrased once for every request-code format).
      private def self.show_code(detail : Store::FlowDetail, ws_msgs : Array(Store::WsMessage),
                                 format : Symbol, io : IO = STDOUT) : Nil
        row = detail.row
        wire = String.new(request_wire_bytes(detail))
        target = Repeater::FlowRequest.build_target(row.scheme, row.host, row.port)
        code = case format
               when :python then Export::PythonRequests.text(wire, target)
               when :fetch  then Export::JsFetch.text(wire, target)
               when :go     then Export::GoHttp.text(wire, target)
               when :httpie then Export::Httpie.text(wire, target)
               when :csrf   then Export::CsrfPoc.text(wire, target)
               end
        unless code
          # `from_wire` refuses for TWO reasons and this used to name only one of them, so a
          # flow whose request line gori cannot frame was reported as having an EMPTY head —
          # a diagnosis that sends the operator after the wrong thing. Ask the same predicate
          # the serializers did, so the sentence matches the refusal.
          request_line = Export::Curl.split_lines(
            Export::Curl.split_message(wire)[0]).first? || ""
          if refusal = Export::Curl.request_line_refusal(request_line)
            abort "gori run show: flow ##{row.id} has no runnable #{format} snippet: #{refusal}"
          end
          abort "gori run show: flow ##{row.id} has no request line to build a URL from — " \
                "its captured head is empty (use --format raw to see the bytes)"
        end
        io.puts code
        if note = socket_curl_note(detail, ws_msgs)
          STDERR.puts "gori run show: #{note}"
        end
        if detail.request_body_truncated?
          STDERR.puts "gori run show: flow ##{row.id}'s request body was truncated at the capture cap — " \
                      "this #{format} snippet carries the SHORT body"
        end
        omitted_body_note(detail, format).try { |n| STDERR.puts "gori run show: #{n}" }
      end

      # The snippet's own note for a body it had to leave out names the TUI copy menu's "Body"
      # row (curl) or a FILE it does not say how to get (httpie), and the snippet stays
      # byte-identical to the TUI's, so the route THIS command has is said here (#1708).
      # Judged on the body the serializers put on the command (de-chunked, `sendable`), not the
      # stored wire bytes: chunk framing can split a UTF-8 character or carry a NUL in an extension.
      def self.omitted_body_note(detail : Store::FlowDetail, format : Symbol) : String?
        return nil unless format.in?(:curl, :httpie)
        row = detail.row
        parts = Export::RequestParts.from_wire(String.new(request_wire_bytes(detail)),
          Repeater::FlowRequest.build_target(row.scheme, row.host, row.port))
        return nil unless parts
        body = Export::RequestParts.sendable(parts).body
        return nil if body.empty?
        omitted = format == :curl ? body.to_slice.includes?(0_u8) : !Export::Httpie.carriable?(body)
        return nil unless omitted
        "flow ##{detail.row.id}'s request body holds bytes no #{format} command line can carry, so " \
        "it is left out — `gori run show #{detail.row.id} --request-only --format raw` prints the exact request"
      end

      # What a curl command for a SOCKET flow leaves out, or nil when the flow is plain HTTP.
      #
      # curl speaks the upgrade handshake and nothing after it, so for a 101 the command on STDOUT
      # is a true reproduction of a request that is not what the operator was looking at: the
      # frames are the capture. Every sibling here says so — `show_har` refuses a transcript-less
      # socket by name, the TUI's copy menu offers a separate `wscat` row — while this format
      # printed the handshake with an empty STDERR, which reads as "this is the flow".
      #
      # Judged on the TRANSCRIPT first and the handshake shape second, the way `Har.skip_reason`
      # is: a flow with captured messages is a socket whatever its status line says (#742's
      # WebSocket-over-h2), and `FlowDetail#websocket?` answers for the one that has none.
      #
      # Public for the reason `empty_listing_note` is: the command ends in output, so the sentence
      # is the only part of it a spec can pin.
      def self.socket_curl_note(detail : Store::FlowDetail, ws_msgs : Array(Store::WsMessage)) : String?
        return nil unless ws_msgs.size > 0 || detail.websocket?
        carried = ws_msgs.empty? ? "no messages were captured for it" \
                                    : "the #{ws_msgs.size} captured message#{ws_msgs.size == 1 ? "" : "s"} #{ws_msgs.size == 1 ? "is" : "are"} not in it"
        "flow ##{detail.row.id} is a WebSocket flow — this command reproduces the UPGRADE " \
        "HANDSHAKE only, and #{carried}. Replaying the socket needs a WebSocket client " \
        "(the TUI's copy menu has a wscat row); --format json or raw carries the transcript"
      end

      # The curl command for a stored flow, or nil when its head carries no request line to
      # resolve a URL from — an EMPTY captured head included, which used to resolve to the flow's
      # own target base and hand back `curl 'https://h.test'`, a request nobody made.
      # Split from `show_curl` so the serialization is reachable without the abort/IO around it.
      private def self.curl_command_for(detail : Store::FlowDetail) : String?
        row = detail.row
        Export::Curl.text(String.new(request_wire_bytes(detail)),
          Repeater::FlowRequest.build_target(row.scheme, row.host, row.port))
      end

      # request head + body as one buffer — the "wire" `Export::Curl` parses, and what the
      # TUI's copy menu feeds it (`HistoryView#request_wire`).
      private def self.request_wire_bytes(detail : Store::FlowDetail) : Bytes
        body = detail.request_body
        head = Repeater::FlowRequest.export_head(detail)
        return head if body.nil? || body.empty?
        buf = Bytes.new(head.size + body.size)
        head.copy_to(buf)
        body.copy_to(buf + head.size)
        buf
      end

      # Why the one-sided flags and this --format cannot be asked for together, or nil.
      #
      # Both formats below write a shape that is not per-side, so a silently ignored flag would
      # hand back a document the operator did not ask for and has no way to tell apart from the
      # one they did.
      # `--headers-only` / `--max-body` shape the two READING views. Every other format is a
      # document with a contract of its own — `raw` is the exact bytes, `har` a whole entry, the
      # code formats a request that has to run — and a cut body would break each of them quietly.
      def self.show_cap_error(format : Symbol, cap : BodyCap) : String?
        return nil if cap.whole? || format.in?(:text, :json)
        "#{cap.flag} applies to --format text and json — --format #{format} writes the whole message"
      end

      private def self.show_side_error(format : Symbol, req_only : Bool, resp_only : Bool) : String?
        return "--request-only and --response-only are mutually exclusive" if req_only && resp_only
        # A HAR entry is a request AND its response; there is no half-entry shape to emit.
        if format == :har && (req_only || resp_only)
          return "--format har writes a whole entry — --request-only/--response-only don't apply"
        end
        if format == :transcript && (req_only || resp_only)
          return "--format transcript writes the whole exchange — --request-only/--response-only don't apply"
        end
        # `--format curl` (and the code/PoC serializers) are the REQUEST, always: there is no
        # curl command — nor Python/fetch/Go/httpie snippet, nor CSRF PoC — for a response.
        # `--request-only` is therefore redundant-but-honest and allowed; `--response-only`
        # asks for something that does not exist, so say so rather than print the request the
        # operator explicitly excluded.
        if REQUEST_CODE_FORMATS.includes?(format) && resp_only
          return "--format #{format} writes the REQUEST as code — --response-only has nothing to emit"
        end
        nil
      end

      # The `--format` values that serialize the REQUEST into another tool's shape — curl, the
      # four client-code snippets, and the CSRF PoC. All are request-only (see `show_side_error`)
      # and all share the socket caveat (see `show_code`).
      REQUEST_CODE_FORMATS = [:curl, :python, :fetch, :go, :httpie, :csrf]

      # The captured WebSocket transcript `show` renders (text, `--format json` and the HAR
      # entry's `_webSocketMessages` all read it), fetched while the store is still open.
      #
      # UNCONDITIONAL, and that is the whole content of this method (#742). It used to read
      # `d && d.row.status == 101 ? store.ws_messages(id) : []` — the HTTP/1.1 handshake's
      # status standing in for "is this a socket". An RFC 8441 extended CONNECT (#733) is
      # answered `200`, so `gori run show` on a WebSocket captured over h2 printed the CONNECT
      # exchange and not one of the frames sitting in the table beside it. `ws_messages`
      # already answers with an empty array for a flow that is not a socket, so the gate only
      # ever bought one query — and cost the feature.
      #
      # `match` is `--ws-match`'s clause (`QL.ws_match`), applied in SQL.
      def self.show_ws_messages(store : Store, detail : Store::FlowDetail?,
                                match : QL::SqlTerm? = nil) : Array(Store::WsMessage)
        detail ? store.ws_messages(detail.row.id, match: match) : [] of Store::WsMessage
      end

      # One flow as a one-entry HAR 1.2 log. A flow HAR cannot represent is an ERROR here,
      # not an empty log: the listing can skip and count, but `show <id> --format har` named
      # this flow, so silently handing back `entries: []` would answer a different question.
      # `ws_msgs` is already in hand: `cmd_show` fetches it before closing the store, because a
      # socket's messages are what the entry is mostly FOR.
      private def self.show_har(detail : Store::FlowDetail,
                                ws_msgs : Array(Store::WsMessage)) : Nil
        # The refusal names the REAL cause where the store has one: a flow gori itself
        # refused to send carries it in `error` ("request framing rejected: …"), and
        # "has no captured response" alone reads like the origin's fault.
        because = detail.error.presence.try { |e| " (#{e})" } || ""
        case Export::Har.skip_reason(detail, ws_msgs.size)
        in Export::Har::Skip::WebSocket
          abort "gori run show: flow ##{detail.row.id} is a WebSocket flow with no captured messages — " \
                "the entry would carry the handshake and no traffic (use --format json or raw)"
        in Export::Har::Skip::NoResponse
          abort "gori run show: flow ##{detail.row.id} has no captured response — a HAR entry requires one#{because}"
        in Export::Har::Skip::Incomplete
          abort "gori run show: flow ##{detail.row.id} did not complete — HAR cannot record a partial response, " \
                "so the entry would read as a successful exchange#{because} (use --format json or raw)"
        in Nil
          # exportable
        end
        report = Export::Har.log(STDOUT, [detail], ws: ->(_id : Int64) { ws_msgs })
        STDOUT.puts
        report.notes.each { |n| STDERR.puts "gori run show: #{n}" }
      end

      # `raw` is the format whose whole promise is that the bytes ARE the message ("exact
      # bytes" in the --format help), which is what makes a body the capture cap cut short
      # invisible HERE and nowhere else: nothing in the octets says they stop early, and the
      # head above them still declares the length the origin sent, so the shortfall reads as
      # the origin's. Every sibling format already says so — `show_text` inline, `show_har`
      # and the code formats on STDERR — and this one is the one an operator pipes into a
      # file and diffs. On STDERR, like those, so STDOUT stays byte-pure.
      #
      # An interim 1xx the origin sent before the final response (`Store::Interims`) is written
      # ahead of it, in wire order, when gori relayed it: those octets reached the client first.
      # One the client never received (an HTTP/1.0 client) is left out of the bytes and named on
      # STDERR; `--format json` lists it with `relayed: false`.
      private def self.show_raw(detail : Store::FlowDetail, req : Bool, resp : Bool,
                                interims : Store::Interims? = nil) : Nil
        write_raw(STDOUT, detail, req, resp, interims)
        STDOUT.flush
        raw_truncation_notes(detail, req, resp, interims).each { |n| STDERR.puts "gori run show: #{n}" }
      end

      # The octets `--format raw` prints, in the order they crossed the wire.
      private def self.write_raw(io : IO, detail : Store::FlowDetail, req : Bool, resp : Bool,
                                 interims : Store::Interims?) : Nil
        if req
          io.write(detail.request_head)
          if b = detail.request_body
            io.write(b)
          end
        end
        if resp
          io.write(interims.relayed_wire) if interims
          if h = detail.response_head
            io.write(h)
          end
          if b = detail.response_body
            io.write(b)
          end
        end
      end

      # What `--format raw` left out, one line per side, or empty when the bytes are whole.
      # A separate function for the same reason `socket_curl_note` is one: the sentence is the
      # part worth pinning down, and it is testable without capturing STDERR.
      #
      # Keyed on the side actually PRINTED — `--request-only` on a flow whose response was
      # capped must not warn about bytes it did not write.
      private def self.raw_truncation_notes(detail : Store::FlowDetail, req : Bool, resp : Bool,
                                            interims : Store::Interims? = nil) : Array(String)
        notes = [] of String
        if resp && (note = interims.try(&.unrelayed_note))
          notes << "flow ##{detail.row.id}: #{note}; they are not in these bytes (--format json lists them)"
        end
        if resp && (note = interims.try(&.omitted_note))
          notes << "flow ##{detail.row.id}: #{note}"
        end
        {"request"  => req && detail.request_body_truncated?,
         "response" => resp && detail.response_body_truncated?}.each do |side, capped|
          next unless capped
          notes << "flow ##{detail.row.id}'s #{side} body was truncated at the capture cap — " \
                   "these bytes are the stored prefix, not the whole body " \
                   "(--format json reports the whole body's size as source_size)"
        end
        notes
      end

      # `cap` (`--headers-only` / `--max-body`) is a COMPACT view: the heads and the capped bodies,
      # and nothing derived from the bodies — the point of the flag is a flow that prints in a
      # screen, and an SSE stream's events or a socket's frames are the same bulk again. A derived
      # section with a count is still NAMED, so its absence is never read as "there was none".
      private def self.show_text(detail : Store::FlowDetail, req : Bool, resp : Bool,
                                 ws_msgs : Array(Store::WsMessage), cap : BodyCap = BodyCap.new,
                                 interims : Store::Interims? = nil) : Nil
        # FIRST, above the bytes it is about: what gori DID to this exchange that the bytes
        # cannot show — a Match&Replace rule it could not run, a request the origin invented.
        # The WebSocket half of this has been readable here since #518 (`[gori] …` rows in the
        # message list); an HTTP flow now carries the same statement on the row itself.
        advisories = detail.row.advisories
        unless advisories.empty?
          puts "=== GORI ADVISORY ==="
          advisories.each { |a| puts "! #{CLI::Output.term_safe_multiline(a)}" }
          puts ""
        end
        # Which Match&Replace rules changed what follows (#1589); `--original` prints what they replaced.
        if refs = detail.row.rewritten_by
          puts "rewritten by Match&Replace #{refs.join(", ")} (--original shows the bytes before, where kept)"
          puts ""
        end
        if req
          puts "=== REQUEST (#{detail.http_version}) ==="
          print_message_text(detail.request_head, display_body(detail.request_head, detail.request_body), detail.request_body, cap)
          puts "  [request body truncated]" if detail.request_body_truncated?
        end
        if resp
          puts "" if req
          if interims
            print_interims_text(interims)
            puts ""
          end
          puts "=== RESPONSE ==="
          if err = detail.error
            puts "error: #{CLI::Output.term_line(err)}"
          end
          if h = detail.response_head
            print_message_text(h, display_body(h, detail.response_body), detail.response_body, cap)
            puts "  [response body truncated]" if detail.response_body_truncated?
          elsif detail.error.nil?
            puts "(no response captured)"
          end
          unless ws_msgs.empty?
            puts ""
            if cap.whole?
              puts "=== WEBSOCKET MESSAGES (#{ws_msgs.size}) ==="
              ws_msgs.each { |m| puts ws_message_text(m) }
            else
              puts "=== WEBSOCKET MESSAGES (#{ws_msgs.size}) — not printed under #{cap.flag} ==="
            end
          end
          if (events = sse_events_of(detail)) && !events.empty?
            puts ""
            if cap.whole?
              puts "=== SSE EVENTS (#{events.size}) ==="
              events.each_with_index { |e, i| puts sse_event_text(e, i, detail.event_times) }
            else
              puts "=== SSE EVENTS (#{events.size}) — not printed under #{cap.flag} ==="
            end
          end
        end
        print_decoded_text(detail, req, resp, ws_msgs) if cap.whole?
      end

      # The interim 1xx heads that preceded the response, above it and in wire order.
      private def self.print_interims_text(interims : Store::Interims) : Nil
        interims.heads.each_with_index do |h, i|
          puts "" if i > 0
          relayed = h.relayed? ? "" : ", not relayed to the client"
          puts "=== INTERIM #{h.status} (#{i + 1} of #{interims.heads.size}#{relayed}) ==="
          print_message_text(h.head, nil)
        end
        if note = interims.omitted_note
          puts "  [#{note}]"
        end
      end

      # Parsed SSE events when the response is a text/event-stream, else nil. Like
      # the TUI EVENTS pane, this is a derived view over the decoded response body.
      private def self.sse_events_of(detail : Store::FlowDetail) : Array(Sse::Event)
        Sse.from_response(detail.response_head, detail.response_body)
      end

      private def self.sse_event_text(e : Sse::Event, idx : Int32, times : Array(Int64)? = nil) : String
        String.build do |io|
          io << "#" << (idx + 1)
          if ms = Sse.offset_ms(times, idx)
            io << " +"
            io.printf("%.3f", ms / 1000.0)
            io << 's'
          end
          # The origin wrote `event:` and `id:` too, so they are escaped like the data.
          e.type.try { |t| io << " type=" << CLI::Output.term_safe(t) }
          e.id.try { |i| io << " id=" << CLI::Output.term_safe(i) }
          io << " retry=" << e.retry if e.retry
          e.data.each_line { |l| io << "\n  " << CLI::Output.term_safe_multiline(l.scrub) }
        end
      end

      # Decoded-protocol sections (SAML / JWT / GraphQL / form params) — derived views
      # over the stored bytes, mirroring the History decoded panes. Printed after the
      # request/response so `gori run show` surfaces the same decodes as the TUI. Scans
      # only the side(s) the `req`/`resp` flags include (so --request-only doesn't leak
      # a response-side token); the query is request-side, so it's gated under `req`.
      private def self.print_decoded_text(detail : Store::FlowDetail, req : Bool, resp : Bool,
                                          ws_msgs : Array(Store::WsMessage) = [] of Store::WsMessage, io : IO = STDOUT) : Nil
        tgt = req ? detail.row.target : ""
        rh, rb = req ? detail.request_head : nil, req ? detail.request_body : nil
        sh, sb = resp ? detail.response_head : nil, resp ? detail.response_body : nil
        if doc = Saml.from_flow(tgt, rh, rb, sh, sb)
          io.puts ""
          # The summary carries the decoded RelayState, and the JWT heading the token's `alg`:
          # captured text, escaped like the bodies under them.
          io.puts CLI::Output.term_safe("=== SAML (#{Saml.summary(doc)}) ===")
          io.puts CLI::Output.term_safe_multiline(Saml.pretty_xml(doc.xml).scrub)
        end
        jwts = Jwt.from_flow(tgt, rh, rb, sh, sb)
        unless jwts.empty?
          io.puts ""
          io.puts "=== JWT (#{jwts.size}) ==="
          jwts.each do |f|
            io.puts CLI::Output.term_safe("▸ #{f.location}#{(b = f.brief) ? " · #{b}" : ""}")
            io.puts CLI::Output.term_safe_multiline(f.decoded.scrub)
          end
        end
        if op = Graphql.from_flow(tgt, rh, rb)
          io.puts ""
          # The parse-failure heading also names the capture cap when that is what cut the
          # body — `detail` knows it and `Graphql` (which sees only bytes) cannot.
          if note = op.note
            capped = detail.request_body_truncated? ? "; body truncated at the capture cap" : ""
            io.puts CLI::Output.term_safe("=== GRAPHQL (parse failed: #{note}#{capped}) ===")
          else
            io.puts "=== GRAPHQL ==="
          end
          io.puts CLI::Output.term_safe_multiline(Graphql.display(op).scrub)
        end
        # A subscription's document travels in a FRAME, not in a body — so the section that
        # names the flow's GraphQL has to be fed from the transcript for a 101 flow, or a
        # WebSocket carrying GraphQL prints exactly what one carrying none prints.
        ws_ops = GraphqlWs.from_messages(ws_msgs)
        unless ws_ops.empty?
          io.puts ""
          io.puts CLI::Output.term_safe("=== GRAPHQL over WEBSOCKET (#{GraphqlWs.summary(ws_ops)}) ===")
          io.puts CLI::Output.term_safe_multiline(GraphqlWs.display(ws_ops).scrub)
        end
        # …and every other real-time framing the transcript carries (Socket.IO / SignalR /
        # STOMP / SockJS / Action Cable). Same reason, same source: the envelope is in the
        # FRAMES, so a headless reader that only ever saw heads and bodies saw none of it.
        # The negotiated subprotocol is a hint only, and is read from whichever head is
        # included — `--response-only` still decodes, it just decodes without the hint.
        ws_frames = WsProto.from_messages(ws_msgs, WsProto.subprotocols(rh, sh))
        unless ws_frames.empty?
          io.puts ""
          io.puts CLI::Output.term_safe("=== WEBSOCKET PROTOCOL (#{WsProto.summary(ws_frames)}) ===")
          io.puts CLI::Output.term_safe_multiline(WsProto.display(ws_frames).scrub)
        end
        # RPC and LLM pair a request with its reply: with a side excluded, a call would read as
        # unanswered, so neither prints.
        if req && resp && (ex = JsonRpc.from_flow(rh, rb, sh, sb))
          io.puts ""
          io.puts CLI::Output.term_safe("=== RPC (#{JsonRpc.summary(ex)}) ===")
          io.puts CLI::Output.term_safe_multiline(JsonRpc.display(ex))
        end
        if req && resp && (call = LlmCall.from_flow(rh, rb, sh, sb))
          io.puts ""
          io.puts CLI::Output.term_safe("=== LLM (#{LlmCall.summary(call)}) ===")
          io.puts CLI::Output.term_safe_multiline(LlmCall.display(call))
        end
        if fields = FormData.from_flow(tgt, rh, rb)
          io.puts ""
          io.puts "=== PARAMS (#{fields.size}) ==="
          fields.each { |f| io.puts CLI::Output.term_safe_multiline("#{f.source == :query ? "?" : " "} #{f.name} = #{(n = f.note) ? "(#{n})" : f.value}".scrub) }
        end
      end

      # The JSON counterpart of print_decoded_text — emits `saml` / `jwt` / `graphql` /
      # `form_params` onto the open flow object via the shared DecodedView emitter (so
      # CLI and MCP stay in lockstep). Scans only the req/resp-included side(s); unclipped
      # (a script can read whole values, unlike the LLM-bounded MCP path).
      private def self.emit_decoded_json(j : JSON::Builder, detail : Store::FlowDetail, req : Bool, resp : Bool,
                                         ws_msgs : Array(Store::WsMessage) = [] of Store::WsMessage) : Nil
        DecodedView.emit_json(j, target: req ? detail.row.target : "",
          req_head: req ? detail.request_head : nil, req_body: req ? detail.request_body : nil,
          resp_head: resp ? detail.response_head : nil, resp_body: resp ? detail.response_body : nil,
          ws_messages: ws_msgs, paired: req && resp)
      end

      # Schema-less protobuf tree for an application/grpc body. Framed by
      # `Proxy::H2::Grpc.messages`, then each non-trailer / non-compressed payload
      # is decoded by `Gori::Protobuf`. Compressed payloads stay opaque (not
      # protobuf until inflated); grpc-web trailer frames become header maps.
      # Omitted entirely when the head is not gRPC — so ordinary HTTP flows stay free of an
      # empty shell. A gRPC head whose body does NOT frame is a different thing and is now
      # reported: the guard used to be `msgs.empty?`, so a deliberately-wrong length prefix
      # (one of the standard gRPC parser tests) made the whole object VANISH, which reads
      # identically to "this flow is not gRPC". A trailing partial frame went the same way,
      # with no count of what was left over. The raw body was stored correctly either way
      # (P7) — this was only the report the operator reads.
      #
      # `target`/`request` opt into the `.proto` lens (#823) when the project has a descriptor
      # set loaded: the flow's `/package.Service/Method` names the message type, and each
      # payload then carries a `schema` object ALONGSIDE its raw `protobuf` tree — never
      # instead of it. With no schema loaded the output is byte-identical to before.
      #
      # A Connect call (#1632) is deframed here too: a stream's envelope, or a unary protobuf
      # body as its one message — `request_head` is what names a unary call.
      private def self.emit_grpc_messages_json(j : JSON::Builder, request_head : Bytes?,
                                               head : Bytes?, body : Bytes?,
                                               target : String? = nil, request : Bool = true) : Nil
        return if head.nil? || body.nil? || body.empty?
        ct = MediaType.of(head)
        # `scan_wire` underneath: grpc-web-text carries the frames base64-encoded on the wire,
        # and any body may sit under a `Content-Encoding`.
        msgs, residual = Proxy::H2::Grpc.scan_call(request_head, head, body) || return
        return if msgs.empty? && residual == 0
        binding = Protobuf::Schemas.resolve(target, request: request)
        j.field "grpc_messages" do
          j.object do
            j.field "count", msgs.size
            if b = binding
              j.field "schema_method", b.method.path
              j.field "schema_message", b.type.full_name
            end
            if residual > 0
              j.field "residual_bytes", residual
              # ONE author for the sentence (`Grpc.framing_error`): it was hand-copied here and
              # into `Mcp::Serialize`, which is how two surfaces come to describe one body
              # differently.
              j.field "framing_error", Proxy::H2::Grpc.framing_error(residual)
            end
            # The CALL's outcome when grpc-web put it in this body. Native gRPC ends in HTTP/2
            # trailers, which are already in the head this projection sits beside; grpc-web has
            # none, so without this the one fact that separates a granted call from a denied one
            # (the HTTP status is 200 for both) was reachable only by hand-parsing a trailer
            # frame's `headers` map further down.
            gs, gm = Proxy::H2::Grpc.trailer_status(ct, msgs)
            if gs
              j.field "grpc_status", gs
              j.field "grpc_status_name", Proxy::H2::Grpc.status_name(gs)
              j.field "grpc_message", gm.scrub if gm
            end
            # One output budget for the whole body, not one per message (`Protobuf::JsonBudget`).
            budget = Protobuf::JsonBudget.new
            encoding = Proxy::H2::Grpc.encoding(head)
            plains = Proxy::H2::Grpc.payloads(msgs, encoding)
            j.field "messages" do
              j.array do
                msgs.each_with_index do |m, i|
                  plain = plains[i]
                  j.object do
                    j.field "index", i
                    j.field "compressed", m.compressed
                    j.field "trailer", m.trailer
                    j.field "size", m.data.size
                    j.field "end_stream", true if m.end_stream
                    # The codec a compressed message was inflated with, and what it inflated to
                    # (#1629) — the same projection the TUI and MCP `get_flow` make.
                    if m.compressed && !m.trailer
                      j.field "encoding", encoding if encoding
                      j.field "inflated_size", plain.size if plain.is_a?(Bytes)
                    end
                    if m.trailer
                      # grpc-web TRAILER frame: ASCII headers, not protobuf.
                      j.field "headers" do
                        j.object do
                          Proxy::H2::Grpc.trailer_headers(m.data).each do |k, v|
                            j.field k, v.scrub
                          end
                        end
                      end
                    elsif plain.is_a?(String)
                      # Honour the 0x01 flag: a compressed payload that did not inflate (an
                      # unknown codec, a corrupt stream, a bomb) is not a protobuf message.
                      j.field "note", "compressed payload — not decoded as protobuf: #{plain}"
                      j.field "bytes", Base64.strict_encode(m.data)
                    elsif m.json
                      # A Connect `+json` payload or end-stream message: JSON text, not protobuf.
                      MCP::Serialize.emit_connect_json(j, plain)
                    else
                      decoded = Protobuf.decode(plain)
                      j.field "protobuf" do
                        decoded.to_json(j, budget)
                      end
                      # The lens, beside the raw tree and never over it (P7): `protobuf` stays
                      # the octet-level report that names every reading a payload fits, and
                      # `schema` is what one `.proto` says about the same bytes.
                      if b = binding
                        j.field "schema" do
                          Protobuf::Lens.emit_json(j, decoded, b.schema, b.type)
                        end
                      end
                    end
                  end
                end
              end
            end
          end
        end
      end

      # A Connect call (#1632) and its outcome — the same `connect` object as MCP `get_flow`:
      # `code`/`message` when it failed, from a unary error body or a stream's end-stream
      # message. For unary Connect, only the request's `connect-protocol-version` says the flow
      # is an RPC at all.
      private def self.emit_connect_json(j : JSON::Builder, detail : Store::FlowDetail) : Nil
        return unless Proxy::H2::Connect.call?(detail.request_head)
        j.field "connect" do
          j.object do
            streaming = Proxy::H2::Connect.streaming?(MediaType.of(detail.request_head))
            j.field "streaming", streaming
            # A stream cut before its end-stream message has no outcome — and must not read as
            # one that ended cleanly. false too for one answered with no stream at all.
            if streaming
              j.field "end_stream", !!Proxy::H2::Connect.end_stream?(detail.response_head, detail.response_body)
            end
            if o = Proxy::H2::Connect.outcome(detail.request_head, detail.row.status,
                 detail.response_head, detail.response_body)
              j.field "code", o.code.scrub
              j.field "message", o.message.try(&.scrub) if o.message
            end
          end
        end
      end

      # "→ out" (client→server) / "← in" (server→client). Text frames print their
      # (scrubbed) payload; binary frames print a size + short hex preview.
      private def self.ws_message_text(m : Store::WsMessage) : String
        arrow = m.direction == "out" ? "→" : "←"
        arrow += " [injected]" if m.injected? # gori wrote it into the live socket (#1630)
        # `Store::WsMessage#shape_note` / `#control_detail`, not a local copy: the TUI's History
        # pane reads the same two, and a helper it calls cannot live under `CLI::`. `term_safe`
        # stays HERE because it is this surface's question — these bytes are about to be written
        # to a real terminal.
        shape = m.shape_note
        if m.control?
          "#{arrow} #{shape} #{Output.term_safe(m.control_detail)}"
        elsif m.text?
          "#{arrow}#{shape.empty? ? "" : " #{shape}"} #{CLI::Output.term_safe_multiline(String.new(m.payload).scrub)}"
        else
          preview = m.payload[0, {m.payload.size, 16}.min].hexstring
          "#{arrow}#{shape.empty? ? "" : " #{shape}"} [binary #{m.payload.size}B] #{preview}#{m.payload.size > 16 ? "…" : ""}"
        end
      end

      # `cap` makes the same compact view as `show_text`: capped body objects, and the sections
      # derived from bodies left out — except that a transcript's COUNT stays, as an object with
      # `omitted: true`, so a script can still tell "had frames" from "had none".
      private def self.show_json(detail : Store::FlowDetail, req : Bool, resp : Bool,
                                 ws_msgs : Array(Store::WsMessage), cap : BodyCap = BodyCap.new,
                                 interims : Store::Interims? = nil) : String
        JSON.build do |j|
          j.object do
            j.field "flow" do
              CLI::Output.flow_row_fields(j, detail.row)
            end
            j.field "http_version", detail.http_version
            # The normalised cache signal (#1247), from the response head in hand — the same
            # `Gori::CacheStatus` classifier the QL `cache:` field and MCP `get_flow` use, so a
            # `gori run history -q cache:hit` listing and `gori run show` agree about a flow.
            j.field "cache", Gori::CacheStatus.classify(detail.response_head).token
            # `Serialize.flow_detail` wraps this same field in `text()`; here it was raw. A
            # capture failure's text quotes bytes the origin sent (a malformed status line, a
            # header the codec refused), so it is captured data — see `Output.json_captured`.
            CLI::Output.json_captured(j, "error", detail.error)
            emit_connect_json(j, detail)
            emit_decoded_json(j, detail, req, resp, ws_msgs) if cap.whole?
            if req
              j.field "request" do
                j.object do
                  j.field "head", scrub(detail.request_head)
                  emit_lossy_head_json(j, detail.request_head)
                  emit_body_json(j, "body", detail.request_head, detail.request_body, detail.request_body_truncated?, cap,
                    source_size: detail.request_body_truncated? ? detail.request_wire_body_size : nil)
                  if cap.whole?
                    emit_grpc_messages_json(j, detail.request_head, detail.request_head, detail.request_body,
                      detail.row.target, request: true)
                  end
                end
              end
            end
            if resp
              j.field "response" do
                j.object do
                  emit_interims_json(j, interims) if interims
                  j.field "head", scrub(detail.response_head)
                  emit_lossy_head_json(j, detail.response_head)
                  emit_body_json(j, "body", detail.response_head, detail.response_body, detail.response_body_truncated?, cap,
                    source_size: detail.response_body_truncated? ? detail.response_wire_body_size : nil)
                  if cap.whole?
                    emit_grpc_messages_json(j, detail.request_head, detail.response_head, detail.response_body,
                      detail.row.target, request: false)
                  end
                end
              end
              emit_show_ws_json(j, ws_msgs, cap)
              emit_show_sse_json(j, detail, cap)
            end
          end
        end
      end

      # The interim 1xx heads before the final response — the same `interim` / `interim_omitted`
      # pair MCP `get_flow` emits, present only on a flow that had one. `relayed` is false for a
      # head the client never received.
      private def self.emit_interims_json(j : JSON::Builder, interims : Store::Interims) : Nil
        j.field "interim" do
          j.array do
            interims.heads.each do |h|
              j.object do
                j.field "status", h.status
                j.field "relayed", h.relayed?
                j.field "head", scrub(h.head)
              end
            end
          end
        end
        j.field "interim_omitted", interims.omitted if interims.omitted > 0
      end

      # A WebSocket flow's transcript for `show --format json`. Under `--headers-only` /
      # `--max-body` only its count, with `omitted: true` — the frames are the same bulk the flag
      # exists to keep out, and a missing key would read as "no frames".
      private def self.emit_show_ws_json(j : JSON::Builder, ws_msgs : Array(Store::WsMessage), cap : BodyCap) : Nil
        return if ws_msgs.empty?
        unless cap.whole?
          j.field("ws_messages") { j.object { j.field "count", ws_msgs.size; j.field "omitted", true } }
          return
        end
        j.field "ws_messages" do
          j.object do
            j.field "count", ws_msgs.size
            j.field "truncated", false
            j.field "messages" do
              j.array do
                ws_msgs.each do |m|
                  j.object do
                    j.field "direction", m.direction
                    j.field "opcode", m.opcode
                    j.field "injected", true if m.injected? # present only when gori wrote it (#1630)
                    m.emit_shape_json(j)
                    if m.text?
                      j.field "text", String.new(m.payload).scrub
                      # See emit_ws_result: JSON cannot carry a byte that is not valid
                      # UTF-8, and those bytes are the §8.1/§5.6 test case.
                      j.field "base64", Base64.strict_encode(m.payload) unless String.new(m.payload).valid_encoding?
                    else
                      j.field "binary", true
                      j.field "size", m.payload.size
                      j.field "base64", Base64.strict_encode(m.payload)
                    end
                  end
                end
              end
            end
          end
        end
      end

      # A head that is not valid UTF-8 loses its 8-bit octets to `scrub` above, so the exact
      # bytes ride beside it in the `<field>_lossy` + `<field>_base64` shape `get_flow` and
      # `gori run repeater --format json` already use.
      private def self.emit_lossy_head_json(j : JSON::Builder, head : Bytes?) : Nil
        return if head.nil? || String.new(head).valid_encoding?
        j.field "head_lossy", true
        j.field "head_base64", Base64.strict_encode(head)
      end

      # An event-stream response's parsed events for `show --format json`; count-only under a
      # cap, like the WebSocket transcript above.
      private def self.emit_show_sse_json(j : JSON::Builder, detail : Store::FlowDetail, cap : BodyCap) : Nil
        events = sse_events_of(detail)
        return if events.empty?
        unless cap.whole?
          j.field("sse_events") { j.object { j.field "count", events.size; j.field "omitted", true } }
          return
        end
        j.field "sse_events" do
          j.object do
            j.field "count", events.size
            # Same cap/expression as the MCP serializer (mcp/serialize.cr
            # `emit_sse_events`) — was hardcoded `false` here, so a caller
            # reading only `sse_events` (the point of --format json) had no
            # signal the array was clipped.
            j.field "truncated", events.size > MCP::Serialize::SSE_EVENTS_MAX
            j.field "events" do
              j.array do
                events.each_with_index do |e, i|
                  j.object do
                    j.field "type", e.type
                    j.field "id", e.id
                    j.field "retry", e.retry
                    # As MCP `get_flow` reports it (mcp/serialize.cr `emit_sse_events`).
                    Sse.offset_ms(detail.event_times, i).try { |ms| j.field "t_ms", ms }
                    j.field "data", e.data.scrub
                  end
                end
              end
            end
          end
        end
      end
    end
  end
end
