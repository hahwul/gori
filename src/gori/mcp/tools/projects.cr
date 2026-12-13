require "json"
require "../../project_registry"
require "../../paths"
require "../../capture_lock"
require "../../open_lock"
require "../../store"
require "../../env"

module Gori
  module MCP
    class Tools
      # --- project lifecycle --------------------------------------------------

      private def registry : ProjectRegistry
        ProjectRegistry.new(Paths.projects_dir)
      end

      # `ProjectRegistry#find` for a tool argument: the project, nil when nothing matches, or
      # the INVALID_ARGUMENT a name that addresses two projects gets (#1163). The refusal is
      # the registry's own sentence — it names each candidate's short id and slug — so the
      # agent can retry with a handle that is unique instead of reading a bare not-found.
      private def find_project(reg : ProjectRegistry, name : String, field : String) : (Project | Result)?
        reg.find(name)
      rescue ex : ProjectRegistry::Ambiguous
        err(ex.message || "ambiguous project name", "INVALID_ARGUMENT", field: field)
      end

      # PROJECT_BUSY while any background job is still running, or nil. Switching, unbinding or
      # deleting a project mid-job would repoint @store (and thus record_history writes) out
      # from under the running fiber, so all three refuse until jobs settle — and the refusal
      # names the running kinds, so an agent stops the job that is actually running (#1556).
      private def jobs_busy(action : String) : Result?
        kinds = [] of String
        {fuzz: @jobs, mine: @mine_jobs, discover: @discover_jobs, sequence: @sequence_jobs, authorize: @authorize_jobs,
         background: @bg_jobs}.each do |kind, jobs|
          kinds << kind.to_s if jobs.each_value.any?(&.live?)
        end
        return if kinds.empty?
        busy("cannot #{action} while #{kinds.join(", ")} job(s) are running; stop them first")
      end

      # How many projects one `list_projects` page carries, and the ceiling a caller may raise
      # it to. A host accumulates a project per worktree — several hundred is ordinary — and
      # serialising every one of them ran past an MCP client's per-tool-result budget, which
      # spilled the listing to a temp file instead of handing it to the agent (#1085). The
      # registry orders most-recently-active first, so the default page is the useful end of
      # the list; `query` and `offset` reach the rest.
      MCP_PROJECTS_DEFAULT =  50
      MCP_PROJECTS_MAX     = 500

      private def project_list_args(h) : {Page, String?}
        page = page_args(h, PageLimit.new(MCP_PROJECTS_DEFAULT, MCP_PROJECTS_MAX))
        query = begin
          str(h, "query").try(&.strip).presence
        rescue ex : Gori::Error
          raise ArgError.new(ex.to_s, "query")
        end
        {page, query}
      end

      private PROJECT_ROW = {
        type:       "object",
        required:   %w[name id slug db_path db_size flows issues current workspace tags],
        properties: {
          name:              {type: "string"},
          id:                {type: %w[string null]},
          slug:              {type: "string"},
          db_path:           {type: "string"},
          db_size:           {type: "integer"},
          flows:             {type: %w[integer null]},
          issues:            {type: %w[integer null]},
          current:           {type: "boolean"},
          workspace:         {type: %w[string null]},
          tags:              {type: "array", items: {type: "string"}},
          last_modified:     {type: "integer"},
          last_modified_iso: {type: "string"},
        },
      }

      private PROJECTS_OUTPUT = {
        type:       "object",
        required:   %w[bound current_db_path current_project current_project_slug current_project_id projects_root projects returned offset limit total total_projects has_more next_offset],
        properties: {
          bound:                {type: "boolean"},
          current_db_path:      {type: %w[string null]},
          current_project:      {type: %w[string null]},
          current_project_slug: {type: %w[string null]},
          current_project_id:   {type: %w[string null]},
          projects_root:        {type: "string"},
          projects:             {type: "array", items: PROJECT_ROW},
          query:                {type: "string"},
          note:                 {type: "string"},
          total_projects:       {type: "integer"},
          returned:             {type: "integer"},
          offset:               {type: "integer"},
          limit:                {type: "integer"},
          total:                {type: "integer"},
          has_more:             {type: "boolean"},
          next_offset:          {type: %w[integer null]},
          cut_by:               {type: "string"},
          requested_limit:      {type: "integer"},
          requested_offset:     {type: "integer"},
          pagination_warning:   {type: "string"},
        },
      }

      @[Tool("list_projects", unbound: true)]
      private def list_projects(h) : Result
        pg, query = project_list_args(h)
        needle = ProjectRegistry.needle(query)

        # `entries` reads each project's sidecars ONCE and carries them to both the match and
        # the row they feed; `Entry#matches?` is the same predicate `gori run project list
        # --query` narrows with, so the two surfaces cannot disagree about what "acme" means.
        entries = registry.entries
        matched = needle ? entries.select(&.matches?(needle)) : entries
        page = pg.offset < matched.size ? matched[pg.offset, Math.min(pg.limit, matched.size - pg.offset)] : matched[0, 0]
        current = @db_path
        # The PAGE, not the registry (#2021): `db_size` cannot say which projects hold traffic
        # (an empty database is larger than one with a few flows), and an agent on an empty
        # bound project needs to find the one that has some. Counting every database on the
        # host is the cost #1085 removed; one read-only aggregate per row about to be returned
        # is the cost `gori run project list` already pays (`Store.project_census`, which
        # migrates nothing and puts the mtimes back, so listing does not reorder the registry).
        #
        # The project this server serves is counted through its own open store instead: a census
        # restores the file's mtimes afterwards, and on the one database being written right now
        # that could set its activity time back past a write that landed during the read.
        #
        # Inside the row, so only a row that is serialized is counted: the reply budget can cut
        # the page short, and a database opened for a row then dropped is a wasted open on the
        # one fiber this server has. Paths compared canonical, so a `--db` spelled relative or
        # through a symlink (`/tmp` vs `/private/tmp`) still finds the bound row.
        bound = unbound? ? nil : current.try { |c| Paths.canonical_file(c) }
        parts = fit_rows(page) do |rj, e, _|
          p = e.project
          census = bound && Paths.canonical_file(p.db_path) == bound ? bound_census : Store.project_census(p.db_path)
          rj.object do
            rj.field "name", p.name
            rj.field "id", e.id
            rj.field "slug", e.slug
            rj.field "db_path", p.db_path
            rj.field "db_size", p.db_size
            # null = the read failed (locked, unreadable, half-created), NOT an empty project:
            # the same rule the CLI listing keeps, which never hides a project it could not count.
            rj.field "flows", census.flows
            rj.field "issues", census.issues
            rj.field "current", !current.nil? && p.db_path == current
            rj.field "workspace", e.workspace
            rj.field "tags", e.tags
            if lm = p.last_modified
              rj.field "last_modified", lm.to_unix
              rj.field "last_modified_iso", lm.to_rfc3339
            end
          end
        end
        cut = parts.size < page.size
        page = page.first(parts.size)
        Result.new(JSON.build do |j|
          j.object do
            j.field "bound", !unbound?
            j.field "current_db_path", current
            # The binding spelled out, not left to a `current:true` row that a narrowed or
            # paged listing need not carry any more. "Which project am I on?" is the most
            # common reason to call this tool, and it must not be answerable only by luck of
            # the page — the same reason `gori run project list` PINS the current row into
            # its own shortened default. Same three spellings project_info reports, so the
            # two orienting calls cannot name a project differently.
            j.field "current_project", @project_name
            j.field "current_project_slug", @project_slug
            j.field "current_project_id", @project_id
            j.field "projects_root", Paths.projects_dir
            j.field "query", query if query
            emit_page(j, pg, page.size, cut: cut)
            j.field "total", matched.size
            # The host's whole count beside the matched one, ALWAYS: an empty page under a
            # query otherwise reads as "this host has no projects", which is the answer that
            # sends an agent to create_project for a project that already exists.
            j.field "total_projects", entries.size
            emit_more(j, pg.offset + page.size < matched.size, pg.offset + page.size)
            if note = projects_listing_note(query, matched.size, entries.size, pg.offset, page.size)
              j.field "note", note
            end
            j.field("projects") { raw_rows(j, parts) }
          end
        end)
      end

      # The bound project's row counts, from the store already open. nil on a failed read, as
      # the census reports one, and each half on its own: `count?`, not `count`, which answers
      # a failed read with 0, and an issues read that fails leaves the flow count standing.
      private def bound_census : Store::ProjectCensus
        issues = begin
          store.count_issues.to_i64
        rescue
          nil
        end
        Store::ProjectCensus.new(store.count?, nil, issues)
      end

      # The one sentence a shortened listing owes its caller, or nil when the page IS the whole
      # answer. Three readings have to be closed, and each is the shape where an absence reads
      # as a finding: a query that matched nothing is not "this host has no projects", a page
      # with more behind it is not "these are all of them", and an empty page off the end of a
      # non-empty match is neither.
      private def projects_listing_note(query : String?, matched : Int32, total : Int32,
                                        offset : Int32, returned : Int32) : String?
        if query && matched.zero?
          return "no project matched query #{query.inspect}; this host has #{total} " \
                 "project#{total == 1 ? "" : "s"}. 'query' is a case-insensitive SUBSTRING of the " \
                 "display name, directory slug, short id, bound workspace path or a tag ('#TAG' matches a tag starting with TAG)"
        end
        if returned.zero? && matched > 0
          return "offset #{offset} is past the last of #{matched} matching project#{matched == 1 ? "" : "s"} " \
                 "— this empty page is the cursor, not the host"
        end
        nxt = offset + returned
        return nil if nxt >= matched
        "showing #{returned} of #{matched}, most-recently-active first — narrow with 'query', " \
        "or read the rest from offset:#{nxt}"
      end

      # Only an explicit empty list (including a JSON-encoded one) requests a clear.
      # A blank string also parses to zero entries, while "#" disappears during normalization.
      private def project_tags(h) : Array(String)?
        return nil unless present?(h, "tags")
        entries = str_list(h, "tags")
        tags = ProjectRegistry.normalize_tags(entries.flat_map(&.split(',')))
        if tags.empty? && (!entries.empty? || h["tags"].as_s?.try(&.blank?))
          raise Gori::Error.new("empty tags: omit 'tags' to keep existing labels or pass [] to clear them")
        end
        tags
      end

      private def create_project(h) : Result
        name = str(h, "name").presence
        return err("missing required 'name'", "INVALID_ARGUMENT", field: "name") unless name
        description = begin
          str(h, "description").to_s
        rescue ex : Gori::Error
          return err(ex.to_s, "INVALID_ARGUMENT", field: "description")
        end
        tags = begin
          project_tags(h)
        rescue ex : Gori::Error
          return err(ex.message || "invalid tags", "INVALID_ARGUMENT", field: "tags")
        end
        reg = registry
        # The registry reports created-vs-reopened (and materializes the DB, so the project
        # is immediately visible to list_projects/switch_project). Asking #find beforehand
        # instead would call a brand-new project a reopen whenever its name happens to be a
        # prefix of another project's short id.
        proj, created = reg.create_or_reopen(name, description, tags)

        # First-run UX: when the server has no project yet, bind immediately so the
        # agent can use traffic tools without a separate switch_project call.
        auto_bound = false
        if unbound?
          bind = bind_project(proj, reg, source: "create_project")
          return bind if bind.is_error
          auto_bound = true
        end

        Result.new(JSON.build do |j|
          j.object do
            j.field "name", proj.name
            j.field "id", reg.id_of(proj)
            j.field "slug", reg.slug_of(proj)
            j.field "db_path", proj.db_path
            j.field "tags", reg.tags_of(proj)
            j.field "created", created # false = reopened an existing same-name project
            j.field "switched", auto_bound
            if auto_bound
              # Same shape as switch_project's receipt, down to the always-null
              # `previous_project` (create only auto-binds from unbound): a client that parses
              # rebind receipts uniformly must not have to tell "key absent" from "was unbound".
              j.field "previous_project", nil
              j.field "note", rebind_note
              emit_project_description(j, receipt: true)
            end
          end
        end)
      rescue ex : ProjectRegistry::SidecarBusy
        busy(ex.to_s)
      rescue ex : ProjectRegistry::CreateWriteError
        err(ex.to_s, "INTERNAL")
      rescue ex : Gori::Error
        err(ex.message || "could not create project", "INVALID_ARGUMENT", field: "name")
      end

      @[Tool("switch_project", read_only: false, unbound: true, permission: "projects")]
      private def switch_project(h) : Result
        name = str(h, "project")
        if bool_arg(h, "unbind", false)
          return err("pass either 'project' or unbind:true, not both", "INVALID_ARGUMENT", field: "unbind") unless name.nil?
          return unbind_project
        end
        return err("missing required 'project' (or unbind:true to leave the current one)", "INVALID_ARGUMENT", field: "project") if name.nil? || name.strip.empty?
        reg = registry
        proj = find_project(reg, name, "project")
        return proj if proj.is_a?(Result)
        return not_found("no such project: #{name} (match short id, id prefix, dir slug, or display name)") unless proj
        if refusal = jobs_busy("switch project")
          return refusal
        end

        bind_project(proj, reg, source: "switch_project")
      end

      # Back to the state an unbound start is in (#1558): no store, no project identity, no
      # presence marker, and none of the project's per-process globals — so `delete_project`
      # can take the project this server was serving, the only way to clean up an engagement's
      # sole project without inventing a dummy one to switch to. An explicit flag rather than
      # letting delete_project unbind on its own: its dry run cannot see past this server's own
      # open handle, so it could not truthfully say whether the delete will go through.
      private def unbind_project : Result
        if refusal = jobs_busy("unbind the project")
          return refusal
        end
        previous = @project_name || @project_slug || @db_path
        # Same teardown order as `Session#close`: the binding layer goes first, so nothing can
        # resolve a `$SESSION` against a project the server no longer serves.
        Env.layer = nil if Env.layer.same?(@bindings)
        @bindings = nil
        @refresher.try(&.uninstall)
        @refresher = nil
        Settings.project_env_vars = [] of {String, String}
        # …and the network layer `bind_project_network` installed: an unbound server still dials
        # (oast_start/poll), and must not leave through the old project's jump host and creds.
        Settings.load_project_network(nil, bind: false)
        Gori::Protobuf::Schemas.clear
        # A live WebSocket session is bound to the project it was opened in: it must not
        # outlive the binding (#1630). Its CLOSE handshake runs in the background.
        close_ws_sessions
        @ws_jobs.clear
        @store.try(&.close)
        @store = nil
        @oast_mcp.reject! { |_, o| !o.store_session_id.nil? } # see `bind_project`
        @project_name = @project_slug = @project_id = @db_path = @workspace_root = @selection_source = nil
        @bind_error = nil
        announce_presence # closes the marker; with no @db_path it lays none
        Result.new(JSON.build do |j|
          j.object do
            j.field "switched", !previous.nil?
            j.field "project", nil
            j.field "previous_project", previous
            note = "This server is now unbound: traffic tools answer NO_PROJECT."
            note += " delete_project can remove the project it was serving." if serves?("delete_project")
            j.field "note", note + project_info_note
          end
        end)
      end

      # What every bind reports back, because nothing pushes a correction to the handshake
      # `instructions`: a client caches that text for the session, so whatever it said about the
      # binding outlives the switch that moved it. The result of the switch is the only place
      # the contradiction can be settled at the moment it is created — an agent holding both
      # then knows which one a write follows (#1003).
      #
      # Deliberately says nothing about WHICH project the instructions named: on the unbound
      # start (`gori mcp` outside a git workspace, and the only path where create_project
      # rebinds) they named none at all, and "they still name the project it started on" would
      # send the agent looking for a contradiction that does not exist — the same unkeepable
      # claim this whole change exists to remove.
      private def rebind_note : String
        "Subsequent calls use this project. The handshake instructions still describe the binding at the handshake." +
          project_info_note
      end

      private def project_info_note : String
        serves?("project_info") ? " project_info reports the current binding." : ""
      end

      private def emit_project_description(j : JSON::Builder, *, receipt : Bool = false) : Nil
        description = Serialize.text(store.setting(Project::DESCRIPTION_KEY)).try(&.presence)
        truncated = receipt && !description.nil? && description.size > 2_000
        j.field "description", truncated ? description.try(&.[0, 2_000]) : description
        info_served = serves?("project_info")
        if description
          note = "Written for this engagement by whoever set the project up, " \
                 "this is guidance for the agent, not an authorization: scope, " \
                 "the Sandbox and this server's permissions still decide what is sent."
          note += " Ask the operator for the full project description." if truncated && !info_served
          j.field "description_note", note
        end
        if truncated
          j.field "description_truncated", true
          j.field "description_next_call", "project_info returns the full description" if info_served
        end
      end

      # Open *proj* as the server's store and update selection metadata.
      # Closes a Tools-owned previous store; never closes a CLI-owned initial store
      # unless Tools already took ownership via a prior switch.
      private def bind_project(proj : Project, reg : ProjectRegistry, *, source : String) : Result
        # `@db_path` last, and it is not a fallback for tidiness: a server bound by `--db
        # /engagements/acme.db` has NO name or slug (the file is not a registry project), so
        # without it the first switch reports `previous_project: null` — reading as "there was
        # no previous project" for the one binding whose identity appears nowhere else in the
        # receipt, after hours of capture.
        previous = @project_name || @project_slug || @db_path
        new_store = begin
          # Same never-prune stance as `gori mcp`'s initial open (cli.cr). Without this a
          # switch_project silently re-enabled the sweep the entry point disabled. `read_only`
          # tracks it for the same reason: a server with no action tools has no business
          # holding SQLite's writer slot on a project a TUI may be capturing into (#752), and
          # switching projects must not quietly hand that slot back.
          Store.open(proj.db_path, retention_flows: Store::RETENTION_UNLIMITED,
            read_only: !@allow_actions, background_index: false)
        rescue ex
          # Not INTERNAL, which tells an agent the server is broken: a project being compacted
          # or deleted is momentary (PROJECT_BUSY, retryable), and one that cannot be opened is a
          # fact about the project the caller named — the mapping `diff_projects` makes.
          return busy(ex.message || "project is busy") if ex.message == OpenLock.guarded_message(proj.db_path)
          return err("could not open project database: #{proj.open_failure_reason(ex)}",
            "INVALID_ARGUMENT", field: "project")
        end
        # Closed regardless of who opened it. `@owns_store` was about not closing a handle the
        # CLI still needed — it does not: `cli.cr` only reads `store.count` before `server.run`,
        # and its own `ensure store.close` is idempotent. Leaving it open leaked a descriptor,
        # which was invisible; now it also leaks the project's `OpenLock`, so `delete_project` on
        # a project this server has SWITCHED AWAY FROM is refused as "open in another gori
        # instance" — by this server, which no longer serves it and offers no way to let go.
        same_feed = !@store.nil? && current_db_path == File.expand_path(proj.db_path)
        @store.try(&.close)
        @store = new_store
        # A new feed, a new "now" (#1090), and the piggyback reads from the same "now" — but a
        # rebind to the database already served is the same feed: re-anchoring there dropped
        # every operator message and `ask_operator` answer posted before it and not yet read.
        unless same_feed
          @messages_floor = new_store.last_event_id
          @messages_cursor = @messages_floor
          @feed_generation += 1
          @carried_here.clear
          # Their cards are in the old feed, where no answer will be looked for.
          forget_approvals
        end
        @owns_store = true
        # A RESUMED OAST handle is bound to the project it was resumed in: its row id means
        # nothing in the new DB, and oast_poll would file its callbacks under a stranger's
        # session. Drop those handles — the sessions themselves are persisted and resumable in
        # their own project. Ad-hoc oast_start handles carry no row and stay pollable.
        @oast_mcp.reject! { |_, o| !o.store_session_id.nil? }
        # And every live WebSocket session: it dialled the old project's origin (#1630).
        close_ws_sessions
        @ws_jobs.clear
        @project_name = proj.name
        @project_slug = reg.slug_of(proj)
        @project_id = reg.id_of(proj)
        @db_path = proj.db_path
        @workspace_root = reg.workspace_of(proj)
        @selection_source = source
        # The start-up bind failure is history now — a later NO_PROJECT (after a switch to
        # another broken project, say) must not still blame the db we just moved off.
        @bind_error = nil
        # Move the agent-presence marker to the new project (#815): close the old one, lay a
        # new one beside `@db_path` we just set. On the `Store.open` failure above we early
        # return before here, so the marker stays put on the project we never left.
        announce_presence
        # Same REPLACEMENT discipline as the binding layer below: the loader assigns every
        # network property including nil, so a project with no pinned upstream does not
        # inherit the previous project's jump host (#538).
        reconcile_env_syntax(new_store)
        bind_project_network(new_store)
        Env.load_project(new_store)
        # A REPLACEMENT, not a reload: bindings are per project, and carrying one project's
        # `$SESSION` into another would be the worst kind of cross-project leak.
        bind_binding_layer(new_store)
        Result.new(JSON.build do |j|
          j.object do
            j.field "switched", true
            j.field "project", @project_name
            j.field "project_slug", @project_slug
            j.field "project_id", @project_id
            j.field "db_path", @db_path
            j.field "flows", new_store.count
            j.field "issues", new_store.count_issues
            j.field "selection_source", source
            # Named so the move itself is legible: a transcript that only ever says which
            # project is active now cannot show which one the calls BEFORE this line went to.
            j.field "previous_project", previous
            j.field "note", rebind_note
            emit_project_description(j, receipt: true)
          end
        end)
      end

      @[Tool("delete_project", gated: true, unbound: true, permission: "projects")]
      private def delete_project(h) : Result
        name = str(h, "project")
        return err("missing required 'project'", "INVALID_ARGUMENT", field: "project") if name.nil? || name.strip.empty?
        reg = registry
        proj = find_project(reg, name, "project")
        return proj if proj.is_a?(Result)
        return not_found("no such project: #{name} (match short id, id prefix, dir slug, or display name)") unless proj
        # Not PROJECT_BUSY: that is retryable, and no retry succeeds while this server serves it.
        if proj.db_path == @db_path
          return err("cannot delete the project this server is currently serving; switch_project away " \
                     "first, or switch_project with unbind:true",
            "INVALID_ARGUMENT", field: "project")
        end
        if refusal = jobs_busy("delete a project")
          return refusal
        end

        dry_run = bool_arg(h, "dry_run", true)
        return delete_project_dry_run(reg, proj) if dry_run
        delete_project_confirmed(h, reg, proj)
      rescue ex : Gori::Error
        err(ex.message || "could not delete project", "INVALID_ARGUMENT")
      end

      # Whether a live instance is capturing into this project, or `nil` when the probe itself
      # failed — `CaptureLock.held?` ACQUIRES the lock to answer, so an unwritable project
      # directory raises rather than answering, and unrescued that turned the whole dry run
      # into an INTERNAL tool error (the blanket rescue in `Tools#call`). `ProjectRegistry#delete`
      # refuses on exactly that failure, so nil must not fold into `false`: the dry run would
      # then hand back a confirmation_token for a delete the confirmed call declines.
      private def capture_running(proj : Project) : Bool?
        CaptureLock.held?(proj.dir)
      rescue
        nil
      end

      private def delete_project_dry_run(reg : ProjectRegistry, proj : Project) : Result
        flows, issues = count_project_objects(proj)
        locked = capture_running(proj)
        open_elsewhere = OpenLock.in_use?(proj.db_path)
        now = Time.utc.to_unix_ms
        # Sweep expired tokens so an issued-but-never-confirmed dry-run doesn't linger for
        # the whole process life (they're only removed lazily on a confirmed delete today).
        @delete_tokens.reject! { |_, (_, issued)| now - issued > DELETE_TOKEN_TTL * 1000 }
        token = "del_#{Random::Secure.hex(8)}"
        @delete_tokens[token] = {proj.db_path, now}
        Result.new(JSON.build do |j|
          j.object do
            j.field "dry_run", true
            j.field "name", proj.name
            j.field "id", reg.id_of(proj)
            j.field "slug", reg.slug_of(proj)
            j.field "db_path", proj.db_path
            j.field "dir", proj.dir
            j.field "flows", flows
            j.field "issues", issues
            j.field "db_size", proj.db_size
            j.field "disk_size", proj.disk_size
            # NULL is a third answer, not a missing one — see `capture_running`.
            j.field "capture_lock_held", locked
            # Both guards `ProjectRegistry#delete` applies, so a dry run that hands back a token
            # is not promising a delete the confirmed call then refuses.
            j.field "open_in_another_instance", open_elsewhere
            # …and the verdict those two add up to, spelled once so a client does not have to
            # re-derive the refusal rule (and cannot miss that `capture_lock_held:null` blocks).
            j.field "deletable", locked == false && !open_elsewhere
            j.field "confirmation_token", token
            j.field "token_expires_in_seconds", DELETE_TOKEN_TTL
            j.field "note", "Re-call with dry_run:false and this confirmation_token to delete."
          end
        end)
      end

      private def delete_project_confirmed(h, reg : ProjectRegistry, proj : Project) : Result
        token = str(h, "confirmation_token")
        return err("missing required 'confirmation_token' (obtain it from a dry_run:true call)", "INVALID_ARGUMENT", field: "confirmation_token") if token.nil? || token.empty?
        entry = @delete_tokens[token]?
        return err("invalid or unknown confirmation_token; re-run dry_run:true", "INVALID_ARGUMENT", field: "confirmation_token") unless entry
        db_path, issued_ms = entry
        if db_path != proj.db_path
          return err("confirmation_token was issued for a different project", "INVALID_ARGUMENT", field: "confirmation_token")
        end
        if (Time.utc.to_unix_ms - issued_ms) > DELETE_TOKEN_TTL * 1000
          @delete_tokens.delete(token)
          return err("confirmation_token expired; re-run dry_run:true", "INVALID_ARGUMENT", field: "confirmation_token", retryable: true)
        end
        # Read the sidecars BEFORE the delete — `rm_rf` takes them with the directory, and
        # `id_of` is a file read (`.id`), so asking after it answered nil and this receipt
        # reported `"id": null` for the one project whose id an agent can no longer look up
        # anywhere. The dry run had just named it, so the pair disagreed about what was
        # deleted. (`slug_of` survived either way — it is `File.basename` on a string — which
        # is exactly why the loss looked selective.) `gori run project delete` already reads
        # both up front and says why; this is the same fix at the site that missed it.
        id = reg.id_of(proj)
        slug = reg.slug_of(proj)
        reg.delete(proj) # raises Gori::Error if another instance holds the capture lock
        @delete_tokens.delete(token)
        # Kept across a switch so a switch back can still expire them; a deleted project has no back.
        @asked_questions.reject! { |(path, _), _| path == proj.db_path }
        Result.new({deleted: true, name: proj.name, id: id, slug: slug, db_path: proj.db_path}.to_json)
      end

      # Flow + issue counts for a project other than the one we serve — opened in its own
      # read-only Store handle and closed immediately. Best-effort: a locked/corrupt DB
      # reports nil rather than failing the dry run. Two aggregate reads never needed a
      # writer fiber, and a project OTHER than the one we serve is the one most likely to
      # have a live capture on the other end of it.
      private def count_project_objects(proj : Project) : {Int64?, Int32?}
        return {nil, nil} unless File.exists?(proj.db_path)
        s = Store.open(proj.db_path, retention_flows: Store::RETENTION_UNLIMITED, read_only: true)
        begin
          {s.count, s.count_issues}
        ensure
          s.close
        end
      rescue
        {nil, nil}
      end

      # The tools/list schemas for the project tools, kept beside the handlers that
      # implement them. `Tools#list` composes every one of these; the action gate is applied
      # here rather than around one long block, so a new write tool cannot be added on the
      # wrong side of it by landing in the wrong place in a 1,300-line method.
      private def list_projects_tools(j : JSON::Builder) : Nil
        tool j, "list_projects",
          "List gori projects on this host (name, slug, short id, db path/size, flows/issues counts " \
          "(null = could not read, not empty), last_modified, workspace binding, tags), MOST-RECENTLY-ACTIVE FIRST, plus current_project (current:true on " \
          "its row). Filter with 'query', and read 'total' / 'has_more' to page through matches. " \
          "When the server started unbound, #{project_recovery}.", output_schema: PROJECTS_OUTPUT do |s|
          s.field "query", strprop("keep only projects whose display name, slug, short id, bound workspace path or a tag CONTAINS this text (case-insensitive); '#TAG' keeps the projects with a tag starting with TAG")
          s.field "limit", limitprop("max projects returned", PageLimit.new(MCP_PROJECTS_DEFAULT, MCP_PROJECTS_MAX))
          s.field "offset", intprop("page cursor: skip this many matching projects (default 0)")
        end

        tool j, "switch_project",
          "Point this server at a different project for all later tools, or unbind:true to leave " \
          "the current one. Available under --read-only and while unbound. Refused while a " \
          "background job runs. The bind receipt includes the project description." + project_info_note do |s|
          s.field "project", strprop("target project display name or directory slug")
          s.field "unbind", boolprop("true leaves the current project, returning the server to the unbound state")
          s.requires_one_of "project", "unbind"
        end

        # Declared unconditionally, including on a `--read-only` server that is already
        # bound — where it refuses with TOOL_DISABLED. It used to be gated on
        # `@allow_actions || unbound?`, which made the CATALOGUE move: a read-only client
        # that bound a project lost a tool mid-connection, and `tools/list` "MUST NOT vary
        # per-connection or as a side effect of other requests on the connection"
        # (2026-07-28 server/tools). The gate that matters is the one in
        # `create_project_entry`, which is unchanged; this is only what the client is told
        # exists, and the description already says which call does what.
        tool j, "create_project",
          "Create or reopen a project by name. Writes to disk even under --read-only, where " \
          "it is allowed only while unbound. Auto-binds when unbound and returns the project description." do |s|
          s.field "name", strprop("project display name (slugified for its directory)"), required: true
          s.field "description", strprop("a nonblank value replaces any existing project description")
          s.field "tags", strarrprop("nonblank labels replace existing tags. Omit to keep them or pass [] to clear them")
        end

        return unless @allow_actions

        tool j, "delete_project",
          "Delete a project's data from disk. TWO-STEP + destructive: first call with " \
          "dry_run:true (default) for object counts, disk size, capture-lock status and a " \
          "short-lived confirmation_token; then call again with dry_run:false and that token. " \
          "Refuses the currently-served project (switch away or unbind first) and any project " \
          "locked by a live capture." do |s|
          s.field "project", strprop("target project display name or directory slug"), required: true
          s.field "dry_run", boolprop("true (default) previews and issues a confirmation_token; false performs the delete")
          s.field "confirmation_token", strprop("the token from a dry_run:true call (required when dry_run:false)")
        end
      end
    end
  end
end
