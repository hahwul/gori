# `gori run oast` — listen for out-of-band callbacks (interactsh & friends); print the
# payload, then stream decrypted hits. `listen` is ad-hoc; `list`/`resume`/`release` act on
# the sessions the project persists (the TUI's RESUME LISTENER rows).
module Gori
  module CLI
    module Run
      # One text line per callback. Every field but the timestamp comes from whoever called the
      # payload (or the OAST server relaying it), so it is scrubbed before it reaches the TTY.
      private def self.oast_interaction_line(i : Oast::Interaction) : String
        "#{i.at.to_rfc3339}  #{Output.term_safe(i.protocol)}\t#{Output.term_safe(i.method || "-")}\t" \
        "#{Output.term_safe(i.source_ip || "-")}\t#{Output.term_safe(i.full_id)}"
      end

      # `gori run oast` — headless out-of-band listener (interactsh & friends). `listen` is
      # store-free and ad-hoc: register a payload, print it, then stream decrypted callbacks.
      # `providers` and the session verbs (`list`/`resume`/`release`) read the project store.
      @[Subcommand("oast", help: [
        {"oast", "Listen for out-of-band callbacks (interactsh & friends); print payload + hits"},
        {"oast providers", "Manage saved OAST providers (list, add, update, enable/disable, delete)"},
      ])]
      private def self.cmd_oast(args : Array(String)) : Nil
        # `providers` and the session verbs touch the project store, so they must be dispatched
        # BEFORE strip_project_flags eats the --project/--db they actually need. Find the first
        # positional token rather than searching for a word anywhere in argv: `providers` is a
        # valid value for --provider/--server/--token, and a saved session id can be any malformed
        # word. Treating either as a subcommand sends a valid listen invocation down the wrong
        # branch and turns a useful argument error into an unrelated provider error.
        if pos = oast_subcommand_index(args)
          case sub = args[pos]
          when "providers"
            return cmd_oast_providers(args[...pos] + args[(pos + 1)..])
          when "list", "resume", "release"
            return cmd_oast_session_verb(sub, args[...pos] + args[(pos + 1)..])
          end
        end

        filtered, project_name, db_path = strip_project_flags(args)
        case sub = filtered.first?
        when "presets"           then oast_presets(filtered[1..], project_name, db_path)
        when "listen"            then oast_listen(filtered[1..], project_name, db_path)
        when nil, "-h", "--help" then oast_help
        else
          usage_abort unknown_verb_message("gori run oast", sub, %w[listen presets providers list resume release])
        end
      end

      # Pull --project/--db out of the argv, answering {rest, project_name, db_path}. Strips
      # BOTH the attached `--project=X` and the space-separated `--project X` forms — the old
      # reject-token-only left a stray value that then parsed as the subcommand ("unknown
      # subcommand 'myproj'").
      #
      # It used to DISCARD what it stripped, because `listen` was store-free and the flags were
      # accepted-and-ignored for CLI consistency. `listen --save` writes an `oast_sessions` row,
      # so the project it writes to has to be the one the operator named; silently saving into
      # the most-recently-active project instead is the kind of quiet wrong answer a discarded
      # argument produces. `presets` and the help still ignore both values.
      private def self.strip_project_flags(args : Array(String)) : {Array(String), String?, String?}
        out = [] of String
        project_name : String? = nil
        db_path : String? = nil
        i = 0
        while i < args.size
          a = args[i]
          if a == "--project" || a == "--db"
            v = args[i + 1]?
            if err = oast_project_flag_error(a, v)
              abort err
            end
            a == "--project" ? (project_name = v) : (db_path = v)
            i += 2 # skip the flag AND its value
          elsif a.starts_with?("--project=")
            v = a[10..]
            if err = oast_project_flag_error("--project", v)
              abort err
            end
            project_name = v
            i += 1 # attached form is a single token
          elsif a.starts_with?("--db=")
            v = a[5..]
            if err = oast_project_flag_error("--db", v)
              abort err
            end
            db_path = v
            i += 1
          else
            out << a
            i += 1
          end
        end
        {out, project_name, db_path}
      end

      # The OAST dispatcher has to inspect argv before each nested parser can claim its own
      # options. Keep the list of value-taking flags here so a value equal to a subcommand (for
      # example `--provider providers`) is never mistaken for the first positional token.
      private OAST_VALUE_FLAGS = %w[--project --db --provider --server --token --interval
        --format --name --kind --host]

      # `strip_project_flags` runs before an OptionParser, so a missing value would otherwise
      # be consumed as another flag (or disappear at argv's end) and the command could print
      # help with exit 0 or start a listener against the default project. Return the sentence
      # separately so the boundary is unit-testable without invoking `abort`.
      def self.oast_project_flag_error(flag : String, value : String?) : String?
        return nil if value && !value.empty? && !value.starts_with?("-")
        "gori run oast: #{flag} needs a value"
      end

      # Index of the first POSITIONAL token — the subcommand — skipping options and the
      # separate value of every OAST flag that takes one. nil when the argv is all flags.
      private def self.oast_subcommand_index(args : Array(String)) : Int32?
        i = 0
        while i < args.size
          a = args[i]
          if OAST_VALUE_FLAGS.includes?(a)
            if a == "--project" || a == "--db"
              if err = oast_project_flag_error(a, args[i + 1]?)
                abort err
              end
            end
            i += 2
          elsif a.starts_with?("--project=")
            if err = oast_project_flag_error("--project", a[10..])
              abort err
            end
            i += 1
          elsif a.starts_with?("--db=")
            if err = oast_project_flag_error("--db", a[5..])
              abort err
            end
            i += 1
          elsif a.starts_with?('-')
            i += 1
          else
            return i
          end
        end
        nil
      end

      private def self.oast_help : Nil
        puts <<-HELP
          Usage: gori run oast <subcommand>
            listen      Register an OAST payload and stream incoming callbacks (ad-hoc)
            list        List this project's SAVED listening sessions
            resume      Resume a saved session and stream its callbacks
            release     Deregister a saved session server-side (its callbacks stay)
            presets     List the built-in public providers (--check probes each one)
            providers   Manage SAVED providers (list, add, update, enable/disable, delete)

          `listen` is store-free by default: its registration ends with the process. Add
          `--save` and it becomes a project session instead — kept on exit, listed by `list`,
          re-openable with `resume`, and mintable against by the out-of-band probe rules.
          `list`/`resume`/`release` act on those rows, the same ones the TUI OAST tab's RESUME
          LISTENER picker shows. Run `gori run oast listen -h` for listen options.
          HELP
      end

      # --- saved providers (the TUI OAST tab's Providers sub-tab) ---------------------------
      #
      # `listen` takes an ad-hoc --provider/--server/--token per run; these are the persisted
      # entries an operator configures once (a private interactsh server and its token, say)
      # and reuses. Only PROJECT entries are writable here — a global one lives in the user's
      # settings.json and is shared across every project.

      private def self.cmd_oast_providers(args : Array(String)) : Nil
        case sub = args.first?
        when "add"          then cmd_oast_provider_write(args[1..], update: false)
        when "update"       then cmd_oast_provider_write(args[1..], update: true)
        when "enable"       then cmd_oast_provider_enabled(args[1..], true)
        when "disable"      then cmd_oast_provider_enabled(args[1..], false)
        when "delete", "rm" then cmd_oast_provider_delete(args[1..])
        when "list"         then cmd_oast_providers_list(args[1..])
        else
          # Same guard, same reason as cmd_issues / cmd_links — see `verb_token?`.
          # `oast providers remove p_1` listed the providers and exited 0, deleting nothing.
          if verb_token?(sub)
            abort "gori run oast providers: unknown subcommand '#{sub}' " \
                  "(add, update, enable, disable, delete/rm, list)"
          end
          cmd_oast_providers_list(args)
        end
      end

      private def self.cmd_oast_providers_list(args : Array(String)) : Nil
        proj = ProjectFlags.new
        show_tokens = false
        format = :text

        leftover = parse_args(args, "gori run oast providers") do |p|
          p.banner = "Usage: gori run oast providers [list] [options]\n\n" \
                     "List saved OAST providers. `id` is scope-qualified: p_<n> is this project's,\n" \
                     "g_<hex> is a global one from settings.json (read-only here).\n\n" \
                     "Or run with a subcommand: add, update, enable, disable, delete/rm (each takes -h)"
          project_options(p, proj, "read")
          p.on("--show-tokens", "Print provider auth tokens instead of [REDACTED]") { show_tokens = true }
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end
        refuse_list_leftovers(leftover, "oast providers",
          "add, update, enable, disable, delete/rm, list")

        configs = with_store(resolve_read_project(proj.name, proj.db), read_only: true) do |store|
          Oast.provider_configs(store)
        end

        if format == :json
          puts(JSON.build { |j| j.array { configs.each { |c| oast_provider_json(j, c, show_tokens) } } })
          return
        end
        if configs.empty?
          STDERR.puts "no saved OAST providers (add one with `gori run oast providers add`)"
          return
        end
        configs.each do |c|
          tok = c.token.nil? ? "" : "  token=#{show_tokens ? CLI::Output.term_line(c.token.to_s) : "[REDACTED]"}"
          puts "#{c.enabled ? "[on ]" : "[off]"} #{CLI::Output.pad(c.key, 12)} #{CLI::Output.term_line(c.kind).ljust(13)} #{CLI::Output.pad(CLI::Output.term_line(c.name), 24)} #{CLI::Output.term_line(c.host)}#{tok}"
        end
      end

      # One provider's object: the element of `providers list --format json`, and the whole of
      # `providers add --format json` (#1117). One method so the two cannot drift. `id` is the
      # scope-qualified key (`p_3`), the spelling every other providers verb takes.
      private def self.oast_provider_json(j : JSON::Builder, c : Oast::ProviderConfig, show_tokens : Bool) : Nil
        j.object do
          j.field "id", c.key
          j.field "name", c.name
          j.field "kind", c.kind
          j.field "host", c.host
          j.field "scope", c.scope
          j.field "enabled", c.enabled
          j.field "token", c.token.nil? ? nil : (show_tokens ? c.token : "[REDACTED]")
        end
      end

      OAST_PROVIDER_KINDS = Oast::ProviderKind.values.join(" | ", &.label)

      # `--kind`/`--host` help: `update` keeps the stored value of anything not passed, so add's
      # defaults would be a false promise there.
      private def self.oast_provider_field_help(update : Bool) : {String, String}
        return {"#{OAST_PROVIDER_KINDS} (keeps the current kind)", "Server/base URL (keeps the current host)"} if update
        {OAST_PROVIDER_KINDS.sub("interactsh", "interactsh (default)"), "Server/base URL (defaults to the kind's public preset)"}
      end

      # A `--host` that can never be one is refused when saved (`Oast::Provider.endpoint_error`,
      # MCP's check too), not at the listen that could never reach it. Blank keeps the current host.
      private def self.check_oast_provider_host(host : String?, verb : String) : Nil
        return unless h = host.try(&.strip).presence
        if err = Oast::Provider.endpoint_error(h)
          abort "gori run oast providers #{verb}: #{err}"
        end
      end

      private def self.cmd_oast_provider_write(args : Array(String), *, update : Bool) : Nil
        verb = update ? "update" : "add"
        proj = ProjectFlags.new
        id : String? = nil
        name : String? = nil
        # Nilable sentinels, not defaults: on `update` a field the caller did not mention must
        # keep its stored value. Replacing the whole row instead would silently drop the
        # provider's auth TOKEN whenever someone edited only the name.
        kind_s : String? = nil
        host : String? = nil
        token : String? = nil
        enabled : Bool? = nil
        format = :text

        positional = parse_args(args, "gori run oast providers #{verb}") do |p|
          p.banner = update ? "Usage: gori run oast providers update <id> [options]\n\nFields you do not pass keep their current value." \
                               : "Usage: gori run oast providers add --name=N [options]"
          project_options(p, proj, "update")
          p.on("--name=NAME", "Display name#{update ? "" : " (required)"}") { |v| name = v }
          kind_help, host_help = oast_provider_field_help(update)
          p.on("--kind=KIND", kind_help) { |v| kind_s = v }
          p.on("--host=URL", host_help) { |v| host = v }
          p.on("--token=TOK", "Provider auth token") { |v| token = v }
          p.on("--enabled", "Turn the provider on") { enabled = agree(enabled, true, "--enabled/--disabled") }
          p.on("--disabled", "Turn the provider off") { enabled = agree(enabled, false, "--enabled/--disabled") }
          # `add` only (#1117): it is the verb that mints an id a script needs back. Not
          # registered on `update`, whose answer is the id the caller already typed — a flag
          # it parsed and ignored would be the silently-dropped argument this parser refuses.
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f } unless update
        end

        # The two verbs share this parser but not its positional: `update` takes exactly one
        # `<id>`, `add` takes NONE (its banner is `add --name=N [options]`). A stray token used
        # to be collected and then simply never read, so `gori run oast providers add interactsh
        # --name=x` created a provider and said nothing about the word it dropped. Branching
        # here rather than inside `unknown_args` is what keeps each verb's sentence true — the
        # shared callback could only ever have offered `add` an "expected one <id>" it does not
        # accept even one of.
        if update
          if msg = extra_positional_error(positional, "gori run oast providers update", "<id>")
            abort msg
          end
          id = positional.first?
        elsif !positional.empty?
          abort "gori run oast providers add: unexpected argument#{positional.size == 1 ? "" : "s"} " \
                "#{positional.map(&.inspect).join(", ")} — `add` takes only flags (see --help)"
        end

        # An unparseable kind would be stored verbatim and then never match a ProviderKind at
        # listen time — the provider would simply never fire. Refuse it here.
        kind = kind_s.try do |k|
          Oast::ProviderKind.parse?(k) || abort("gori run oast providers #{verb}: unknown --kind '#{k}' (expected #{OAST_PROVIDER_KINDS})")
        end
        check_oast_provider_host(host, verb)

        with_store(resolve_read_project(proj.name, proj.db)) do |store|
          if update
            oast_provider_apply_update(store, oast_provider_row_id(store, id, verb),
              name, kind, host, token, enabled)
          else
            oast_provider_apply_add(store, name, kind, host, token, enabled, format)
          end
        end
      end

      # Update path: every field the caller omitted keeps its stored value.
      private def self.oast_provider_apply_update(store : Store, row : Int64, name : String?,
                                                  kind : Oast::ProviderKind?, host : String?,
                                                  token : String?, enabled : Bool?) : Nil
        existing = store.oast_providers.find { |p| p.id == row }
        not_found_abort("gori run oast providers update", "no project OAST provider with id 'p_#{row}'") if existing.nil?
        # The store answers whether the write COMMITTED, and this was the one provider verb
        # that dropped it — `enable/disable`, `delete` and `add` in this same file all check
        # theirs. So a busy/locked project printed "updated." over a provider whose host or
        # token was unchanged, and the next `oast` listen went out against the old one.
        ok = store.update_oast_provider(row,
          name.try(&.strip).presence || existing.name,
          kind.try(&.label) || existing.kind,
          host.try(&.strip).presence || existing.host,
          # See the MCP twin: `--token=` with an empty value is a CLEAR, not an omission.
          token.nil? ? existing.token : token.strip.presence,
          enabled.nil? ? existing.enabled? : enabled)
        busy_abort("gori run oast providers update", "NOT applied (project busy) — the provider is unchanged") unless ok
        puts "OAST provider p_#{row} updated."
      end

      private def self.oast_provider_apply_add(store : Store, name : String?,
                                               kind : Oast::ProviderKind?, host : String?,
                                               token : String?, enabled : Bool?, format : Symbol) : Nil
        abort "gori run oast providers add: --name is required" if name.nil? || name.empty?
        k = kind || Oast::ProviderKind::Interactsh
        h = host.try(&.strip).presence || Oast::Presets.all.find { |p| p.kind == k }.try(&.host)
        abort "gori run oast providers add: --host is required for #{k.label} (it has no default preset)" if h.nil?
        id = store.insert_oast_provider(name, k.label, h, token.try(&.strip).presence,
          enabled.nil? ? true : enabled, store.oast_providers.size)
        busy_abort("gori run oast providers add", "failed to persist the provider (store busy or unwritable)") if id == 0
        puts oast_provider_added_output(store, id, format)
      end

      # What `providers add` prints once the insert committed. `--format json` (#1117) is the
      # provider's `providers list --format json` object, read back through the listing's own
      # `Oast.provider_configs`. The token stays `[REDACTED]`, the listing's default: `add` has
      # no `--show-tokens`, and a create's answer is the kind of line that ends up in a CI log.
      # A provider a peer removed in that instant has no row, and the command refuses rather
      # than print one the listing never shows.
      private def self.oast_provider_added_output(store : Store, id : Int64, format : Symbol) : String
        key = "p_#{id}"
        return "OAST provider '#{key}' created." unless format == :json
        config = Oast.provider_configs(store).find { |c| c.key == key } ||
                 not_found_abort("gori run oast providers add", "provider '#{key}' was created, but it was gone before it could be read back", store: store)
        JSON.build { |j| oast_provider_json(j, config, show_tokens: false) }
      end

      private def self.cmd_oast_provider_enabled(args : Array(String), enabled : Bool) : Nil
        verb = enabled ? "enable" : "disable"
        proj = ProjectFlags.new

        leftover = one_positional_list(args, "gori run oast providers #{verb}", "<id>") do |p|
          p.banner = "Usage: gori run oast providers #{verb} <id>"
          project_options(p, proj, "update")
        end
        id = leftover.first?

        with_store(resolve_read_project(proj.name, proj.db)) do |store|
          row = oast_provider_row_id(store, id, verb)
          busy_abort("gori run oast providers", "enable/disable NOT applied (project busy)") unless store.set_oast_provider_enabled(row, enabled)
          puts "OAST provider p_#{row} is now #{enabled ? "enabled" : "disabled"}."
        end
      end

      private def self.cmd_oast_provider_delete(args : Array(String)) : Nil
        proj = ProjectFlags.new
        format = :text

        leftover = one_positional_list(args, "gori run oast providers delete", "<id>") do |p|
          p.banner = "Usage: gori run oast providers delete <id>"
          yes_flag(p)
          project_options(p, proj, "update")
          format_flag(p, [:text, :json], delete_format_help) { |f| format = f }
        end
        id = leftover.first?

        with_store(resolve_read_project(proj.name, proj.db)) do |store|
          row = oast_provider_row_id(store, id, "delete", format)
          busy_abort("gori run oast providers", "NOT deleted (project busy) — the provider is unchanged") unless store.delete_oast_provider(row)
          puts format == :json ? deleted_json("id", "p_#{row}") : "OAST provider p_#{row} deleted."
        end
      end

      # The PROJECT row id behind a "p_<n>" key, refusing a global one (settings.json, shared
      # across projects) and an id that names no row.
      private def self.oast_provider_row_id(store : Store, id : String?, verb : String, format : Symbol = :text) : Int64
        key = id
        abort "gori run oast providers #{verb}: <id> is required (see `gori run oast providers`)" if key.nil?
        if key.starts_with?("g_")
          abort "gori run oast providers #{verb}: '#{key}' is a GLOBAL provider (stored in settings.json, shared across projects) — it cannot be changed per project"
        end
        row = key.starts_with?("p_") ? key[2..].to_i64? : key.to_i64?
        abort "gori run oast providers #{verb}: malformed provider id '#{key}' (expected p_<n>)" if row.nil?
        unless store.oast_providers.any? { |p| p.id == row }
          not_found_abort("gori run oast providers #{verb}", "no project OAST provider with id '#{key}'", format)
        end
        row
      end

      # --- persisted sessions (the TUI OAST tab's RESUME LISTENER) --------------------------
      #
      # `listen` above is ad-hoc: it registers, prints a payload, and its registration dies
      # with the process. These three act on the sessions a PROJECT persists, so a payload
      # planted yesterday — the stored one that only fires on a nightly job, the mail a
      # back-office browser opens tomorrow — still has a listener to come home to. Resuming is
      # always an explicit act (P4): nothing here runs because a project was opened.

      private def self.cmd_oast_session_verb(verb : String, args : Array(String)) : Nil
        case verb
        when "list"    then cmd_oast_sessions_list(args)
        when "resume"  then cmd_oast_session_resume(args)
        when "release" then cmd_oast_session_release(args)
        end
      end

      private def self.cmd_oast_sessions_list(args : Array(String)) : Nil
        proj = ProjectFlags.new
        format = :text

        leftover = parse_args(args, "gori run oast list") do |p|
          p.banner = "Usage: gori run oast list [options]\n\n" \
                     "List this project's saved OAST sessions — the rows the TUI's RESUME\n" \
                     "LISTENER picker shows. Resume one with `gori run oast resume <id>`."
          project_options(p, proj, "read")
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end
        refuse_list_leftovers(leftover, "oast", "list, resume, release")

        sessions = with_store(resolve_read_project(proj.name, proj.db), read_only: true) do |store|
          Oast::Sessions.list(store)
        end

        if format == :json
          puts(JSON.build do |j|
            j.array do
              sessions.each do |s|
                j.object do
                  j.field "id", s.id
                  j.field "provider", s.provider
                  j.field "provider_id", s.provider_key
                  j.field "kind", s.kind
                  j.field "payload_host", s.payload_host
                  j.field "server_url", s.server_url
                  j.field "hits", s.hits
                  j.field "created_at", s.created_at.to_rfc3339
                  j.field "last_poll_at", s.last_poll_at.try(&.to_rfc3339)
                end
              end
            end
          end)
          return
        end
        if sessions.empty?
          # Name a command that actually WRITES one of these rows. This used to offer
          # "`gori run oast listen` ad-hoc" beside the TUI tab, under a heading that says
          # "no saved OAST sessions" — and a bare `listen` is store-free, so following it left
          # the list just as empty with nothing to say why.
          STDERR.puts "no saved OAST sessions (`gori run oast listen --save`, or start one on " \
                      "the TUI OAST tab; a bare `listen` is ad-hoc and saves nothing)"
          return
        end
        sessions.each do |s|
          last = s.last_poll_at.try { |t| LocalTime.of(t).to_s("%Y-%m-%d %H:%M") } || "never"
          puts "##{s.id.to_s.ljust(5)} #{CLI::Output.pad(CLI::Output.term_line(s.provider), 24)} #{CLI::Output.term_line(s.kind).ljust(13)} " \
               "#{CLI::Output.pad(CLI::Output.term_line(s.payload_host), 34)} #{s.hits.to_s.rjust(5)} hits  " \
               "started #{LocalTime.of(s.created_at).to_s("%Y-%m-%d %H:%M")}  last poll #{last}"
        end
      end

      # Re-arm a saved session and stream its callbacks, persisting each one into the project
      # exactly as the TUI listener does — so a headless resume and the tab are collecting into
      # the same table, and either can pick the session up afterwards.
      private def self.cmd_oast_session_resume(args : Array(String)) : Nil
        proj = ProjectFlags.new
        interval = 5
        json = false
        once = false

        id_arg = one_positional(args, "gori run oast resume", "<id>") do |p|
          p.banner = "Usage: gori run oast resume <id> [options]\n\n" \
                     "Resume a saved session (see `gori run oast list`) and stream its\n" \
                     "callbacks. The registration is KEPT on exit — use `release` to drop it."
          project_options(p, proj, "read")
          p.on("--interval=SEC", "Poll interval seconds (default 5)") { |v| interval = parse_count(v, "--interval") }
          p.on("--once", "Poll once and exit (no loop)") { once = true }
          p.on("--json", "Emit the payload and each callback as a JSON line (same shape as MCP)") { json = true }
        end

        id = oast_session_id(id_arg, "resume")
        # `long_running`: like `listen --save`, the handle is held through the whole poll loop,
        # which persists every new callback and stamps last_poll_at on each tick.
        store = open_store(resolve_read_project(proj.name, proj.db), long_running: true)
        failed =
          begin
            bound = oast_bind_session(store, id, "resume", json)
            http = Oast::HttpClient.new
            begin
              Oast::Sessions.resume(bound, http)
            rescue ex
              # `Provider#resume` raises deliberately: a resume that failed quietly would leave
              # a listener polling a correlation id the server has never heard of.
              network_abort("gori run oast resume: session ##{id} could not be resumed: #{Output.term_safe(ex.message.to_s)}", ex.message)
            end
            oast_stream_session(store, bound, http, id, interval, once, json)
          ensure
            store.close
          end
        # A --once run whose single poll FAILED must not exit 0 (same contract as `listen`).
        # Raised out here, not inside the block above, so the store still gets closed.
        exit 1 if failed
      end

      # The poll loop for a resumed session: dedup against what the row already holds, persist
      # every new interaction, and stamp last_poll_at so the cross-process liveness signal
      # (`OutOfBand::StoreMinter`) sees this listener the way it sees the TUI's. Returns true
      # when a `--once` poll errored. Never deregisters — resuming is not a lease.
      #
      # `io`/`err` default to the real streams and are parameters only so a spec can drive one
      # `--once` pass over a scripted `Oast::Http` and read back what was printed AND what was
      # persisted (the same seam idea as `oast_wait_or_stop`).
      private def self.oast_stream_session(store : Store, bound : Oast::Sessions::Bound,
                                           http : Oast::Http, id : Int64, interval : Int32,
                                           once : Bool, json : Bool,
                                           io : IO = STDOUT, err : IO = STDERR) : Bool
        label = bound.session.kind.label
        hits = store.oast_callback_count(id)
        payload = bound.provider.generate_payload(bound.session)
        if json
          io.puts CLI::Output.json_safe(Oast::Present.payload(payload, id, label).to_json)
          self.answered = true # written past `Run.puts`
        else
          err.puts "resumed session ##{id} on #{CLI::Output.term_line(bound.session.host)} (#{CLI::Output.term_line(bound.label)}) — " \
                   "#{Gori.plural(hits, "callback")} on file; payload:"
          io.puts CLI::Output.term_line(payload)
          err.puts "waiting for callbacks (Ctrl-C to stop)…" unless once
        end
        io.flush

        seen = Oast::Sessions.seen_uids(store, id)
        # Same trap-into-a-channel shape as `listen`, and for the same reason: without it the
        # interval sleep swallows Ctrl-C until the next tick. (--once polls exactly once, so it
        # keeps the default Ctrl-C = immediate-exit behavior and installs no trap.)
        stop = Channel(Nil).new(1)
        install_oast_stop_trap(stop) unless once
        once_failed = false
        loop do
          interactions = begin
            bound.provider.poll(http, bound.session)
          rescue ex
            err.puts "poll error: #{Output.term_safe(ex.message.to_s)}"
            once_failed = true
            nil
          end
          # Stamp last_poll_at ONLY for a poll that answered. It is a LIVENESS signal, not a
          # "we tried" counter: `OutOfBand::StoreMinter.pick_session` mints every blind/OOB
          # probe payload against the most-recently-polled session, so a listener whose
          # endpoint 500s on every tick used to keep winning that pick — and win it harder the
          # longer it stayed broken. The callbacks then arrive nowhere, `OutOfBand.sweep`
          # promotes nothing, and the scan reads clean. A failing poll must leave the row
          # looking exactly as stale as the listener behind it is.
          if interactions
            store.touch_oast_session(id)
            fresh = seen.fresh(interactions, &.unique_id)
            oast_record_callbacks(store, id, fresh, err)
            fresh.each { |i| oast_emit_callback(io, i, label, json) }
          end
          break if once
          break if oast_wait_or_stop(stop, interval.seconds)
        end
        once && once_failed
      end

      # What the DB refuses is printed all the same, so the one place it is not is named.
      private def self.oast_record_callbacks(store : Store, id : Int64, fresh : Array(Oast::Interaction),
                                             err : IO) : Nil
        return if Oast::Sessions.record_callbacks(store, id, fresh)
        err.puts "could not save #{Gori.plural(fresh.size, "callback")} to session ##{id} " \
                 "(project busy or unwritable)"
      end

      # One callback on the wire the operator reads it on: the same JSON shape MCP returns
      # under --json, the same tab-separated line `listen` prints otherwise.
      private def self.oast_emit_callback(io : IO, i : Oast::Interaction, label : String,
                                          json : Bool) : Nil
        if json
          io.puts CLI::Output.json_safe(Oast::Present.interaction(i, label).to_json)
        else
          io.puts oast_interaction_line(i)
        end
        io.flush
      end

      # Deregister a saved session's SERVER-side state. The row and every callback it collected
      # stay: this releases the listener, not the evidence.
      private def self.cmd_oast_session_release(args : Array(String)) : Nil
        proj = ProjectFlags.new

        leftover = one_positional_list(args, "gori run oast release", "<id>") do |p|
          p.banner = "Usage: gori run oast release <id>\n\n" \
                     "Deregister the session's server-side state. Its stored callbacks stay,\n" \
                     "but payloads minted from it stop resolving."
          project_options(p, proj, "read")
        end

        id = oast_session_id(leftover.first?, "release")
        with_store(resolve_read_project(proj.name, proj.db)) do |store|
          bound = oast_bind_session(store, id, "release")
          # Four outcomes, not two. A provider with NO deregistration API (BOAST) and one whose
          # deregister raised are both "still listening", and neither may print "released" —
          # the help above promises "payloads minted from it stop resolving", and an operator
          # who reads that line believes a third-party listener is dead. `release_message` is
          # the one phrasing; `torn_down?` is the one question.
          outcome = Oast::Sessions.release_outcome(bound, Oast::HttpClient.new)
          message = Oast::Sessions.release_message(outcome, bound, id, store.oast_callback_count(id))
          failed_abort("gori run oast release: #{message}") unless outcome.torn_down?
          puts message
        end
      end

      # `<id>` as the operator types it: `7`, or the `#7` `list` prints.
      private def self.oast_session_id(arg : String?, verb : String) : Int64
        raw = arg
        abort "gori run oast #{verb}: <id> is required (see `gori run oast list`)" if raw.nil?
        Oast::Sessions.parse_id(raw) ||
          abort("gori run oast #{verb}: malformed session id '#{raw}' (expected a number, as `gori run oast list` prints)")
      end

      private def self.oast_bind_session(store : Store, id : Int64, verb : String,
                                         json : Bool = false) : Oast::Sessions::Bound
        bound = Oast::Sessions.bind(store, id)
        if bound.is_a?(Oast::Sessions::Problem)
          msg = Oast::Sessions.message_for(bound, id)
          not_found_abort("gori run oast #{verb}", msg, json ? :json : :text, store) if bound.missing?
          abort "gori run oast #{verb}: #{msg}"
        end
        Oast::Sessions.ambiguity_note(bound, id).try { |note| STDERR.puts "gori run oast #{verb}: note — #{note}" }
        bound
      end

      # `presets` lists the built-in public providers, and with `--check` PROBES them.
      #
      # The probe exists because a failed registration is ambiguous in exactly the way an
      # operator cannot resolve from one line: a custom trust store, a restricted resolver, an
      # enterprise TLS-inspecting proxy and a provider outage all end `oast listen` the same
      # way. Running every preset at once turns that into an answer — one host failing while
      # its four siblings answer is an outage, all eight failing at `tls-verify` is this
      # machine's CA store (#1020).
      private def self.oast_presets(args : Array(String), project_name : String? = nil,
                                    db_path : String? = nil) : Nil
        check = false
        format = :text
        parse_no_positionals(args, "gori run oast presets",
          "it takes no arguments; add --check to probe them") do |p|
          p.banner = "Usage: gori run oast presets [options] [--project NAME | --db PATH]\n\n" \
                     "List the built-in public OAST providers. --check probes each one and\n" \
                     "names the stage that fails (dns / connect / proxy / tls-verify / tls /\n" \
                     "timeout / exchange / dial), which is what tells a trust-store, proxy or\n" \
                     "resolver problem apart from a provider outage.\n\n" \
                     "--project / --db make the probe dial the way THAT project dials (its\n" \
                     "pinned upstream proxy and timeouts) — which is the only way the answer\n" \
                     "describes the run it is diagnosing."
          p.on("--check", "Probe each preset over the network and report reachability") { check = true }
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end

        presets = Oast::Presets.all
        # A named project is only meaningful to `--check`: the LIST is constants. Accepting and
        # ignoring it is the quiet wrong answer this file already refuses elsewhere.
        if !check && (project_name || db_path)
          abort "gori run oast presets: --project/--db only apply to --check (the list is built in)"
        end
        # Load that project's network settings BEFORE probing. Without this, `oast listen
        # --save --project P` could fail at stage `proxy` through P's pinned upstream while
        # `presets --check` dialled DIRECT and reported every preset reachable — the diagnostic
        # contradicting the thing it diagnoses. Resolved only when asked, so `presets` still
        # works on a machine with no projects yet.
        if check && (project_name || db_path)
          open_store(resolve_read_project(project_name, db_path), read_only: true).close
        end
        unless check
          if format == :json
            puts(JSON.build do |j|
              j.array do
                presets.each do |pr|
                  j.object do
                    j.field "kind", pr.kind.label
                    j.field "name", pr.name
                    j.field "host", pr.host
                  end
                end
              end
            end)
            return
          end
          presets.each do |pr|
            puts "#{pr.kind.label.ljust(13)} #{pr.name.ljust(34)} #{pr.host}"
          end
          return
        end

        results = Oast::Preflight.check_all(presets)
        if format == :json
          puts results.to_json
        else
          results.each do |r|
            mark = r.ok ? "[ ok ]" : "[fail]"
            puts "#{mark} #{r.preset.kind.label.ljust(13)} #{CLI::Output.pad(r.preset.name, 34)} " \
                 "#{r.preset.host.ljust(30)} #{r.stage.ljust(10)} #{r.detail}"
          end
        end
        # A non-zero exit only when NOTHING answered: one dead preset out of eight is the
        # normal state of the public interactsh fleet, and failing the command for it would
        # make the exit status useless as a "can this machine do OAST at all" gate.
        exit 1 if results.none?(&.ok)
      end

      # The line AFTER a failed registration: what to try, given the stage that broke.
      #
      # The message itself already names the stage and (for a rejected certificate) the CA
      # remedy — that wording lives in `HttpTransport` so the TUI and MCP get it too. What only
      # the CLI can add is the next command, and it must fit the verdict: another public
      # interactsh server is a real answer to "that host is down" and no answer at all to "this
      # machine rejects every public certificate" or "the upstream proxy refused", where the
      # siblings fail identically and just spend four more timeouts getting there (#1020).
      private def self.oast_register_hint(kind : Oast::ProviderKind, host : String,
                                          ex : Exception) : String
        case ex
        when Gori::HttpTransport::Error
          oast_dial_hint(kind, host, ex)
        when Oast::ExchangeError
          # The socket WAS open and then the transfer broke. Neither dial remedy applies, and
          # neither does --token: a peer that never answered said nothing about credentials.
          "the connection was established and then broke, so no CA bundle, resolver or token " \
          "is involved — retry, or `gori run oast presets --check` to see whether the provider " \
          "is healthy from here"
        else
          "the provider answered and refused, so this is the server's own verdict — check " \
          "--token, or `gori run oast presets --check` for another provider"
        end
      end

      # The dial half, branched on the stage the transport identified.
      private def self.oast_dial_hint(kind : Oast::ProviderKind, host : String,
                                      err : Gori::HttpTransport::Error) : String
        case err.kind
        when Nil
          "`gori run oast presets --check` probes every built-in provider and reports which " \
          "stage each one fails at"
        when .proxy?
          # Every sibling preset routes through this same proxy, so offering one is advice that
          # cannot work. The remedy is the proxy's own settings, the way Upstream words it.
          "the upstream proxy refused before any provider was contacted — a different server " \
          "would route through the same proxy; fix `network.upstream_proxy*` in settings.json"
        when .tls_verify?
          # NOT flatly "your CA store": OpenSSL folds an EXPIRED leaf and a hostname mismatch
          # into the same verdict as an untrusted chain (see Upstream.tls_dial_error), and an
          # expired certificate on one free public interactsh host is a routine event whose fix
          # is a sibling server. `presets --check` is what tells the two apart, so it leads.
          "`gori run oast presets --check` tells the two causes apart: EVERY preset failing " \
          "this way is this machine's trust store (a TLS-inspecting proxy or a private CA — " \
          "add it with `SSL_CERT_FILE=/path/to/ca-bundle.crt`), one failing is that host's own " \
          "certificate, and `--server=URL` moves to a sibling"
        when .dns?
          "the name never resolved — `gori run oast presets --check` shows whether the other " \
          "presets resolve; if none do, it is this machine's resolver, not the providers"
        else
          # A host that refused, timed out, or broke the handshake. A sibling preset of the SAME
          # kind is the one remedy that costs nothing to try — unless this dial went through an
          # upstream proxy, where the siblings share that leg and would fail identically.
          if label = oast_proxy_label(host)
            return "this dial went through #{label}, so a different provider would take the " \
                   "same leg — check that proxy before trying another server"
          end
          # `URI.parse` is rescued because this runs on the error path: a malformed --server must
          # not replace the diagnostic the operator came for with a crash.
          alternatives = begin
            failed = URI.parse(host).host
            Oast::Presets.all.select { |pr| pr.kind == kind && URI.parse(pr.host).host != failed }
              .map(&.host)
          rescue
            [] of String
          end
          if alternatives.empty?
            "`gori run oast presets --check` probes every built-in provider and reports which " \
            "stage each one fails at"
          else
            "try another #{kind.label} server — #{alternatives.join(", ")} — with " \
            "`--server=URL`, or `gori run oast presets --check` to probe them all first"
          end
        end
      end

      # The upstream proxy this host's dial would take, or nil for a direct route. Asks the same
      # single decision point the dial itself asked (`Upstream.proxied_via`) rather than parsing
      # it back out of the error text.
      private def self.oast_proxy_label(host : String) : String?
        uri = URI.parse(host)
        name = uri.host
        return nil unless name
        scheme = uri.scheme.try(&.downcase)
        port = uri.port || (scheme == "https" ? 443 : 80)
        Gori::Proxy::Upstream.proxied_via(name, scheme, port)
      rescue
        nil
      end

      private def self.oast_listen(args : Array(String), project_name : String? = nil,
                                   db_path : String? = nil) : Nil
        provider = "interactsh"
        server : String? = nil
        token : String? = nil
        interval = 5
        json = false
        once = false
        save = false
        parse_no_positionals(args, "gori run oast listen",
          "pass the provider as --provider KIND and its base URL as --server URL") do |p|
          p.banner = "Usage: gori run oast listen [options]"
          p.on("--provider=KIND", "interactsh (default) | custom-http | webhook.site | BOAST | postbin") { |v| provider = v }
          p.on("--server=URL", "Provider server/base URL (default: the provider's public preset)") { |v| server = v }
          p.on("--token=TOK", "Optional provider auth token") { |v| token = v }
          p.on("--interval=SEC", "Poll interval seconds (default 5)") { |v| interval = parse_count(v, "--interval") }
          p.on("--once", "Poll once and exit (no loop)") { once = true }
          p.on("--save", "Save this registration as a project OAST session (see `oast list`); its callbacks persist, out-of-band probe rules can mint against it, and the registration is KEPT on exit — release it with `oast release ID`") { save = true }
          p.on("--json", "Emit each callback as a JSON line (same shape as MCP)") { json = true }
        end
        # Only `--save` opens a project; without it a named one (even a misspelt one) would be
        # accepted and ignored, the way `presets` refuses it off `--check`.
        if !save && (project_name || db_path)
          abort "gori run oast listen: --project/--db only apply with --save"
        end

        kind = Oast::ProviderKind.parse?(provider)
        unless kind
          abort "gori run oast: unknown provider '#{provider}'"
        end
        host = server || Oast::Presets.all.find { |pr| pr.kind == kind }.try(&.host)
        unless host
          abort "gori run oast: --server is required for #{kind.label}"
        end
        # Resolve --save's project BEFORE registering. A bad project name must fail while the
        # only cost is an error message; past the register there is third-party state minted
        # that this process would then have to tear down again to stay honest.
        # `long_running`: `--save` keeps this handle through the whole poll loop and touches
        # the session row on every tick.
        store = save ? open_store(resolve_read_project(project_name, db_path), long_running: true) : nil
        prov = Oast::Provider.build(kind, host, token)
        http = Oast::HttpClient.new
        session = begin
          prov.register(http)
        rescue ex
          network_abort("gori run oast: register failed: #{Output.term_safe(ex.message.to_s)}\n" \
                        "#{oast_register_hint(kind, host, ex)}", ex.message, store)
        end
        # The `oast_sessions` row is what makes this a PROJECT listener rather than an ad-hoc
        # one: `gori run oast list` shows it, `resume` re-opens it in a later process, and
        # `Probe::OutOfBand::StoreMinter` mints every blind SSRF/XXE/command-injection/RFI payload
        # against it — so without one, `gori run probe --active` runs those rules inert and its
        # empty result says nothing about blind vulnerabilities (which is why the probe run
        # prints a notice saying exactly that).
        session_row = 0_i64
        if store
          # provider_key "": registered with no saved provider, so no saved provider that merely
          # shares this endpoint may lend a resume its token (#1192).
          session_row = store.insert_oast_session(nil, kind.label, session.server_url,
            session.correlation_id, session.secret, session.private_key_pem, session.token,
            provider_key: Oast::Sessions.recorded_key(nil))
          if session_row == 0
            busy_abort("gori run oast", "--save could not write the session (project busy or unwritable)", store)
          end
          session.id = session_row
          store.touch_oast_session(session_row)
        end
        payload = prov.generate_payload(session)
        STDERR.puts "listening on #{host} (#{kind.label}) — payload:"
        # `--json` is a JSON-lines stream from its first line, the same opening record
        # `resume --json` prints; session_id is null for a registration nothing saved.
        if json
          puts Oast::Present.payload(payload, store ? session_row : nil, kind.label).to_json
        else
          puts CLI::Output.term_line(payload) # part of it is the provider server's
        end
        STDERR.puts "saved as session ##{session_row} — its registration is KEPT on exit " \
                    "(`gori run oast resume #{session_row}` to pick it up, `release` to drop it)" if store
        STDERR.puts "waiting for callbacks (Ctrl-C to stop)…" unless once
        seen = Oast::SeenWindow(String).new
        # Ctrl-C used to do nothing here: the poll loop trapped no signals, so despite the
        # "Ctrl-C to stop" hint only SIGTERM/SIGKILL ended the listener. Trap INT+TERM into
        # a buffered channel (matching gori run discover / App#install_signal_traps) and let
        # oast_wait_or_stop wake on it, so the interval sleep is interrupted promptly rather
        # than only at the next tick. (--once polls exactly once and returns, so it keeps the
        # default Ctrl-C = immediate-exit behavior and installs no trap.)
        stop = Channel(Nil).new(1)
        install_oast_stop_trap(stop) unless once
        once_failed = false
        begin
          loop do
            # nil, not an empty array: a poll that FAILED and a poll that found nothing are the
            # two states an out-of-band listener must never conflate, and only the second may
            # stamp `last_poll_at` — that column is the liveness signal
            # `OutOfBand::StoreMinter` ranks sessions by, so a listener whose endpoint 401s on
            # every tick must not keep winning the pick for payloads that then call home to
            # nobody. Same rule `resume` follows.
            interactions = begin
              prov.poll(http, session)
            rescue ex
              STDERR.puts "poll error: #{Output.term_safe(ex.message.to_s)}"
              once_failed = true
              nil
            end
            if interactions
              store.try(&.touch_oast_session(session_row))
              fresh = seen.fresh(interactions, &.unique_id)
              store.try { |s| oast_record_callbacks(s, session_row, fresh, STDERR) }
              fresh.each do |i|
                if json
                  puts Oast::Present.interaction(i, kind.label).to_json
                else
                  puts oast_interaction_line(i)
                end
                STDOUT.flush
              end
            end
            break if once
            break if oast_wait_or_stop(stop, interval.seconds)
          end
        ensure
          # Help says listen's registration ends with the process. `--once` used to be
          # the only path that deregistered; Ctrl-C left a live interactsh/BOAST
          # registration whose payload still resolved with nobody watching.
          #
          # `--save` is the deliberate exception, and it is the same split `Ctrl-X` and the MCP
          # `oast_stop` make for a persisted session: the row exists so a payload planted today
          # can be answered tomorrow, so tearing the registration down on exit would destroy
          # exactly what was asked for. `gori run oast release ID` is the teardown.
          #
          # And say so when it does NOT: a backend with no deregistration API (BOAST) leaves a
          # live registration behind, and the silent no-op it used to inherit made that read
          # exactly like a clean teardown. custom-http registered nothing, so it says nothing.
          if store
            # kept on purpose — see above
          elsif !prov.server_state?
            # nothing was ever registered on anyone else's server
          elsif !prov.deregisters?
            STDERR.puts "gori run oast: #{kind.label} has no deregistration API — " \
                        "this registration stays live and its payloads keep resolving"
          else
            begin
              prov.deregister(http, session)
            rescue ex
              STDERR.puts "gori run oast: deregister failed: #{Output.term_safe(ex.message.to_s)}"
            end
          end
          store.try(&.close)
        end
        # A --once run whose single poll FAILED must not exit 0 — a scripted caller can't
        # otherwise tell "polled, found nothing" from "the poll errored". (#416)
        exit 1 if once && once_failed
      end

      # Block up to `interval`, returning true the instant a stop arrives (Ctrl-C via the
      # INT/TERM trap sends to `stop`) so the poll loop breaks promptly, or false on timeout
      # to poll again. Split out both to keep oast_listen readable and to be unit-testable
      # without delivering a real signal.
      # Second signal exits 130 instead of blocking in a full Channel#send (the
      # same hole install_interrupt_trap closed). Shared by listen and resume.
      private def self.install_oast_stop_trap(stop : Channel(Nil)) : Nil
        stopped = false
        escalate = -> {
          if stopped
            STDERR.puts "\ninterrupted again — exiting without finishing"
            exit 130
          end
          stopped = true
          select
          when stop.send(nil)
          else
          end
        }
        Signal::INT.trap { escalate.call }
        Signal::TERM.trap { escalate.call }
      end

      private def self.oast_wait_or_stop(stop : Channel(Nil), interval : Time::Span) : Bool
        select
        when stop.receive
          true
        when timeout(interval)
          false
        end
      end
    end
  end
end
