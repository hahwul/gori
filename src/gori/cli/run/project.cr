# `gori run project` — list/create/delete projects, or manage project-scoped config:
# scope rules, env vars ($ENV.KEY substitution, or $KEY under the legacy bare syntax), and
# host overrides.
module Gori
  module CLI
    module Run
      @[Subcommand("project", help: [
        {"project [list]", "List current, active and nonempty projects (--all includes note-only projects)"},
        {"project create", "Create (or reopen) a project by name"},
        {"project rename", "Change a project's display name"},
        {"project describe", "Set or clear a project's description"},
        {"project tag", "Set or clear a project's tags"},
        {"project switch", "Pin the default project for every --project-less command (--clear to unpin)"},
        {"project export", "Export a project to a portable archive"},
        {"project import", "Import a project archive as a new project"},
        {"project delete", "Delete a project and everything captured in it"},
        {"project prune", "Delete the empty projects whose bound workspace directory is gone"},
        {"project scope", "Manage scope rules (list, add, update, delete, enable/disable)"},
        {"project sandbox", "Get/set the hard-containment sandbox gate (status, on, off)"},
        {"project env", "Manage project env vars ($ENV.KEY substitution; bare syntax: $KEY)"},
        {"project host-override", "Manage host overrides (list, add, update, delete)"},
        {"project network", "Get/set the project's own network settings (net.*: upstream proxy, timeouts, capture cap, bind)"},
      ])]
      private def self.cmd_project(args : Array(String)) : Nil
        sub = args.first?
        case sub
        when nil
          cmd_project_list(args)
        when "-h", "--help"
          print_project_help
        when "list"
          cmd_project_list(args[1..])
        when "create"
          cmd_project_create(args[1..])
        when "rename", "describe", "tag", "tags"
          cmd_project_label(sub, args[1..])
        when "switch", "use"
          cmd_project_switch(args[1..])
        when "export", "import"
          cmd_project_archive(args)
        when "delete", "rm"
          cmd_project_delete(args[1..])
        when "prune"
          cmd_project_prune(args[1..])
        when "scope", "sandbox", "env", "host-override", "host-overrides", "network", "net"
          cmd_project_config(sub, args[1..])
        else
          cmd_project_other(sub, args)
        end
      end

      # The verbs that change how a project is LABELLED (name, description, tags), one dispatch.
      private def self.cmd_project_label(sub : String, args : Array(String)) : Nil
        case sub
        when "rename"   then cmd_project_rename(args)
        when "describe" then cmd_project_describe(args)
        else                 cmd_project_tag(args)
        end
      end

      # The project-scoped configuration verbs, one dispatch of their own.
      private def self.cmd_project_config(sub : String, args : Array(String)) : Nil
        case sub
        when "scope"          then cmd_project_scope(args)
        when "sandbox"        then cmd_project_sandbox(args)
        when "env"            then cmd_project_env(args)
        when "network", "net" then cmd_project_network(args)
        else                       cmd_project_host_override(args)
        end
      end

      private def self.cmd_project_archive(args : Array(String)) : Nil
        case args.first?
        when "export" then cmd_project_export(args[1..])
        when "import" then cmd_project_import(args[1..])
        else               abort "gori run project: expected export or import"
        end
      end

      # Flags only (e.g. `--format json`) → list projects; any other word is refused.
      private def self.cmd_project_other(sub : String, args : Array(String)) : Nil
        if sub.starts_with?('-')
          cmd_project_list(args)
        else
          usage_abort unknown_verb_message("gori run project", sub,
            %w[list create rename describe tag switch use export import delete rm prune scope sandbox env host-override network net])
        end
      end

      private def self.print_project_help : Nil
        puts <<-HELP
          gori run project — list/create/delete projects, or manage project-scoped config

          Usage: gori run project [<subcommand>] [options]

          Subcommands:
            list               List current, active and captured projects. Use --all for note-only projects.
                               --query=TEXT narrows to the ones whose name, slug, short id,
                               bound workspace path or tag contains TEXT (--query=#TAG: a tag starting with TAG)
            create <name>      Create (or reopen) a project by name (--tag=TAG, repeatable)
            rename <name> <new>
                               Change a project's display name (its slug and short id stay)
            describe <name> <text>
                               Set the project's description (--clear removes it)
            tag <name> <tag>...
                               Replace the project's tags (--clear removes them)
            switch <name>      Pin the project every --project-less command reads (--clear unpins;
                               no name prints the default). GORI_PROJECT=<name> wins over the pin
            export <name>      Write a portable project archive (-o PATH)
            import <archive>   Import a project archive as a new project
            delete|rm <name>   Delete a project and everything captured in it
            prune              Delete every empty project whose bound workspace directory is gone
                               (a removed worktree's leftover); previews without --yes
            scope              Manage scope rules (list, add, update, delete, enable/disable)
            sandbox            Get/set the hard-containment sandbox gate (status, on, off)
            env                Manage project env vars ($ENV.KEY substitution; bare syntax: $KEY)
            host-override      Manage host overrides (list, add, update, delete)
            network            Get/set the project's own network settings (net.*): upstream proxy
                               and credentials, destination host, timeouts, capture cap, bind

          Examples:
            gori run project --format json
            gori run project list --all
            gori run project list --query=acme
            gori run project list --query=#bugbounty
            gori run project create "API test" --description="staging sweep" --tag=web --tag=staging
            gori run project rename api-test "API test (staging)"
            gori run project describe api-test --clear
            gori run project tag api-test web external
            gori run project delete api-test --yes
            gori run project prune --yes
            gori run project scope add --kind=include --type=host --pattern=api.example.com
            gori run project sandbox on
            gori run project env set TOKEN=secret
            gori run project host-override add --host=api.example.com --ip=10.0.0.1
            gori run project network set upstream_proxy=http://proxy.corp.example:3128
            gori run project network

          See 'gori run project <subcommand> --help' for more.
          HELP
      end

      # One row of `gori run project list`: the project (with the sidecars the row prints
      # already read), what the census found in it, and the two "this is the one your
      # commands are using" facts that pin it into the default listing however empty it is.
      record ProjectListRow,
        entry : ProjectRegistry::Entry,
        flows : Int64?,
        description : String?,
        current : Bool,
        tui_active : Bool,
        issues : Int64? = nil do
        def project : Project
          entry.project
        end

        # Nothing was ever captured here. `flows == nil` is the census failing to read the
        # db, which is emphatically NOT the same answer — see `Store.project_census`.
        def empty? : Bool
          flows == 0
        end

        # Kept in the default listing no matter what: hiding the project a `--project`-less
        # `gori run` reads, or the one the TUI has open, would answer "which project am I
        # on?" with silence — which is the confusion this whole listing exists to end.
        def pinned? : Bool
          current || tui_active
        end
      end

      # Which projects the default listing prints, and why each is marked.
      #
      # An operator working across worktrees accumulates a project per checkout — hundreds
      # of them, each holding nothing but a schema — and `list` dumping all of them buries
      # the two or three that hold captured traffic. So the default hides the EMPTY ones:
      # zero captured flows, judged by counting rows and NOT by db_size, because a project
      # created a second ago is the same 4 kB as a leftover from March and the operator
      # very much wants to see the one they just made.
      #
      # `default_db` is passed IN rather than taken as the head of `entries`, because
      # `--query` narrows what reaches here: the project a `--project`-less `gori run` reads
      # is the head of the WHOLE registry, and deriving it from a filtered list would move
      # the `◆` marker onto whatever the filter happened to leave first — the listing's one
      # answer to "which project am I on?", quietly pointing at the wrong project.
      #
      # Pure and separately testable: the census and `$GORI_HOME` are the caller's problem.
      private def self.project_list_rows(entries : Array(ProjectRegistry::Entry), counts : Array(Store::ProjectCensus),
                                         default_db : String?, active_db : String?,
                                         all : Bool) : Array(ProjectListRow)
        wanted = active_db.try { |path| Paths.canonical_file(path) }
        rows = entries.map_with_index do |entry, index|
          census = counts[index]
          ProjectListRow.new(entry, census.flows, census.description,
            current: !default_db.nil? && entry.project.db_path == default_db,
            tui_active: !wanted.nil? && Paths.canonical_file(entry.project.db_path) == wanted,
            issues: census.issues)
        end
        # The map above owns this array. Compact it in place, keeping
        # the original entries for hidden-count and listing notices.
        rows.select! { |row| row.pinned? || !row.empty? } unless all
        rows
      end

      # Keep the original array shape unless a caller needs to distinguish
      # hidden matches from a query that did not match anything.
      private def self.project_list_json(rows : Array(ProjectListRow), hidden : Int32, meta : Bool) : String
        # Leave room for paths, timestamps and counts without reserving
        # space proportional to an unbounded registry.
        capacity = rows.empty? ? 64 : {rows.size, 512}.min * 384
        String.build(capacity) do |io|
          JSON.build(io) do |j|
            if meta
              j.object do
                j.field "matched", rows.size + hidden
                j.field "hidden", hidden
                j.field("projects") { project_list_items(j, rows) }
              end
            else
              project_list_items(j, rows)
            end
          end
        end
      end

      # ISO date and local numeric offset, including +00:00 in UTC.
      private def self.project_list_time(time : Time) : String
        String.build(25) { |io| LocalTime.of(time).to_s(io, "%Y-%m-%dT%H:%M:%S%:z") }
      end

      private def self.project_list_items(j : JSON::Builder, rows : Array(ProjectListRow)) : Nil
        j.array do
          rows.each do |row|
            pr = row.project
            j.object do
              j.field "name", Utf8.subject(pr.name)
              j.field "id", row.entry.id.try { |value| Utf8.subject(value) }
              j.field "slug", Utf8.subject(row.entry.slug)
              j.field "db_path", Utf8.subject(pr.db_path)
              stats = pr.listing_stats
              j.field "db_size", stats[:db_size]
              # The fourth thing `--query` matches on, so a consumer filtering the same
              # way has the field to do it with rather than a match it cannot explain.
              j.field "workspace", row.entry.workspace.try { |value| Utf8.subject(value) }
              j.field "tags", row.entry.tags
              j.field "last_modified", stats[:last_modified].try(&.to_unix)
              j.field "time", stats[:last_modified].try { |t| project_list_time(t) }
              j.field "flows", row.flows
              # From the same census read, as MCP `list_projects` reports it (#2021).
              j.field "issues", row.issues
              # What the project is FOR, as `project create --description` and MCP
              # `create_project` store it. Written by this very command and readable
              # nowhere headless until now — MCP `project_info` is its other reader.
              j.field "description", row.description.try { |value| Utf8.subject(value) }
              j.field "current", row.current
              j.field "tui_active", row.tui_active
            end
          end
        end
      end

      private def self.project_list_tags(tags : Array(String)) : String
        return "" if tags.empty?
        return "  ##{CLI::Output.term_safe(tags.first)}" if tags.size == 1
        String.build do |io|
          tags.each { |tag| io << "  #" << CLI::Output.term_safe(tag) }
        end
      end

      private def self.cmd_project_list(args : Array(String)) : Nil
        format = :text
        all = false
        meta = false
        query = nil.as(String?)
        leftover = parse_args(args, "gori run project") do |p|
          p.banner = "Usage: gori run project [list] [options]"
          p.on("--meta", "With --json, return matched and hidden counts alongside projects") { meta = true }
          p.on("--all", "Include note-only and empty projects (current and active projects always appear unless filtered)") { all = true }
          p.on("--query=TEXT", "Keep only projects whose name, dir slug, short id, bound " \
                               "workspace path or tag contains TEXT (case-insensitive; #TAG: " \
                               "a tag starting with TAG)") { |v| query = once(query, v, "--query") }
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end
        usage_abort("gori run project list: --query must be valid UTF-8") if query.try(&.valid_encoding?) == false
        usage_abort("gori run project list: --meta requires --json") if meta && format != :json
        refuse_list_leftovers(leftover, "project",
          "list, create, switch, export, import, delete/rm, prune, scope, sandbox, env, network, host-override")

        registry = ProjectRegistry.new(Paths.projects_dir)
        entries = registry.entries
        # BEFORE the census, and that ordering is the point: `Store.project_census` opens
        # every project's database, while everything `--query` reads is a sidecar file
        # beside it. On a host with a project per worktree, `--query=acme` is now one
        # database open instead of hundreds.
        needle = ProjectRegistry.needle(query)
        filter = needle.try { |value| ProjectRegistry::Entry::Filter.new(value) }
        matched = filter ? entries.select(&.matches?(filter)) : entries
        # Text rows only need the flow count. Read the two extra JSON
        # fields on the same connection when requested.
        details = format == :json
        # Keep counts in match order without copying every Entry into
        # a second array. Resolve pins after the census as before.
        counts = matched.map do |entry|
          Store.project_census(entry.project.db_path, with_description: details, with_issues: details)
        end
        # The default is resolved over the WHOLE registry, before `--query` narrowed anything —
        # see `project_list_rows` — and by the same rule every command uses (`default_project`),
        # so a `GORI_PROJECT` or `project switch` pin moves the `◆` with it. A pin that names
        # nothing marks no row and says so, rather than marking the project it would NOT read.
        default_db = case chosen = default_project(registry, ENV[DEFAULT_PROJECT_ENV]?, read_default_pin, listing: entries)
                     in Tuple then chosen[0].db_path
                     in String
                       listing_notice "gori run project: #{chosen}"
                       nil
                     in Nil then nil
                     end
        rows = project_list_rows(matched, counts, default_db, Paths.read_active_project, all)
        hidden = matched.size - rows.size
        if format == :json
          puts project_list_json(rows, hidden, meta)
        elsif entries.empty?
          listing_notice "no projects yet — capture some traffic (gori run capture / the TUI) first, or create one with `gori run project create NAME`"
        else
          rows.each do |row|
            pr = row.project
            stats = pr.listing_stats
            ts = stats[:last_modified].try { |t| LocalTime.of(t).to_s("%Y-%m-%d %H:%M") } || "—"
            id = row.entry.id || "—"
            flows = row.flows.try(&.to_s) || "?"
            tags = project_list_tags(row.entry.tags)
            puts "#{project_row_marker(row)} #{CLI::Output.pad(terminal_project_name(pr.name), 24)}  #{id.ljust(8)}  #{ts}  " \
                 "#{CLI::Output.human_size(stats[:db_size]).rjust(8)}  #{flows.rjust(6)} flows#{tags}"
          end
        end
        # On STDERR in BOTH formats, so a `--format json` consumer's pipe stays a clean
        # array while the operator still learns why the list is short — the readings that
        # would otherwise send them to `create` for a project they already have.
        # `needle && query`, not `query`: a blank `--query=` narrowed nothing, so the notes
        # must not talk about a filter — while the sentences they DO print quote the
        # operator's own spelling, which only the raw string still has.
        project_list_notes(needle && query, entries, matched, rows, hidden, default_db).each do |line|
          listing_notice "gori run project list: #{line}"
        end
      end

      # What a shortened listing owes the operator, in the order it is worth saying. Three
      # absences, each of which reads as a finding about the host if left unsaid: a `--query`
      # that matched nothing is not "you have no projects", the empty-hiding lens still needs
      # its `--all` way out, and `--query` — unlike that lens, which PINS the row — can filter
      # out the very project the operator's other commands read, taking the `◆` marker that is
      # this listing's whole answer to "which project am I on?" with it.
      #
      # `query` is the operator's spelling of a narrowing that ACTUALLY narrowed, or nil.
      private def self.project_list_notes(query : String?, entries : Array(ProjectRegistry::Entry),
                                          matched : Array(ProjectRegistry::Entry),
                                          rows : Array(ProjectListRow), hidden : Int32,
                                          default_db : String?) : Array(String)
        notes = [] of String
        return notes if entries.empty?
        if query && matched.empty?
          notes << "no project matched --query=#{query} — #{entries.size} " \
                   "project#{entries.size == 1 ? "" : "s"} on this host; --query is a " \
                   "case-insensitive substring of the name, dir slug, short id, workspace path or tag"
        elsif hidden >= 1
          notes << "#{hidden} empty project#{hidden == 1 ? "" : "s"} hidden " \
                   "(nothing captured) — pass --all to list every project"
        end
        # Only when something DID match: after "no project matched", naming the default as
        # another thing the query excluded is the same sentence twice.
        if query && !matched.empty? && !rows.any?(&.current) &&
           (default = entries.find { |e| e.project.db_path == default_db })
          notes << "the project a --project-less run reads (#{default.slug}) does not match --query=#{query}"
        end
        notes
      end

      # Project names can come from older `.name` sidecars, including ones written before the
      # registry rejected controls. Keep every human-facing CLI rendering safe while leaving
      # JSON values intact for scripts.
      private def self.terminal_project_name(name : String, *, quoted : Bool = false) : String
        safe = CLI::Output.term_safe(name)
        quoted ? safe.inspect : safe
      end

      # The leading glyph naming why a row is pinned. `◆` is the project a `gori run` with
      # no `--project` reads; `◇` is the one the TUI last opened, shown only when the two
      # have drifted apart (they usually have not — opening a project in the TUI makes it
      # the most-recently-active one).
      private def self.project_row_marker(row : ProjectListRow) : String
        return "◆" if row.current
        row.tui_active ? "◇" : " "
      end

      # `gori run project create` — make a project without capturing into it first.
      # `gori run capture --project=NAME` already creates on demand, but that is the only
      # headless way to get one today: every other run subcommand aborts on an unknown
      # --project. This is the explicit, traffic-free door (CLI parity with MCP
      # create_project). Reopening by name is not an error — it mirrors both.
      private def self.cmd_project_create(args : Array(String)) : Nil
        description = nil.as(String?)
        tags = [] of String
        tagged = false # `--tag=` given at all: on a reopen even an empty one replaces the tags
        format = :text

        positional = parse_args(args, "gori run project create") do |p|
          p.banner = "Usage: gori run project create <name> [options]\n\n" \
                     "Create a project, or reopen the existing one with that name."
          p.on("--description=TEXT", "Description stored in the project's settings") { |v| description = once(description, v, "--description") }
          p.on("--tag=TAG", "Tag the project (repeatable, or comma-separated); on a reopen, replaces its tags") do |v|
            tagged = true
            tags.concat(v.split(','))
          end
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end

        usage_abort "gori run project create: missing <name>" if positional.empty?
        usage_abort "gori run project create: too many arguments (quote a name that contains spaces)" if positional.size > 1
        name = positional[0]
        usage_abort("gori run project create: --description must be valid UTF-8") if description.try(&.valid_encoding?) == false

        registry = ProjectRegistry.new(Paths.projects_dir)
        project, created = create_project_entry(registry, name, description.to_s, tagged ? tags : nil)

        if format == :json
          puts(JSON.build do |j|
            j.object do
              j.field "name", project.name
              j.field "id", registry.id_of(project)
              j.field "slug", registry.slug_of(project)
              j.field "db_path", project.db_path
              j.field "tags", registry.tags_of(project)
              j.field "created", created # false = reopened an existing same-name project
            end
          end)
        elsif created
          puts "Project #{terminal_project_name(project.name, quoted: true)} created (#{project.db_path})."
        else
          puts "Project #{terminal_project_name(project.name, quoted: true)} already exists — reopened (#{project.db_path})."
        end
      end

      # create_or_reopen rejects a new name that slugifies to nothing (blank / punctuation-only)
      # with a Gori::Error, and it both makes the directory and opens the DB — so a full,
      # read-only or otherwise unusable projects root surfaces as File::Error/IO::Error or a
      # driver error. Every one of them becomes a clean `gori run project create:` message
      # (the TUI picker's safe_create rescues the same four).
      private def self.create_project_entry(registry : ProjectRegistry, name : String,
                                            description : String, tags : Array(String)?) : {Project, Bool}
        registry.create_or_reopen(name, description, tags)
      rescue ex : Gori::Error
        usage_abort "gori run project create: #{ex.message} (#{terminal_project_name(name, quoted: true)})"
      rescue ex : File::Error | IO::Error
        project_create_failure("could not create project #{terminal_project_name(name, quoted: true)}: #{ex.message}")
      rescue ex : DB::Error | SQLite3::Exception
        project_create_failure("could not initialize the database for #{terminal_project_name(name, quoted: true)}: #{ex.message}")
      end

      private def self.project_create_failure(reason : String) : NoReturn
        abort "gori run project create: #{reason}", "open_failed", "NO_PROJECT"
      end

      # Export first makes a WAL-safe snapshot, then shows the sensitive-data inventory before
      # writing the archive. Existing destinations require an explicit --force.
      private def self.cmd_project_export(args : Array(String)) : Nil
        name, output_path, force, format = project_export_args(args)

        registry = ProjectRegistry.new(Paths.projects_dir)
        project = begin
          registry.find(name)
        rescue ex : ProjectRegistry::Ambiguous
          abort "gori run project export: #{ex.message}"
        end
        not_found_abort("gori run project export", "no project matching '#{terminal_project_name(name)}'") unless project

        approved = begin
          ProjectArchive::ExportDestination.new(ProjectArchive.expand_archive_path(output_path))
        rescue ex : File::Error
          failed_abort("gori run project export: could not inspect destination: #{ex.message}")
        end
        prepared = begin
          ProjectArchive.prepare_export(project)
        rescue ex : Gori::Error
          abort "gori run project export: #{ex.message}"
        rescue ex : File::Error | IO::Error | DB::Error | SQLite3::Exception
          failed_abort("gori run project export: could not snapshot #{terminal_project_name(project.name, quoted: true)}: #{ex.message}")
        end
        begin
          STDERR.puts "gori run project export: #{terminal_project_name(project.name, quoted: true)} — " \
                      "#{ProjectArchive.disclosure(prepared.inventory)}"
          destination = begin
            # The operator's path is theirs (no `archives_only`), but never inside the projects
            # dir: `--force` over a project's own database would leave it unopenable.
            prepared.write(approved, overwrite: force, protected_dir: Paths.projects_dir)
          rescue ex : ProjectArchive::DestinationExists
            prepared.close
            abort "gori run project export: #{ex.message} (use --force to replace it)"
          rescue ex : Gori::Error
            prepared.close
            abort "gori run project export: #{ex.message}"
          rescue ex : File::Error | IO::Error | DB::Error | SQLite3::Exception
            prepared.close
            failed_abort("gori run project export: could not write archive: #{ex.message}")
          end
          if format == :json
            puts archive_json(registry, project, destination, File.info?(destination).try(&.size))
          else
            puts "Project #{terminal_project_name(project.name, quoted: true)} exported to #{CLI::Output.term_line(destination)}."
          end
        ensure
          prepared.close
        end
      end

      # `project export`'s argv: {name, -o PATH, --force, format}, or an abort.
      private def self.project_export_args(args : Array(String)) : {String, String, Bool, Symbol}
        output = nil.as(String?)
        force = false
        format = :text
        project_flag = nil.as(String?)
        positional = parse_args(args, "gori run project export") do |p|
          p.banner = "Usage: gori run project export <name> | --project NAME -o PATH [--force] [--format json]\n\n" \
                     "Snapshot a project database into one portable .gori archive."
          p.on("-o PATH", "--output=PATH", "Write the archive to PATH") { |v| output = once(output, v, "-o/--output") }
          p.on("--force", "Replace an existing destination file") { force = true }
          # The flag every other `gori run` command names its project with; same as <name>.
          p.on("--project=NAME", "Project to export (same as <name>)") { |v| project_flag = once(project_flag, v, "--project") }
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end
        if flag = project_flag
          abort "gori run project export: name the project once (<name> or --project)" unless positional.empty?
          positional << flag
        end
        abort "gori run project export: missing <name>" if positional.empty?
        abort "gori run project export: too many arguments (expected one <name>)" if positional.size > 1
        output_path = output
        unless output_path && !output_path.strip.empty?
          usage_abort "gori run project export: missing -o PATH"
        end
        # `import` reads `-` as stdin, so `-o -` reads as stdout; it wrote a file named `-`.
        abort "gori run project export: -o - is not supported (the archive is a file); name a path" if output_path == "-"
        {positional.first, output_path, force, format}
      end

      # An import never reopens or overwrites an existing project. --name gives the imported
      # copy a different display name when the archive came from this same registry.
      private def self.cmd_project_import(args : Array(String)) : Nil
        name = nil.as(String?)
        format = :text
        positional = parse_args(args, "gori run project import") do |p|
          p.banner = "Usage: gori run project import <archive.gori> [--name NEW] [--format json]\n\n" \
                     "Validate and register a portable project archive."
          p.on("--name=NAME", "Display name for the imported project (default: archive name)") { |v| name = v }
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end
        abort "gori run project import: missing <archive>" if positional.empty?
        abort "gori run project import: too many arguments (expected one <archive>)" if positional.size > 1

        prepared = begin
          ProjectArchive.prepare_import(positional.first)
        rescue ex : Gori::Error
          abort "gori run project import: #{ex.message}"
        rescue ex : File::Error | IO::Error | DB::Error | SQLite3::Exception
          failed_abort("gori run project import: could not read archive: #{ex.message}")
        end
        begin
          STDERR.puts "gori run project import: #{terminal_project_name(prepared.manifest.project_name, quoted: true)} — " \
                      "#{ProjectArchive.disclosure(prepared.inventory)}"
          registry = ProjectRegistry.new(Paths.projects_dir)
          project = begin
            prepared.import_into(registry, name)
          rescue ex : Gori::Error
            prepared.close
            abort "gori run project import: #{import_error_message(ex.message || "", name)}"
          rescue ex : File::Error | IO::Error
            prepared.close
            failed_abort("gori run project import: could not register project: #{ex.message}")
          end
          if format == :json
            puts archive_json(registry, project, Path[positional.first].expand(home: true).to_s, prepared.archive_bytes)
          else
            puts "Project #{terminal_project_name(project.name, quoted: true)} imported (#{project.db_path})."
          end
        ensure
          prepared.close
        end
      end

      # `project export|import --format json`: the project (as `project create` names it) and
      # the archive written or read, with its size.
      def self.archive_json(registry : ProjectRegistry, project : Project, archive : String, bytes : Int64?) : String
        JSON.build do |j|
          j.object do
            j.field "name", project.name
            j.field "id", registry.id_of(project)
            j.field "slug", registry.slug_of(project)
            j.field "db_path", project.db_path
            j.field "path", archive
            j.field "bytes", bytes
          end
        end
      end

      # The registry's refusal, with the flag that resolves a name clash named (#1389). The
      # sentence ("… choose another name") is shared with the TUI and MCP, which have their own
      # ways to pick one, so the CLI's spelling of "another name" is added here, not there —
      # and only when the operator has not already passed `--name`.
      def self.import_error_message(message : String, name : String?) : String
        return message unless name.nil? && message.includes?("choose another name")
        "#{message} (pass --name NEW to import it under another; `gori run project rename` changes either name later)"
      end

      # `gori run project delete` — remove a project directory and everything in it. Until
      # now this lived only in the TUI picker (confirm modal) and MCP delete_project
      # (dry-run + token). Irreversible, so the headless form keeps the same two steps:
      # without --yes it prints what would go and exits non-zero.
      private def self.cmd_project_delete(args : Array(String)) : Nil
        yes = false
        format = :text

        positional = parse_args(args, "gori run project delete") do |p|
          p.banner = "Usage: gori run project delete|rm <name> [options]\n\n" \
                     "Permanently removes the project directory: captured flows, issues,\n" \
                     "notes, scope, everything. Without --yes it only previews the target.\n" \
                     "<name> matches a short id, id prefix, directory slug, or display name."
          p.on("--yes", "Actually delete (without it, nothing is removed)") { yes = true }
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end

        abort "gori run project delete: missing <name>" if positional.empty?
        abort "gori run project delete: too many arguments (expected one <name>)" if positional.size > 1
        name = positional[0]

        registry = ProjectRegistry.new(Paths.projects_dir)
        project = begin
          registry.find(name)
        rescue ex : ProjectRegistry::Ambiguous
          # Display names are deliberately NOT unique, and `#find` now refuses a name that
          # addresses two projects on every surface (#1163) — the rule this command used to
          # keep for itself, since a guess is not good enough for an rm_rf.
          abort "gori run project delete: #{ex.message}"
        end
        project ||= abort_unknown_project(registry, name, "gori run project delete", format)
        print_delete_preview(registry, project, format) unless yes # NoReturn

        # Read the sidecars while they still exist — rm_rf takes them with the directory.
        id = registry.id_of(project)
        slug = registry.slug_of(project)
        # `delete` clears the pin when it named this project (#1387), so the next command is
        # told there is no pin rather than that the pinned project vanished.
        was_default = begin
          registry.delete(project) # refuses while another live instance holds the capture lock
        rescue ex : Gori::Error
          abort "gori run project delete: #{ex.message}"
        rescue ex : File::Error | IO::Error
          failed_abort("gori run project delete: could not remove #{project.dir}: #{ex.message}")
        end

        if format == :json
          puts(JSON.build do |j|
            j.object do
              j.field "ok", true
              j.field "deleted", true
              j.field "name", project.name
              j.field "id", id
              j.field "slug", slug
              j.field "dir", project.dir
              j.field "db_path", project.db_path
              j.field "unpinned_default", true if was_default
            end
          end)
        else
          puts "Project #{terminal_project_name(project.name, quoted: true)} deleted (#{project.dir})."
          STDERR.puts "gori run project delete: it was the pinned default project — the pin is cleared " \
                      "(the default is the most recently active project again)" if was_default
        end
      end

      # Which projects `prune` removes: bound to a workspace directory that no longer exists, and
      # holding nothing. A project with no binding was made by hand and is never pruned, however
      # empty. Every "could not tell" keeps it: a workspace whose stat raises (EACCES, a stale
      # mount), a database `Store.project_empty?` cannot read, a file in the directory gori did
      # not put there (an env-migration backup, the operator's own).
      def self.prunable_projects(entries : Array(ProjectRegistry::Entry)) : Array(ProjectRegistry::Entry)
        entries.select do |entry|
          (ws = entry.workspace) && !(Dir.exists?(ws) rescue true) && prune_empty?(entry.project)
        end
      end

      # The files a project directory holds with nothing in it: the database, its journal and
      # lock files, the registry's sidecars, and the presence/status markers live sessions write.
      private PRUNE_SIDECARS = {Project::DB_FILE, "#{Project::DB_FILE}-wal", "#{Project::DB_FILE}-shm",
                                Project::DB_FILE + AgentPresence::DIR_SUFFIX, Project::DB_FILE + AgentPresence::TUI_DIR_SUFFIX,
                                ProjectRegistry::NAME_FILE, ProjectRegistry::ID_FILE, ProjectRegistry::WORKSPACE_FILE,
                                CaptureStatus::STATUS_FILE}

      private def self.prune_empty?(project : Project) : Bool
        files = Dir.children(project.dir) rescue return false
        files.all? { |f| PRUNE_SIDECARS.includes?(f) || f.ends_with?(".lock") } &&
          Store.project_empty?(project.db_path) == true
      end

      # `gori run project prune` — every `gori mcp` started in a new worktree binds a project to
      # it, and removing the worktree leaves that project behind. Without --yes it lists them and
      # exits non-zero, as `delete` previews; a project another instance has open is skipped.
      private def self.cmd_project_prune(args : Array(String)) : Nil
        yes = false
        format = :text
        parse_no_positionals(args, "gori run project prune", "prune takes only options") do |p|
          p.banner = "Usage: gori run project prune [options]\n\n" \
                     "Deletes every project bound to a workspace directory that no longer\n" \
                     "exists and holding nothing (no flows, repeaters, issues, notes, rules,\n" \
                     "…). Without --yes it only lists them."
          p.on("--yes", "Actually delete (without it, nothing is removed)") { yes = true }
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end

        registry = ProjectRegistry.new(Paths.projects_dir)
        targets = prunable_projects(registry.entries)
        skipped = {} of String => String
        deleted = [] of ProjectRegistry::Entry
        if yes
          targets.each do |entry|
            # Re-judged under `delete`'s open lock; it clears the pin when it named this project.
            if registry.delete(entry.project, -> { prune_empty?(entry.project) })
              STDERR.puts "gori run project prune: #{entry.slug} was the pinned default project — the pin is cleared"
            end
            deleted << entry
          rescue ex : Gori::Error | File::Error | IO::Error
            skipped[entry.slug] = ex.message || ex.class.name
          end
        else
          # The preview lists what `--yes` would remove, so a project `delete` will refuse is a
          # skip here too, as `project delete`'s preview reports `deletable`.
          targets.each { |entry| skipped[entry.slug] = "open in another gori instance" if OpenLock.in_use?(entry.project.db_path) }
          targets = targets.reject { |entry| skipped.has_key?(entry.slug) }
        end

        print_prune_report(yes ? deleted : targets, skipped, yes, format)
        usage_abort("gori run project prune: #{targets.size} project(s) would be deleted — re-run with --yes", "CONFIRM_REQUIRED") if !yes && !targets.empty?
        exit 1 unless skipped.empty?
      end

      private def self.print_prune_report(rows : Array(ProjectRegistry::Entry), skipped : Hash(String, String),
                                          yes : Bool, format : Symbol) : Nil
        if format == :json
          puts(JSON.build do |j|
            j.object do
              j.field "dry_run", !yes
              j.field "projects" do
                j.array do
                  rows.each do |entry|
                    j.object do
                      j.field "name", entry.project.name
                      j.field "id", entry.id
                      j.field "slug", entry.slug
                      j.field "workspace", entry.workspace
                    end
                  end
                end
              end
              j.field "skipped" { j.array { skipped.each { |slug, why| j.object { j.field "slug", slug; j.field "reason", why } } } }
            end
          end)
        else
          rows.each do |entry|
            puts "#{CLI::Output.pad(terminal_project_name(entry.project.name), 32)}  #{terminal_project_name(entry.workspace || "")}"
          end
          skipped.each { |slug, why| STDERR.puts "gori run project prune: skipped #{slug}: #{why}" }
          if rows.empty? && skipped.empty?
            STDERR.puts "gori run project prune: nothing to prune"
          elsif yes
            STDERR.puts "gori run project prune: deleted #{rows.size} of #{rows.size + skipped.size}"
          end
        end
      end

      private def self.abort_unknown_project(registry : ProjectRegistry, name : String, cmd : String,
                                             format : Symbol = :text) : NoReturn
        not_found_abort(cmd, "no project matching '#{terminal_project_name(name)}'#{have_projects(registry, name)}", format)
      end

      # The project a project-admin verb names, by `ProjectRegistry#find`'s rules; refused when
      # the name addresses two (#1163) or none.
      private def self.find_named_project(registry : ProjectRegistry, name : String, cmd : String) : Project
        found = begin
          registry.find(name)
        rescue ex : ProjectRegistry::Ambiguous
          abort "#{cmd}: #{ex.message}"
        end
        found || abort_unknown_project(registry, name, cmd)
      end

      # `gori run project rename <name> <new-name>` (#1703): the display name only, as the
      # picker's rename. The directory slug and short id stay, so `--project` by either, an open
      # capture and the `project switch` pin all keep pointing at it.
      private def self.cmd_project_rename(args : Array(String)) : Nil
        positional = parse_args(args, "gori run project rename") do |p|
          p.banner = "Usage: gori run project rename <name> <new-name>\n\n" \
                     "Change a project's display name. Its directory slug and short id stay.\n" \
                     "<name> matches a short id, id prefix, directory slug, or display name."
        end
        unless positional.size == 2
          abort "gori run project rename: expected <name> <new-name> (quote a name that contains spaces)"
        end
        registry = ProjectRegistry.new(Paths.projects_dir)
        project = find_named_project(registry, positional[0], "gori run project rename")
        renamed = begin
          registry.rename(project, positional[1])
        rescue ex : Gori::Error | File::Error | IO::Error
          abort "gori run project rename: #{ex.message}"
        end
        puts "Project #{terminal_project_name(project.name, quoted: true)} renamed to " \
             "#{terminal_project_name(renamed.name, quoted: true)}."
      end

      # `gori run project describe <name> <text> | --clear` (#1703). `create --description`
      # cannot clear one: a reopen skips an empty description, since it cannot tell "omitted"
      # from "empty".
      private def self.cmd_project_describe(args : Array(String)) : Nil
        clear = false
        positional = parse_args(args, "gori run project describe") do |p|
          p.banner = "Usage: gori run project describe <name> <text>\n" \
                     "       gori run project describe <name> --clear\n\n" \
                     "Set or clear the project's description: the note on what the engagement is\n" \
                     "for, shown on the Project tab and read by MCP project_info."
          p.on("--clear", "Remove the description") { clear = true }
        end
        text = describe_text(positional, clear)
        registry = ProjectRegistry.new(Paths.projects_dir)
        project = find_named_project(registry, positional[0], "gori run project describe")
        with_store(project) do |store|
          # The mark goes too: the same words an archive brought, set here, are this operator's.
          ok = store.set_settings([{Project::DESCRIPTION_KEY, text}, {Project::IMPORTED_DESCRIPTION_KEY, nil}] of {String, String?})
          ok || busy_abort("gori run project describe", "project is busy (write did not commit) — try again", store)
        end
        puts "Project #{terminal_project_name(project.name, quoted: true)} description #{text ? "set" : "cleared"}."
      end

      # `gori run project tag <name> <tag>... | --clear`: replace the project's tags, the edit
      # the TUI Project tab's Edit tags makes. Each argument may itself be comma-separated.
      private def self.cmd_project_tag(args : Array(String)) : Nil
        clear = false
        positional = parse_args(args, "gori run project tag") do |p|
          p.banner = "Usage: gori run project tag <name> <tag>...\n" \
                     "       gori run project tag <name> --clear\n\n" \
                     "Replace the project's tags: the labels that classify the engagement (web,\n" \
                     "bugbounty, …), searched as #TAG by the picker and project list --query."
          p.on("--clear", "Remove every tag") { clear = true }
        end
        abort "gori run project tag: missing <name>" if positional.empty?
        abort "gori run project tag: pass <tag>... or --clear, not both" if clear && positional.size > 1
        abort "gori run project tag: missing <tag> (or --clear to remove the tags)" if !clear && positional.size == 1
        registry = ProjectRegistry.new(Paths.projects_dir)
        project = find_named_project(registry, positional[0], "gori run project tag")
        tags = begin
          registry.set_tags(project, positional[1..].flat_map(&.split(',')))
        rescue ex : Gori::Error | File::Error | IO::Error
          abort "gori run project tag: #{ex.message}"
        end
        if tags.empty?
          puts "Project #{terminal_project_name(project.name, quoted: true)} tags cleared."
        else
          puts "Project #{terminal_project_name(project.name, quoted: true)} tagged " \
               "#{tags.map { |t| "##{CLI::Output.term_safe(t)}" }.join(' ')}."
        end
      end

      # The description `describe` stores, nil for `--clear`; every refusal is argv-only.
      private def self.describe_text(positional : Array(String), clear : Bool) : String?
        abort "gori run project describe: missing <name>" if positional.empty?
        abort "gori run project describe: too many arguments (quote a description that contains spaces)" if positional.size > 2
        abort "gori run project describe: pass <text> or --clear, not both" if clear && positional.size == 2
        return nil if clear
        text = positional[1]?.try(&.strip)
        abort "gori run project describe: missing <text> (or --clear to remove the description)" unless text
        abort "gori run project describe: the description is empty — pass --clear to remove it" if text.empty?
        abort "gori run project describe: the description is not valid UTF-8" unless text.valid_encoding?
        text
      end

      # What --yes would destroy. Exits NON-ZERO: this path removed nothing, and a script
      # that forgot --yes must not read a 0 as "it's gone".
      #
      # BOTH guards `ProjectRegistry#delete` applies, not only the capture lock. Reporting
      # just that one, the preview said "Capture: not running" and "re-run with --yes" for a
      # project an MCP server merely had OPEN — and `--yes` then refused it with "project is
      # open in another gori instance — close it there first". The preview exists to describe
      # the delete about to happen, so it must not promise one the confirmed call declines.
      # MCP's dry run already reports both (`open_in_another_instance`), and the TUI picker
      # splits the blocked targets off before it offers the confirm at all; this is the same
      # pairing at the surface that missed it.
      #
      # After `project_object_counts`, which opens and closes a read-only handle of its own:
      # probing while that handle is alive would find OUR OWN lock and report every project
      # as held by a peer.
      private def self.print_delete_preview(registry : ProjectRegistry, project : Project, format : Symbol) : NoReturn
        flows, issues = project_object_counts(project)
        locked = capture_running?(project)
        open_elsewhere = OpenLock.in_use?(project.db_path)
        if format == :json
          puts(JSON.build do |j|
            j.object do
              j.field "dry_run", true
              j.field "deleted", false
              j.field "name", project.name
              j.field "id", registry.id_of(project)
              j.field "slug", registry.slug_of(project)
              j.field "dir", project.dir
              j.field "db_path", project.db_path
              j.field "flows", flows
              j.field "issues", issues
              j.field "db_size", project.db_size
              j.field "disk_size", project.disk_size
              # NULL is a third answer, not a missing one: the probe itself can fail (see
              # `capture_running?`), and reporting that as `false` is the same lie as
              # reporting it as "not held" — `deletable` below folds it in.
              j.field "capture_lock_held", locked
              j.field "open_in_another_instance", open_elsewhere
              # One field for "would --yes actually remove this", so a script does not have to
              # re-derive the refusal rule from the two locks beside it.
              j.field "deletable", locked == false && !open_elsewhere
            end
          end)
        else
          puts "Project:  #{terminal_project_name(project.name)}  (id #{registry.id_of(project) || "—"}, slug #{registry.slug_of(project)})"
          puts "Dir:      #{project.dir}"
          puts "Flows:    #{flows || "—"}"
          puts "Issues:   #{issues || "—"}"
          puts "On disk:  #{CLI::Output.human_size(project.disk_size)}"
          puts "Capture:  #{capture_line(locked)}"
          puts "Open:     #{open_elsewhere ? "HELD by another gori instance (an MCP server, a second TUI, …)" : "no other instance"}"
        end
        abort "gori run project delete: #{delete_preview_verdict(project, locked, open_elsewhere)}"
      end

      private def self.capture_line(locked : Bool?) : String
        case locked
        when true  then "RUNNING in another gori instance"
        when false then "not running"
        else            "UNKNOWN — the capture lock could not be probed"
        end
      end

      # The preview's closing line: what `--yes` would do from here. Spelled from the same two
      # facts the guards above report, so the sentence cannot predict a delete that
      # `ProjectRegistry#delete` is going to refuse a moment later.
      #
      # `locked` is TRISTATE and the nil arm is not a rounding error: `ProjectRegistry#delete`
      # refuses a project whose capture lock it cannot probe ("cannot check the capture lock
      # for \u2026"), so folding "unknown" into "not running" would put this sentence right back
      # to inviting a `--yes` that aborts — the defect the rest of this method exists to close,
      # one state over.
      private def self.delete_preview_verdict(project : Project, locked : Bool?,
                                              open_elsewhere : Bool) : String
        return "nothing deleted — re-run with --yes to remove #{project.dir}" if locked == false && !open_elsewhere
        reason = case
                 # Capture named first when several are true: it is the most specific answer
                 # (a capturer also holds the database open), and the one with an obvious
                 # next step.
                 when locked      then "is held by a live capture"
                 when locked.nil? then "has a capture lock this command cannot read — check the directory's permissions"
                 else                  "is held by another gori instance"
                 end
        "nothing deleted — #{project.dir} #{reason}; " \
        "--yes would be refused until that clears"
      end

      # Is another live instance capturing into this project? `CaptureLock.held?` probes by
      # ACQUIRING the lock (it creates the lock file and re-raises anything that is not
      # contention), so a project directory this user can read but not write raises here —
      # and a command that promised to only look must not blow up on that.
      #
      # nil is UNKNOWN, not "no". It used to be `false`, on the reasoning that "the delete
      # itself re-probes through ProjectRegistry#delete, which is where being wrong matters"
      # — and that was exactly backwards: `delete` re-probes and REFUSES on the same failure,
      # so a preview calling it "not running" ended in "re-run with --yes" for a delete that
      # then aborted with "cannot check the capture lock for \u2026". Three states, reported as
      # three (`capture_line`, `deletable`, `delete_preview_verdict`).
      private def self.capture_running?(project : Project) : Bool?
        CaptureLock.held?(project.dir)
      rescue
        nil
      end

      # Flow + issue counts for the delete preview, from a short-lived READ-ONLY handle of its
      # own — two aggregates never needed a writer fiber, and the project being previewed for
      # deletion may well have a live capture on the other end of it (#752).
      # Best-effort: a locked or corrupt DB reports nil rather than failing the preview
      # (mirrors MCP delete_project's dry run).
      private def self.project_object_counts(project : Project) : {Int64?, Int32?}
        return {nil, nil} unless File.exists?(project.db_path)
        store = Store.open(project.db_path, retention_flows: Store::RETENTION_UNLIMITED, read_only: true)
        begin
          {store.count, store.count_issues}
        ensure
          store.close
        end
      rescue
        {nil, nil}
      end

      private def self.cmd_project_scope(args : Array(String)) : Nil
        sub = args.first?
        case sub
        when "add"
          cmd_scope_add(args[1..])
        when "update", "edit"
          cmd_scope_update(args[1..])
        when "delete", "rm"
          cmd_scope_delete(args[1..])
        when "enable"
          cmd_scope_set_enabled(true, args[1..])
        when "disable"
          cmd_scope_set_enabled(false, args[1..])
        when "list"
          cmd_scope_list(args[1..])
        when "sync"
          cmd_scope_sync(args[1..])
        when nil
          cmd_scope_list(args)
        else
          if (s = sub) && s.starts_with?('-')
            cmd_scope_list(args)
          else
            usage_abort "gori run project scope: unknown subcommand '#{sub}'\n" \
                        "Usage: gori run project scope [list options] | add | update|edit <rule-id> | delete|rm <rule-id> | enable | disable | sync --from FILE|-"
          end
        end
      end

      private def self.cmd_scope_list(args : Array(String)) : Nil
        proj = ProjectFlags.new
        format = :text

        leftover = parse_args(args, "gori run project scope") do |p|
          p.banner = "Usage: gori run project scope [options]\n\n" \
                     "Or run with a subcommand:\n" \
                     "  gori run project scope add --kind=include/exclude --type=host/string/regex --pattern=...\n" \
                     "  gori run project scope update|edit <rule-id> [--kind=... --type=... --pattern=...]\n" \
                     "  gori run project scope delete|rm <rule-id>\n" \
                     "  gori run project scope enable\n" \
                     "  gori run project scope disable\n" \
                     "  gori run project scope sync --from FILE|- [--dry-run]   (replace with a --format json document)"
          project_options(p, proj, "read")
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end
        refuse_list_leftovers(leftover, "project scope",
          "add, update/edit, delete/rm, enable, disable, list, sync")

        project = resolve_read_project(proj.name, proj.db)
        with_store(project, read_only: true) do |store|
          scope = Scope.load(store)
          if format == :json
            puts(JSON.build { |j| scope_doc_json(j, scope) })
          else
            puts "Scope filtering: #{scope.enabled? ? "ENABLED" : "DISABLED"}"
            puts scope_gate_line(scope)
            unless (bypass = scope.bypass_hosts).empty?
              puts "Bypass hosts (relayed blind: not decrypted, recorded or sandboxed): #{CLI::Output.term_line(bypass.join(", "))}"
            end
            if scope.rules.empty?
              puts "No scope rules configured."
            else
              scope.rules.each do |r|
                puts "##{r.id}  #{CLI::Output.term_line(r.kind).ljust(8)}  #{CLI::Output.term_line(r.match_type).ljust(6)}  #{CLI::Output.term_line(r.pattern)}"
              end
            end
          end
        end
      end

      # The OTHER thing scope rules do (#1388). "Scope filtering" is the enabled flag — the TUI's
      # `s` lens — but the gate every active send passes (`Outbound.cli` / `.agent`) is armed by
      # the rules existing at all (`Scope#configured?`), enabled or not. A listing that said only
      # "DISABLED" read as "nothing is enforced" while `gori run send` refused out-of-scope
      # targets. By design; now said.
      #
      # The Sandbox is said too (#1694): it refuses an out-of-scope send whatever the rules or
      # --allow-unscoped say (`Outbound#send_block`), so "not restricted" beside it was false.
      # So is the sweeps' exclude, which `--allow-unscoped` does not lift (`sweep_block`), and
      # an excludes-only scope, which includes nothing and so leaves every target out of scope.
      def self.scope_gate_line(scope : Scope) : String
        n = scope.rules.size
        line =
          if scope.configured?
            "Active-send gate: ON (#{Gori.plural(n, "rule")}) — send/repeater/fuzz/mine/discover and MCP " \
            "refuse a target these rules leave out of scope unless --allow-unscoped / allow_unscoped:true; " \
            "an exclude rule still stops fuzz/mine/discover"
          elsif scope.sandbox?
            "Active-send gate: no rules — but the Sandbox refuses every send until an include rule exists"
          else
            "Active-send gate: no rules — `gori run` sends are not restricted (MCP refuses every send until a rule exists)"
          end
        line += ". No include rule, so every target is out of scope" if scope.configured? && scope.include_count.zero?
        line += ". Sandbox ON: an out-of-scope send is refused even under --allow-unscoped" if scope.configured? && scope.sandbox?
        line
      end

      # The whole scope as `scope --format json` prints it — and the document `scope sync`
      # reads back, so a host can list, edit and sync without translating between two shapes.
      def self.scope_doc_json(j : JSON::Builder, scope : Scope) : Nil
        j.object do
          j.field "enabled", scope.enabled?
          j.field "active_send_gate", scope.configured?
          j.field "sandbox", scope.sandbox?
          j.field "rules" do
            j.array { scope.rules.each { |r| scope_rule_json(j, r) } }
          end
          j.field "bypass_hosts", scope.bypass_hosts
          # Read-only, like `active_send_gate`: a `scope sync` document may carry it back.
          j.field "generation", scope.generation
        end
      end

      # A `scope sync` document, read: its rules as {kind, match_type, pattern} and the flags it
      # sets (nil = leave as is), or why it is refused. The shape is `scope --format json`'s.
      # `id` and `active_send_gate` are read-only facts that document carries and are ignored;
      # any OTHER key is refused rather than skipped, so a document written for a newer gori
      # that names something this one cannot enforce is not half-applied.
      #
      # Every section is optional and an ABSENT one is left exactly as it is, so a host that only
      # manages `bypass_hosts` sends `{"bypass_hosts": [...]}` and cannot race the operator's rule
      # edits with a read-modify-write. Present means "make it exactly this": `"rules": []` clears
      # the rules. A document naming no section at all is refused, since it can only be a mistake.
      record ScopeDoc, rules : Array({String, String, String})?, enabled : Bool?, sandbox : Bool?,
        bypass : Array(String)? = nil

      SCOPE_DOC_KEYS  = %w[enabled active_send_gate sandbox rules bypass_hosts generation]
      SCOPE_RULE_KEYS = %w[id kind type pattern]

      def self.parse_scope_doc(text : String) : ScopeDoc | String
        doc = JSON.parse(text.lchop('\uFEFF')).as_h? || return "the document must be a JSON object"
        if unknown = doc.keys.find { |k| !k.in?(SCOPE_DOC_KEYS) }
          return "unknown key #{unknown.inspect} (this gori reads #{SCOPE_DOC_KEYS.join(", ")})"
        end
        if err = scope_doc_read_only_error(doc)
          return err
        end
        enabled = scope_doc_flag(doc, "enabled")
        return enabled if enabled.is_a?(String)
        sandbox = scope_doc_flag(doc, "sandbox")
        return sandbox if sandbox.is_a?(String)
        rules = scope_doc_rules(doc)
        return rules if rules.is_a?(String)
        bypass = scope_doc_bypass(doc)
        return bypass if bypass.is_a?(String)
        if {rules, enabled, sandbox, bypass}.all?(Nil)
          return "nothing to sync: name at least one of rules, enabled, sandbox, bypass_hosts " \
                 "(a section the document leaves out is left as it is)"
        end
        ScopeDoc.new(rules, enabled, sandbox, bypass)
      rescue ex : JSON::ParseException
        "not JSON: #{ex.message}"
      end

      # Why a read-only fact the listing carries (and a document may carry back) has the wrong
      # type, or nil: they are ignored, but a wrong type is still a wrong document.
      private def self.scope_doc_read_only_error(doc : Hash(String, JSON::Any)) : String?
        gate = scope_doc_flag(doc, "active_send_gate")
        return gate if gate.is_a?(String)
        if (g = doc["generation"]?) && g.as_i64?.nil?
          return "generation must be an integer (it is read-only and ignored)"
        end
        nil
      end

      # `rules`: nil when absent (left as is), else the rules, else why they are refused.
      private def self.scope_doc_rules(doc : Hash(String, JSON::Any)) : Array({String, String, String}) | String?
        return nil unless v = doc["rules"]?
        list = v.as_a? || return "rules must be an array (an empty one clears the rules; leave it out to keep them)"
        rules = [] of {String, String, String}
        list.each_with_index do |entry, i|
          rule = parse_scope_doc_rule(entry)
          return "rules[#{i}]: #{rule}" if rule.is_a?(String)
          rules << rule
        end
        rules.uniq
      end

      # `bypass_hosts`: nil when absent (left as is), else the list, else why it is refused.
      private def self.scope_doc_bypass(doc : Hash(String, JSON::Any)) : Array(String) | String?
        return nil unless v = doc["bypass_hosts"]?
        list = v.as_a? || return "bypass_hosts must be an array of host names"
        hosts = [] of String
        list.each_with_index do |entry, i|
          host = entry.as_s? || return "bypass_hosts[#{i}] must be a string"
          if err = Scope.bypass_pattern_error(host)
            return "bypass_hosts[#{i}]: #{err}"
          end
          hosts << host
        end
        return "bypass_hosts: at most #{Scope::BYPASS_MAX} entries" if hosts.size > Scope::BYPASS_MAX
        hosts
      end

      # A flag a sync document may set: nil when absent, else its boolean, else why not.
      private def self.scope_doc_flag(doc : Hash(String, JSON::Any), key : String) : Bool | String?
        return nil unless v = doc[key]?
        b = v.as_bool?
        b.nil? ? "#{key} must be true or false" : b
      end

      # One `rules` entry, validated exactly as `scope add` validates its flags. A field that is
      # present must have its type: `"kind": ["exclude"]` or `"kind": null` is refused, not read as
      # the default `include` — a malformed carve-out must not land as an admission.
      private def self.parse_scope_doc_rule(entry : JSON::Any) : {String, String, String} | String
        rule = entry.as_h? || return "must be an object"
        if unknown = rule.keys.find { |k| !k.in?(SCOPE_RULE_KEYS) }
          return "unknown key #{unknown.inspect}"
        end
        if err = scope_doc_rule_type_error(rule)
          return err
        end
        kind = rule["kind"]?.try(&.as_s) || "include"
        type = rule["type"]?.try(&.as_s) || "host"
        pattern = rule["pattern"]?.try(&.as_s).try(&.strip)
        return "pattern is required" if pattern.nil? || pattern.empty?
        return "invalid kind #{kind.inspect} (include or exclude)" unless kind.in?(Scope::KINDS)
        return "invalid type #{type.inspect} (host, string or regex)" unless type.in?(Scope::TYPES)
        Scope.validation_error(type, pattern) || {kind, type, pattern}
      end

      # Why a field a rule entry carries has the wrong JSON type, or nil.
      private def self.scope_doc_rule_type_error(rule : Hash(String, JSON::Any)) : String?
        if (id = rule["id"]?) && id.as_i64?.nil?
          return "id must be an integer (it is read-only and ignored)"
        end
        {"kind", "type", "pattern"}.find { |key| (v = rule[key]?) && v.as_s?.nil? }.try { |key| "#{key} must be a string" }
      end

      # `gori run project scope sync`: make the scope exactly a document's, in one transaction.
      private def self.cmd_scope_sync(args : Array(String)) : Nil
        proj = ProjectFlags.new
        from : String? = nil
        dry_run = false
        format = :text
        prefix = "gori run project scope sync"
        parse_no_positionals(args, prefix, "pass the document as --from FILE (or --from - for stdin)") do |p|
          p.banner = "Usage: gori run project scope sync --from FILE|- [--dry-run] [options]\n\n" \
                     "Replace the project's scope with a document shaped like `gori run project scope --format json`:\n" \
                     "{\"rules\": [{\"kind\": \"include\", \"type\": \"host\", \"pattern\": \"*.acme.test\"}, …],\n" \
                     " \"sandbox\": true, \"enabled\": true, \"bypass_hosts\": [\"api.model.test\", \"*.model.test:8443\"]}.\n" \
                     "Each section is optional and one the document leaves out is left as it is; a present one\n" \
                     "is made exactly so (`\"rules\": []` clears the rules), all in one transaction. A document with\n" \
                     "a field of the wrong type, an unknown key or no section changes nothing. Re-running the same\n" \
                     "document changes nothing. A running capture applies the result within 2 seconds and reports\n" \
                     "it as `applied_generation` (the `generation` this prints) in its status and --ready-file."
          project_options(p, proj, "update")
          p.on("--from=SOURCE", "The document: a file, or - for stdin (required)") { |v| from = v }
          p.on("--dry-run", "Print what would change and write nothing") { dry_run = true }
          format_flag(p, [:text, :json], "Output: text (default) | json — {changed, dry_run, added, removed, enabled, sandbox, bypass_hosts, generation, scope (not under --dry-run)}") { |f| format = f }
        end
        source = from
        abort "#{prefix}: --from FILE (or --from -) is required" unless source
        text =
          begin
            if source == "-"
              # `!STDIN.tty?`, the guard shape spec/cli/run/stdin_terminal_spec.cr sweeps for: a
              # terminal would wait for a document nobody is going to type.
              !STDIN.tty? ? STDIN.gets_to_end : abort("#{prefix}: --from - reads stdin, which is a terminal — pipe the document in or name a file")
            else
              File.read(source)
            end
          rescue ex : IO::Error | File::Error
            abort "#{prefix}: cannot read #{source}: #{ex.message}"
          end
        doc = parse_scope_doc(text)
        abort "#{prefix}: #{doc}" if doc.is_a?(String)

        project = resolve_read_project(proj.name, proj.db)
        with_store(project, read_only: dry_run) do |store|
          scope = Scope.load(store)
          if conflict = scope_sync_conflict(doc, scope)
            abort "#{prefix}: #{conflict} — the document was refused and nothing changed"
          end
          diff =
            if dry_run
              scope.sync_diff(doc.rules, doc.enabled, doc.sandbox, doc.bypass)
            else
              scope.sync(doc.rules, doc.enabled, doc.sandbox, doc.bypass) ||
                busy_abort(prefix, "scope NOT changed (project busy) — try again", store)
            end
          scope.reload unless dry_run
          if format == :json
            puts scope_sync_json(diff, scope, dry_run)
          else
            print_scope_sync(diff, dry_run, scope.generation)
          end
          warn_scope_blackhole(scope, prefix) unless dry_run
        end
      end

      # The bypass/exclude conflict (`Scope.bypass_conflict`) the scope would have after `doc`:
      # its sections where it has them, the current scope's where it leaves one out.
      private def self.scope_sync_conflict(doc : ScopeDoc, scope : Scope) : String?
        bypass = doc.bypass.try(&.map { |b| Scope.normalize_bypass(b) }) || scope.bypass_hosts
        rules = doc.rules || scope.rules.map { |r| {r.kind, r.match_type, r.pattern} }
        Scope.bypass_conflict(rules, bypass)
      end

      private def self.scope_sync_json(diff : Scope::SyncDiff, scope : Scope, dry_run : Bool) : String
        JSON.build do |j|
          j.object do
            j.field "changed", !diff.none?
            j.field "dry_run", dry_run
            j.field("added") { j.array { diff.add.each { |(k, t, pt)| j.object { j.field "kind", k; j.field "type", t; j.field "pattern", pt } } } }
            j.field("removed") { j.array { diff.remove.each { |r| scope_rule_json(j, r) } } }
            {"enabled" => diff.enabled, "sandbox" => diff.sandbox}.each do |key, move|
              j.field(key) { move ? j.object { j.field "from", move[0]; j.field "to", move[1] } : j.null }
            end
            j.field("bypass_hosts") { (b = diff.bypass) ? j.object { j.field "from", b[0]; j.field "to", b[1] } : j.null }
            # The generation the write produced (the current one under --dry-run or when nothing
            # changed): a host waits for a capture's `applied_generation` to reach it.
            j.field "generation", scope.generation
            j.field("scope") { scope_doc_json(j, scope) } unless dry_run
          end
        end
      end

      private def self.print_scope_sync(diff : Scope::SyncDiff, dry_run : Bool, generation : Int64) : Nil
        return puts "Scope unchanged: it already matches the document (generation #{generation})." if diff.none?
        diff.add.each { |(k, t, pt)| puts "+ #{CLI::Output.term_line(k).ljust(8)}  #{CLI::Output.term_line(t).ljust(6)}  #{CLI::Output.term_line(pt)}" }
        diff.remove.each { |r| puts "- ##{r.id}  #{CLI::Output.term_line(r.kind).ljust(8)}  #{CLI::Output.term_line(r.match_type).ljust(6)}  #{CLI::Output.term_line(r.pattern)}" }
        on_off = ->(b : Bool) { b ? "on" : "off" }
        diff.enabled.try { |(a, b)| puts "  scope filtering: #{on_off.call(a)} -> #{on_off.call(b)}" }
        diff.sandbox.try { |(a, b)| puts "  sandbox: #{on_off.call(a)} -> #{on_off.call(b)}" }
        diff.bypass.try { |(_, b)| puts "  bypass hosts: #{b.empty? ? "none" : CLI::Output.term_line(b.join(", "))}" }
        puts "Scope #{dry_run ? "would change" : "changed"}: #{diff.add.size} added, #{diff.remove.size} removed#{dry_run ? "" : " (generation #{generation})"}."
      end

      # One scope rule as JSON — the element of `scope list --format json`'s `rules`, and the
      # whole of `scope add --format json` (#1117): a script gets the same object whether it
      # reads the rule back or has just made it.
      private def self.scope_rule_json(j : JSON::Builder, r : Scope::Rule) : Nil
        j.object do
          j.field "id", r.id
          j.field "kind", r.kind
          j.field "type", r.match_type
          j.field "pattern", r.pattern
        end
      end

      # Edit a rule in place (the TUI scope list's `e`). Without this the only fix for a typo'd
      # pattern was delete + re-add, which changes the rule's id and briefly drops it from the
      # gate that decides what traffic may be probed.
      private def self.cmd_scope_update(args : Array(String)) : Nil
        proj = ProjectFlags.new
        kind : String? = nil
        match_type : String? = nil
        pattern : String? = nil
        format = :text

        positional = one_positional_list(args, "gori run project scope update", "<id>") do |p|
          p.banner = "Usage: gori run project scope update <id> [options]\n\n" \
                     "Change an existing scope rule. Every field keeps its current value unless\n" \
                     "you pass it, so you can edit just the pattern. An edit onto another rule's\n" \
                     "kind/type/pattern is refused, as `scope add` refuses a duplicate."
          project_options(p, proj, "update")
          p.on("-kKIND", "--kind=KIND", "Rule kind: include|exclude") { |v| kind = v }
          p.on("-tTYPE", "--type=TYPE", "Match type: host|string|regex") { |v| match_type = v }
          p.on("-pPATTERN", "--pattern=PATTERN", "Pattern to match") { |v| pattern = v }
          format_flag(p, [:text, :json], "Output: text (default) | json — the edited rule, as `scope --format json` lists it") { |f| format = f }
        end

        id_s = positional.first? || abort("gori run project scope update: <id> is required (see `gori run project scope list`)")
        id = id_value(id_s) || abort("gori run project scope update: invalid rule id #{id_s.inspect}")
        # Printing "updated" for a call that sets no field told a script its edit landed;
        # `issues update` and MCP `update_scope_rule` refuse it the same way.
        if kind.nil? && match_type.nil? && pattern.nil?
          abort "gori run project scope update: nothing to change — pass --kind, --type and/or --pattern"
        end
        # An ABSENT --pattern keeps the current one; a SUPPLIED blank one is a mistake, not a
        # no-op — keeping the old pattern reported success for an edit that never happened, on
        # the rule that gates outbound traffic. MCP's `update_scope_rule` refuses it the same way.
        if pattern.try(&.strip.empty?)
          abort "gori run project scope update: --pattern must not be blank (omit it to keep the current pattern)"
        end

        project = resolve_read_project(proj.name, proj.db)
        with_store(project) do |store|
          scope = Scope.load(store)
          existing = scope.rules.find { |r| r.id == id } ||
                     not_found_abort("gori run project scope update", "no scope rule with id #{id}", format, store)
          # `kind`/`match_type`/`pattern` are captured by the OptionParser blocks, so Crystal
          # keeps them nilable and `x || fallback` does not narrow — force a String each.
          new_kind = (kind || existing.kind).to_s
          new_type = (match_type || existing.match_type).to_s
          new_pattern = (pattern.try(&.strip).presence || existing.pattern).to_s
          abort "gori run project scope update: invalid kind '#{new_kind}' (must be include or exclude)" unless new_kind.in?(Scope::KINDS)
          abort "gori run project scope update: invalid type '#{new_type}' (must be host, string, or regex)" unless new_type.in?(Scope::TYPES)
          if err = Scope.validation_error(new_type, new_pattern)
            abort "gori run project scope update: #{err}"
          end
          # `scope_rules` carries UNIQUE(kind, match_type, pattern) (store/schema.cr), and
          # `Scope#update` collapses a collision and a rolled-back write into ONE false.
          # Without this pre-check the busy-store abort below reported a duplicate as "store
          # busy or unwritable" — sending the operator to hunt for a lock. `scope add` names
          # the duplicate the same way; this leaves whatever false survives it meaning the
          # store, exactly as MCP's `update_scope_rule` splits the same pair.
          if dup = scope.find_rule(new_kind, new_type, new_pattern, except: id)
            duplicate_abort("gori run project scope update", "rule ##{id} NOT updated — #{new_kind} #{new_type} #{new_pattern} " \
                                                             "already exists as another rule; the scope is unchanged", dup.id, format, store)
          end
          # Through `Scope#update`, like `scope add`/`scope delete` beside it. Going straight at
          # the store skipped `ConfigLog`, which is recorded at the MODEL (see its header, which
          # names the CLI as the surface that gets forgotten) — so `scope_update` was an event
          # NO surface but the TUI ever emitted, and narrowing the include rule that gates every
          # active send left the project's config feed with nothing to show for it.
          unless scope.update(id, new_kind, new_type, new_pattern)
            busy_abort("gori run project scope update", "rule NOT updated (store busy or unwritable); it is unchanged and still gates traffic")
          end
          if format == :json
            puts(JSON.build { |j| scope_rule_json(j, Scope::Rule.new(id, new_kind, new_type, new_pattern)) })
          else
            puts "Scope rule ##{id} updated: #{new_kind} #{new_type} #{CLI::Output.term_line(new_pattern)}"
          end
          # `Scope#update` reloads its own rule list, so this reads the edit rather than the
          # list as it stood one write ago.
          warn_scope_blackhole(scope, "gori run project scope update")
        end
      end

      private def self.cmd_scope_add(args : Array(String)) : Nil
        proj = ProjectFlags.new
        kind = "include"
        match_type = "host"
        pattern : String? = nil
        format = :text

        parse_no_positionals(args, "gori run project scope add",
          "pass the pattern as --pattern P, with --kind include|exclude and --type host|string|regex") do |p|
          p.banner = "Usage: gori run project scope add [options]\n\n" \
                     "A rule identical to an existing one (same kind, type and pattern) is refused, exit 1.\n" \
                     "Under --format json that refusal is {\"ok\":false, …, \"error_code\":\"INVALID_ARGUMENT\"}\n" \
                     "with the existing rule's id as \"existing_id\"."
          project_options(p, proj, "update")
          p.on("-kKIND", "--kind=KIND", "Rule kind: include|exclude (default: include)") { |v| kind = v }
          p.on("-tTYPE", "--type=TYPE", "Match type: host|string|regex (default: host)") { |v| match_type = v }
          p.on("-pPATTERN", "--pattern=PATTERN", "Pattern to match (required)") { |v| pattern = v }
          format_flag(p, [:text, :json], "Output: text (default) | json — the new rule, as `scope --format json` lists it") { |f| format = f }
        end

        # Stripped BEFORE the empty check, so `-p '  '` is the missing pattern it is rather than
        # a blank that `Scope#add` refuses later as "NOT added".
        pat = pattern.try(&.strip)
        abort "gori run project scope add: --pattern is required" if pat.nil? || pat.empty?
        abort "gori run project scope add: invalid kind '#{kind}' (must be include or exclude)" unless kind.in?(Scope::KINDS)
        abort "gori run project scope add: invalid type '#{match_type}' (must be host, string, or regex)" unless match_type.in?(Scope::TYPES)
        if err = Scope.validation_error(match_type, pat)
          abort "gori run project scope add: #{err}"
        end

        project = resolve_read_project(proj.name, proj.db)
        with_store(project) do |store|
          scope = Scope.load(store)
          # The duplicate is answered before the write, as MCP's `add_scope_rule` does: it is
          # deterministic, and `Scope#add`'s one `false` used to report it as a busy store.
          if dup = scope.find_rule(kind, match_type, pat)
            duplicate_abort("gori run project scope add",
              "rule NOT added — #{kind} #{match_type} #{pat} already exists; the scope is unchanged", dup.id, format, store)
          end
          scope.add(kind, match_type, pat) || busy_abort("gori run project scope add", "rule NOT added (store busy or unwritable); the scope is unchanged", store)
          # `Scope#add` reloads its own rule list, so the new rule — and the id every later
          # `scope update`/`delete` takes — is found by the triple it was added under (the
          # table is UNIQUE on it). It used to be printed nowhere, so a script adding a rule it
          # meant to remove later had no handle for it (#1117).
          added = scope.find_rule(kind, match_type, pat)
          if format == :json
            unless rule = added
              # Committed, then gone before the read — a peer deleted it in between. Refused like
              # every other create's read-back: an `"id": null` a script feeds to `scope delete`
              # fails there, far from the cause.
              not_found_abort("gori run project scope add", "the rule was added, but another gori removed it before it could be read back", store: store)
            end
            puts(JSON.build { |j| scope_rule_json(j, rule) })
          else
            puts added ? "Scope rule ##{added.id} added successfully (#{kind} #{match_type} #{CLI::Output.term_line(pat)})." : "Scope rule added successfully."
          end
          warn_excludes_only(scope, "gori run project scope add")
        end
      end

      # An excludes-only scope includes nothing, so the active-send gate judges EVERY target out
      # of scope (`Scope#matches_url?` is false without an include) — intended, and said nowhere
      # until the add that makes it (#1694). With the Sandbox on, `warn_scope_blackhole` says
      # the larger thing: captured traffic is blocked too.
      private def self.warn_excludes_only(scope : Scope, prefix : String) : Nil
        return unless scope.include_count == 0
        return warn_scope_blackhole(scope, prefix) if scope.sandbox?
        STDERR.puts "#{prefix}: warning — the scope has no include rules, so every target is out of scope " \
                    "and active sends are refused unless --allow-unscoped (add an include rule to scope them)"
      end

      # A scope WRITE that leaves Sandbox holding an empty allowlist turns the proxy into a
      # black hole — every captured request refused. `sandbox on` already warns on its own
      # edge (see cmd_sandbox), but the scope-rule paths never re-asked, so deleting the
      # last include printed a plain "deleted successfully" and the next capture died
      # silently. Same question, same wording, now on both edges.
      private def self.warn_scope_blackhole(scope : Scope, prefix : String) : Nil
        return unless scope.sandbox? && scope.include_count == 0
        STDERR.puts "#{prefix}: warning — the sandbox is ON and the scope now has no include " \
                    "rules, so ALL captured traffic is blocked until you add one " \
                    "(gori run project scope add ...)"
      end

      private def self.cmd_scope_delete(args : Array(String)) : Nil
        proj = ProjectFlags.new
        format = :text

        positional = parse_args(args, "gori run project scope delete") do |p|
          p.banner = "Usage: gori run project scope delete|rm <rule-id> [options]"
          yes_flag(p)
          project_options(p, proj, "update")
          format_flag(p, [:text, :json], delete_format_help) { |f| format = f }
        end

        id = take_id(positional, "gori run project scope delete", "<rule-id>", "rule id")

        project = resolve_read_project(proj.name, proj.db)
        with_store(project) do |store|
          scope = Scope.load(store)
          scope.rules.any? { |r| r.id == id } || not_found_abort("gori run project scope delete", "no scope rule with id #{id}", format, store)
          # `Scope#remove` now hands back `remove_scope_rule`'s committed flag (it is
          # `exec_task_ok`, so the answer always existed). Without this a busy/locked project
          # reported a security rule "deleted successfully" while it was still gating traffic —
          # the failure mode `scope enable/disable` and `sandbox on/off` already refuse to have.
          scope.remove(id) || busy_abort("gori run project scope delete", "rule ##{id} NOT deleted (project busy) — try again", store)
          puts format == :json ? deleted_json("id", id) : "Scope rule ##{id} deleted successfully."
          warn_scope_blackhole(scope, "gori run project scope delete")
        end
      end

      private def self.cmd_scope_set_enabled(enable : Bool, args : Array(String)) : Nil
        proj = ProjectFlags.new
        action = enable ? "enable" : "disable"
        format = :text

        parse_no_positionals(args, "gori run project scope #{action}",
          "this #{action}s the whole filter, not a rule id. Per-rule change: `gori run project scope update <id>`") do |p|
          p.banner = "Usage: gori run project scope #{action} [options]"
          project_options(p, proj, "update")
          format_flag(p, [:text, :json], %(Output: text (default) | json — {"enabled":…}, as `scope --format json` names it)) { |f| format = f }
        end

        project = resolve_read_project(proj.name, proj.db)
        with_store(project) do |store|
          scope = Scope.load(store)
          # enable/disable return false when the write didn't commit (store busy/locked/
          # closing, e.g. a live capture holds the writer): don't claim success then.
          ok = enable ? scope.enable : scope.disable
          ok || busy_abort("gori run project scope #{enable ? "enable" : "disable"}", "project is busy (write did not commit) — try again", store)
          if format == :json
            puts({enabled: scope.enabled?}.to_json)
          else
            puts enable ? "Scope filtering enabled." : "Scope filtering disabled."
          end
        end
      end

      # `gori run project sandbox` — get/set the HARD-CONTAINMENT sandbox gate (Scope's
      # blocking policy, distinct from the `s` display lens). Until now this could only be
      # toggled from the interactive TUI (Project NETWORK pane); this is the headless
      # bootstrap so a CI / authorized-testing run can enable containment without the UI.
      private def self.cmd_project_sandbox(args : Array(String)) : Nil
        sub = args.first?
        case sub
        when "on", "enable"
          cmd_sandbox_set(true, args[1..])
        when "off", "disable"
          cmd_sandbox_set(false, args[1..])
        when "status"
          cmd_sandbox_status(args[1..])
        when nil
          cmd_sandbox_status(args)
        else
          if (s = sub) && s.starts_with?('-')
            cmd_sandbox_status(args)
          else
            usage_abort "gori run project sandbox: unknown subcommand '#{sub}'\n" \
                        "Usage: gori run project sandbox [status options] | on|enable | off|disable"
          end
        end
      end

      private def self.cmd_sandbox_status(args : Array(String)) : Nil
        proj = ProjectFlags.new
        format = :text

        leftover = parse_args(args, "gori run project sandbox") do |p|
          p.banner = "Usage: gori run project sandbox [options]\n\n" \
                     "Show the hard-containment sandbox gate: when ON, the capture proxy forwards\n" \
                     "ONLY requests the scope allows and BLOCKS everything else (see\n" \
                     "'gori run project scope'). Or set it:\n" \
                     "  gori run project sandbox on|enable\n" \
                     "  gori run project sandbox off|disable"
          project_options(p, proj, "read")
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end
        # The one in this family where the silent no-op is a CONTAINMENT failure: `project
        # sandbox --project=X on` printed the status, left the gate OFF and exited 0, so a CI
        # bootstrap believed its traffic was contained when it was not.
        refuse_list_leftovers(leftover, "project sandbox", "on/enable, off/disable, status",
          read_verb: "status")

        project = resolve_read_project(proj.name, proj.db)
        with_store(project) do |store|
          scope = Scope.load(store)
          if format == :json
            puts(JSON.build do |j|
              j.object do
                j.field "sandbox", scope.sandbox?
              end
            end)
          else
            puts "Sandbox: #{scope.sandbox? ? "ENABLED" : "DISABLED"}"
          end
        end
      end

      private def self.cmd_sandbox_set(enable : Bool, args : Array(String)) : Nil
        proj = ProjectFlags.new
        action = enable ? "on" : "off"
        format = :text

        parse_no_positionals(args, "gori run project sandbox #{action}",
          "`sandbox #{action}` takes no positional arguments; the project is named with --project") do |p|
          p.banner = "Usage: gori run project sandbox #{action} [options]"
          project_options(p, proj, "update")
          format_flag(p, [:text, :json], %(Output: text (default) | json — {"sandbox":…}, as `sandbox --format json` names it)) { |f| format = f }
        end

        project = resolve_read_project(proj.name, proj.db)
        with_store(project) do |store|
          scope = Scope.load(store)
          # Enabling with NO include rule turns the proxy into a black hole (every captured
          # request blocked). The TUI danger-confirms this; a headless run can't prompt, so
          # it warns and proceeds (the whole point is to bootstrap containment for CI).
          if enable && scope.include_count == 0
            STDERR.puts "gori run project sandbox on: warning — the scope has no include rules, " \
                        "so the sandbox will BLOCK ALL captured traffic until you add one " \
                        "(gori run project scope add ...)"
          end
          # The setters return whether the write COMMITTED (mirrors scope enable/disable's
          # check). A busy/locked store must not report success: the in-memory flag flips
          # either way, and the next reload reverts it to the disk value.
          unless enable ? scope.enable_sandbox : scope.disable_sandbox
            busy_abort("gori run project sandbox #{action}", "project is busy (write did not commit) — try again", store)
          end
          if format == :json
            puts({sandbox: scope.sandbox?}.to_json)
          else
            puts enable ? "Sandbox enabled." : "Sandbox disabled."
          end
        end
      end

      private def self.cmd_project_env(args : Array(String)) : Nil
        sub = args.first?
        case sub
        when "set"
          cmd_env_set(args[1..])
        when "delete", "rm"
          cmd_env_delete(args[1..])
        when "list"
          cmd_env_list(args[1..])
        when nil
          cmd_env_list(args)
        else
          if (s = sub) && s.starts_with?('-')
            cmd_env_list(args)
          else
            usage_abort "gori run project env: unknown subcommand '#{sub}'\n" \
                        "Usage: gori run project env [list options] | set KEY=value | delete|rm KEY"
          end
        end
      end

      private def self.cmd_env_list(args : Array(String)) : Nil
        proj = ProjectFlags.new
        format = :text
        show_values = false

        leftover = parse_args(args, "gori run project env") do |p|
          p.banner = "Usage: gori run project env [options]\n\n" \
                     "List project env vars used for $ENV.KEY substitution in outbound requests\n" \
                     "($KEY under the legacy bare syntax — see `gori settings env-syntax`).\n" \
                     "Or run with a subcommand:\n" \
                     "  gori run project env set KEY=value\n" \
                     "  gori run project env set KEY value\n" \
                     "  gori run project env set KEY --value-stdin\n" \
                     "  gori run project env delete|rm KEY\n\n" \
                     "VALUES are [REDACTED] — an env var is usually a token, and this list is\n" \
                     "scrollback. --show-values prints them."
          project_options(p, proj, "read")
          p.on("--show-values", "Print the values instead of [REDACTED]") { show_values = true }
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end
        refuse_list_leftovers(leftover, "project env", "set, delete/rm, list")

        project = resolve_read_project(proj.name, proj.db)
        # Opened only for what `open_store` loads: the project's env vars.
        with_store(project, read_only: true) do
          vars = Settings.project_env_vars
          if format == :json
            puts(JSON.build do |j|
              j.array do
                vars.each do |(key, val)|
                  j.object do
                    j.field "key", key.scrub
                    j.field "value", show_values ? val.scrub : "[REDACTED]"
                  end
                end
              end
            end)
          elsif vars.empty?
            STDERR.puts "no project env vars configured"
          else
            # term_safe: a value can arrive in an imported project archive, so it is not
            # necessarily something this operator typed.
            vars.each { |(key, val)| puts "#{Output.term_safe(key)}=#{show_values ? Output.term_safe(val) : "[REDACTED]"}" }
          end
        end
      end

      private def self.cmd_env_set(args : Array(String)) : Nil
        proj = ProjectFlags.new
        value_stdin = false

        positional = parse_args(args, "gori run project env set") do |p|
          p.banner = "Usage: gori run project env set KEY=value [options]\n" \
                     "       gori run project env set KEY value [options]\n" \
                     "       gori run project env set KEY --value-stdin [options]"
          project_options(p, proj, "update")
          p.on("--value-stdin", "Read the value from stdin (a pipe or a redirect, never a terminal) instead of the argument vector, where it would sit in the process listing and the shell history. One trailing newline is dropped") { value_stdin = true }
        end

        abort "gori run project env set: missing KEY=value (or KEY value)" if positional.empty?
        if value_stdin
          # Argv-only, so ABOVE the stdin read: a bad call must not first block on the pipe.
          abort "gori run project env set: --value-stdin takes the KEY alone — the value comes from stdin" if positional.size > 1 || positional[0].includes?('=')
          abort "gori run project env set: #{env_set_refusal(positional)}" unless Env.valid_key?(positional[0])
          positional << read_stdin_secret(STDIN, "gori run project env set", "value", "--value-stdin")
        end
        parsed = env_set_pair(positional)
        abort "gori run project env set: #{env_set_refusal(positional)}" unless parsed
        key, val = parsed

        project = resolve_read_project(proj.name, proj.db)
        with_store(project) do |store|
          # `Env.set_project_var`, not a load-edit-`save_project`: this command owns ONE key,
          # and persisting the whole array from a copy read beforehand deletes every var a
          # concurrent writer (a running `gori mcp`, the TUI's ENV pane, a second shell) added
          # in between — while still printing "set". The read happens inside the write
          # transaction, so only this key changes.
          Env.set_project_var(store, key, val) || busy_abort("gori run project env set", "project is busy (write did not commit) — try again", store)
          puts env_set_confirmation(key)
        end
      end

      # Spelled through `Env.spell`, because the answer to "how do I use it now?" is
      # mode-dependent: `$ENV.KEY` on a namespaced install, `$KEY` on a bare one. Except the TOTP
      # secret, which no token expands (#1591, #1707): only `$GEN.TOTP` reads it.
      def self.env_set_confirmation(key : String) : String
        if key == Env::TOTP_SECRET_VAR
          return "Env var #{key} set — read by #{Env.spell("TOTP", Env::Namespace::Gen, Env::Syntax::Namespaced)} " \
                 "(never expands as #{Env.spell(key, Env::Namespace::Env)})."
        end
        "Env var #{key} set — reference it as #{Env.spell(key, Env::Namespace::Env)}."
      end

      # argv has already separated KEY and VALUE for the two-argument form. Keep that split
      # intact; a one-argument assignment uses its first `=` and validates the whole key.
      private def self.env_set_pair(positional : Array(String)) : {String, String}?
        return nil if positional.empty?
        if positional.size == 1
          assignment = positional[0]
          eq = assignment.index('=')
          return nil unless eq
          key = assignment[0...eq]
          value = assignment[eq + 1..]
        else
          key = positional[0]
          value = positional[1..].join(' ')
        end
        return nil unless Env.valid_key?(key) && value.valid_encoding?
        {key, value}
      end

      # Which of `env_set_pair`'s three refusals applies, so a valid key with no value (or a
      # value that is not UTF-8) is not reported as a bad KEY.
      def self.env_set_refusal(positional : Array(String)) : String
        key = positional.size == 1 ? positional[0].partition('=')[0] : positional[0]
        return "invalid KEY (use [A-Za-z_][A-Za-z0-9_]*)" unless Env.valid_key?(key)
        return "missing value for #{key} (KEY=value, KEY value, or KEY --value-stdin; KEY= sets it empty)" if positional.size == 1 && !positional[0].includes?('=')
        "the value for #{key} is not valid UTF-8"
      end

      private def self.cmd_env_delete(args : Array(String)) : Nil
        proj = ProjectFlags.new
        format = :text

        positional = parse_args(args, "gori run project env delete") do |p|
          p.banner = "Usage: gori run project env delete|rm KEY [options]"
          yes_flag(p)
          project_options(p, proj, "update")
          format_flag(p, [:text, :json], delete_format_help("key")) { |f| format = f }
        end

        abort "gori run project env delete: missing KEY" if positional.empty?
        abort "gori run project env delete: too many arguments (expected one KEY)" if positional.size > 1
        key = positional[0]
        abort "gori run project env delete: invalid KEY '#{key}'" unless Env.valid_key?(key)

        project = resolve_read_project(proj.name, proj.db)
        with_store(project) do |store|
          # "no such key" is decided against the table this process just loaded (open_store
          # hydrates it), because `Env.delete_project_var` folds that case into the same
          # `false` a busy store returns and the two need different exit messages. The write
          # is transactional, so removing this key cannot drop a peer's.
          if Settings.project_env_vars.none? { |(k, _)| k == key }
            not_found_abort("gori run project env delete", "no env var named '#{key}'", format, store)
          end
          Env.delete_project_var(store, key) || busy_abort("gori run project env delete", "project is busy (write did not commit) — try again", store)
          puts format == :json ? deleted_json("key", key) : "Env var #{key} deleted."
        end
      end

      private def self.cmd_project_host_override(args : Array(String)) : Nil
        sub = args.first?
        case sub
        when "add"
          cmd_host_override_add(args[1..])
        when "update"
          cmd_host_override_update(args[1..])
        when "delete", "rm"
          cmd_host_override_delete(args[1..])
        when "list"
          cmd_host_override_list(args[1..])
        when nil
          cmd_host_override_list(args)
        else
          if (s = sub) && s.starts_with?('-')
            cmd_host_override_list(args)
          else
            usage_abort "gori run project host-override: unknown subcommand '#{sub}'\n" \
                        "Usage: gori run project host-override [list options] | add | update | delete|rm"
          end
        end
      end

      private def self.cmd_host_override_list(args : Array(String)) : Nil
        proj = ProjectFlags.new
        format = :text

        leftover = parse_args(args, "gori run project host-override") do |p|
          p.banner = "Usage: gori run project host-override [options]\n\n" \
                     "List project host overrides (/etc/hosts-style: dial IP[:PORT] for hostname).\n" \
                     "Project overrides win over global Settings: Host overrides on collision.\n" \
                     "Or run with a subcommand:\n" \
                     "  gori run project host-override add --host=api.example.com --ip=10.0.0.1\n" \
                     "  gori run project host-override add 10.0.0.1 api.example.com\n" \
                     "  gori run project host-override update <id> --host=... --ip=...\n" \
                     "  gori run project host-override delete|rm <id>"
          project_options(p, proj, "read")
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end
        refuse_list_leftovers(leftover, "project host-override", "add, update, delete/rm, list")

        project = resolve_read_project(proj.name, proj.db)
        with_store(project, read_only: true) do |store|
          ov = HostOverrides.load(store)
          if format == :json
            puts(JSON.build { |j| j.array { ov.entries.each { |e| host_override_json(j, e.id, e.host, e.ip) } } })
          elsif ov.entries.empty?
            STDERR.puts "no host overrides configured"
          else
            ov.entries.each do |e|
              puts "##{e.id}  #{CLI::Output.term_line(e.ip).ljust(15)}  #{CLI::Output.term_line(e.host)}"
            end
          end
        end
      end

      # One host override as JSON — the element of `host-override --format json`, and the whole
      # of `host-override add --format json` (#1117).
      private def self.host_override_json(j : JSON::Builder, id : Int64, host : String, ip : String) : Nil
        j.object do
          j.field "id", id
          j.field "host", host
          j.field "ip", ip
        end
      end

      private def self.cmd_host_override_add(args : Array(String)) : Nil
        proj = ProjectFlags.new
        host : String? = nil
        ip : String? = nil
        format = :text

        positional = parse_args(args, "gori run project host-override add") do |p|
          p.banner = "Usage: gori run project host-override add --host=HOST --ip=IP [options]\n" \
                     "       gori run project host-override add IP HOST [options]\n\n" \
                     "Add a project host override (dial IP — or IP:PORT — for HOST; SNI/Host header unchanged)."
          project_options(p, proj, "update")
          p.on("--host=HOST", "Hostname to override (case-insensitive)") { |v| host = v }
          p.on("--ip=IP", "IPv4/IPv6 literal to dial, optionally IP:PORT or [v6]:PORT") { |v| ip = v }
          format_flag(p, [:text, :json], "Output: text (default) | json — the new override, as `host-override --format json` lists it") { |f| format = f }
        end

        # Flags win when both are given; otherwise accept /etc/hosts-style "IP HOST".
        pair =
          if (h_flag = host) && (i_flag = ip)
            {h_flag, i_flag}
          elsif host || ip
            # A lone --host/--ip is ambiguous next to positional args, which would otherwise
            # silently win and drop the flag — require the pair to be fully one form or the other.
            abort "gori run project host-override add: give BOTH --host and --ip, or the positional IP HOST form (not a mix)"
          else
            abort "gori run project host-override add: need --host and --ip, or positional IP HOST" if positional.empty?
            # Split as `HostOverrides.parse_line` does, but validate below so the refusal names
            # the half that is wrong instead of blaming the IP for a bad HOST.
            parts = Utf8.subject(positional.join(' ')).strip.split(/\s+/, 2)
            abort "gori run project host-override add: invalid entry (expected IP HOST)" if parts.size < 2
            {parts[1].strip, parts[0]}
          end
        h, i = pair
        if err = HostOverrides.validation_error(h, i)
          abort "gori run project host-override add: #{err}#{override_order_hint(h, i, flag: host)}"
        end

        project = resolve_read_project(proj.name, proj.db)
        with_store(project) do |store|
          ov = HostOverrides.load(store)
          abort_if_override_taken(store, ov, h, "gori run project host-override add", format)
          ov.add(h, i) || busy_abort("gori run project host-override add", "override NOT added (store busy or unwritable); nothing was created", store)
          # `OverrideHost.key` is the form `add` stored, so this is the lookup that finds it.
          # `downcase` alone missed a fully-qualified `--host=api.test.` and dropped this to
          # the id-less fallback below — the id being the operator's only handle for a later
          # `update`/`delete`, and the echoed name one the table does not contain.
          key = OverrideHost.key(h)
          e = ov.entries.find { |x| x.host == key }
          if format == :json
            e || not_found_abort("gori run project host-override add", "the override was added, but it was gone before it could be read back", store: store)
            puts(JSON.build { |j| host_override_json(j, e.id, e.host, e.ip) })
          elsif e
            puts "Host override ##{e.id} added: #{e.ip} → #{e.host}"
          else
            puts "Host override added: #{i} → #{key}"
          end
        end
      end

      # The positional pair, given the other way round, is a valid override: say the order.
      def self.override_order_hint(host : String, ip : String, flag : String?) : String?
        " — the order is IP HOST: `add #{host} #{ip}`" if flag.nil? && HostOverrides.valid?(ip, host)
      end

      # The duplicate is answered before the write, as MCP's `add_host_override` and
      # `update_host_override` do: it is deterministic, and the one `false` of
      # `HostOverrides#add`/`#update` used to report it as a busy store (#1693).
      private def self.abort_if_override_taken(store : Store, ov : HostOverrides, host : String, prefix : String,
                                               format : Symbol, except : Int64? = nil) : Nil
        return unless dup = ov.entry_for(host, except: except)
        duplicate_abort(prefix, "a host override for '#{dup.host}' already exists (##{dup.id}); nothing was changed", dup.id, format, store)
      end

      private def self.cmd_host_override_update(args : Array(String)) : Nil
        proj = ProjectFlags.new
        host : String? = nil
        ip : String? = nil
        format = :text

        positional = parse_args(args, "gori run project host-override update") do |p|
          p.banner = "Usage: gori run project host-override update <id> --host=HOST --ip=IP [options]"
          project_options(p, proj, "update")
          p.on("--host=HOST", "New hostname (case-insensitive)") { |v| host = v }
          p.on("--ip=IP", "New IPv4/IPv6 literal to dial, optionally IP:PORT or [v6]:PORT") { |v| ip = v }
          format_flag(p, [:text, :json], "Output: text (default) | json — the edited override, as `host-override --format json` lists it") { |f| format = f }
        end

        id = take_id(positional, "gori run project host-override update", "<id>", "id")
        h = host
        i = ip
        abort "gori run project host-override update: --host and --ip are both required" unless h && i
        if err = HostOverrides.validation_error(h, i)
          abort "gori run project host-override update: #{err}"
        end

        project = resolve_read_project(proj.name, proj.db)
        with_store(project) do |store|
          ov = HostOverrides.load(store)
          ov.entries.any? { |e| e.id == id } || not_found_abort("gori run project host-override update", "no override with id #{id}", format, store)
          abort_if_override_taken(store, ov, h, "gori run project host-override update", format, except: id)
          ov.update(id, h, i) || busy_abort("gori run project host-override update", "NOT updated (store busy or unwritable); it is unchanged", store)
          # The stored form, not the typed one.
          if format == :json
            puts(JSON.build { |j| host_override_json(j, id, OverrideHost.key(h), i.strip) })
          else
            puts "Host override ##{id} updated: #{i} → #{OverrideHost.key(h)}"
          end
        end
      end

      private def self.cmd_host_override_delete(args : Array(String)) : Nil
        proj = ProjectFlags.new
        format = :text

        positional = parse_args(args, "gori run project host-override delete") do |p|
          p.banner = "Usage: gori run project host-override delete|rm <id> [options]"
          yes_flag(p)
          project_options(p, proj, "update")
          format_flag(p, [:text, :json], delete_format_help) { |f| format = f }
        end

        id = take_id(positional, "gori run project host-override delete", "<id>", "id")

        project = resolve_read_project(proj.name, proj.db)
        with_store(project) do |store|
          ov = HostOverrides.load(store)
          ov.entries.any? { |e| e.id == id } || not_found_abort("gori run project host-override delete", "no override with id #{id}", format, store)
          ov.remove(id) || busy_abort("gori run project host-override delete", "project is busy (write did not commit) — try again", store)
          puts format == :json ? deleted_json("id", id) : "Host override ##{id} deleted."
        end
      end
    end
  end
end
