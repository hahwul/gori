# `gori run views` — manage History views (list, add, rm, rename, set, scope).
#
# A view is a named QL query the History list ANDs over its filter bar, the way the `s` scope
# lens does; `gori run history --view NAME` is the headless half. Like colour rules they live in
# TWO stores — settings.json (`--scope global`, every project) and this project's `saved_views`
# table (`--scope project`, the default) — and `SavedViews.merged` folds them together.
#
# A view is addressed by NAME here, not by id: it is what `--view` takes, what MCP takes and
# what the picker shows, so an id would be a fourth spelling of one thing. Names are unique
# WITHIN a scope, which is why every mutator also takes `--scope`.
module Gori
  module CLI
    module Run
      @[Subcommand("views", help: [
        {"views", "Manage History views — named QL filters (list, add, rm, rename, set, scope)"},
      ])]
      private def self.cmd_views(args : Array(String)) : Nil
        case sub = args.first?
        when "add"          then cmd_views_add(args[1..])
        when "rm", "delete" then cmd_views_rm(args[1..])
        when "rename"       then cmd_views_rename(args[1..])
        when "set"          then cmd_views_set(args[1..])
        when "scope"        then cmd_views_scope(args[1..])
        when "list"         then cmd_views_list(args[1..])
        when nil            then cmd_views_list(args)
        else
          if verb_token?(sub)
            usage_abort "gori run views: unknown subcommand '#{sub}'\n" \
                        "Usage: gori run views [list options] | add <name> --query=QL | rm <name>\n" \
                        "       gori run views rename <name> --to=NAME | set <name> --query=QL\n" \
                        "       gori run views scope <name> --to=project|global"
          else
            cmd_views_list(args)
          end
        end
      end

      # `--scope` on every subcommand: WHICH store the name lives in. Aborts rather than
      # clamping, for the reason `parse_rule_scope` states — silently reading "globl" as
      # "project" would report success for an edit the operator meant to make everywhere.
      # The listing's `--scope`, where `builtin` IS a legal answer. Refuses like its mutator
      # twin below rather than clamping: `--scope globl` printing "No views match." reads as
      # "you have no global views", which is the silent-wrong-answer this whole surface argues
      # against.
      private def self.parse_view_list_scope(s : String) : String
        case s.downcase
        when "project", "global", "builtin" then s.downcase
        else                                     abort "gori run views: invalid --scope '#{s}' (builtin|project|global)"
        end
      end

      private def self.parse_view_scope(s : String) : String
        case s.downcase
        when "project" then "project"
        when "global"  then "global"
        else                abort "gori run views: invalid scope '#{s}' (project|global)"
        end
      end

      private def self.cmd_views_list(args : Array(String)) : Nil
        proj = ProjectFlags.new
        scope : String? = nil
        format = :text
        leftover = parse_args(args, "gori run views") do |p|
          p.banner = "Usage: gori run views [list] [options]\n\n" \
                     "History views: named QL queries the list narrows to, ANDed over the filter\n" \
                     "bar rather than replacing it. Built-ins come first, then the global library,\n" \
                     "then this project's own. `gori run history --view NAME` applies one.\n\n" \
                     "Or run with a subcommand: add, rm/delete, rename, set, scope (each takes -h)"
          project_options(p, proj, "read")
          p.on("--scope=SCOPE", "Show only builtin | project | global views") { |v| scope = parse_view_list_scope(v) }
          format_flag(p, [:text, :json], "text (default) | json") { |f| format = f }
        end
        refuse_list_leftovers(leftover, "views", "add, rm/delete, rename, set, scope")

        project = resolve_read_project(proj.name, proj.db)
        with_store(project, read_only: true) do |store|
          views, active = SavedViews.listing(store, scope)
          if format == :json
            puts views_json(views, active)
          elsif views.empty?
            puts "No views match."
          else
            each_view_row(views, active) { |row| puts row }
          end
        end
      end

      # `G`/`P`/`·` then `●` for the project's active view — the same two facts the TUI picker
      # answers at a glance, and the same G/P spelling `gori run colormarker` prints.
      #
      # Public (like `colormarker_rule_row`) because the commands themselves end in
      # `abort`/`exit` and cannot be driven from a spec: the printed shape is what an operator
      # reads, so it is what a spec can pin.
      def self.view_row(view : SavedViews::View, active : SavedViews::View?, w : Int32) : String
        format_view_row(view, active, CLI::Output.pad(CLI::Output.term_line(view.name), w))
      end

      private def self.format_view_row(view : SavedViews::View, active : SavedViews::View?,
                                       name : String, gap : String = "  ") : String
        mark = view.marked_active?(active) ? "●" : " "
        query = view.narrowing? ? view.query : "(everything — no source term)"
        "#{mark} #{view.badge} #{name}#{gap}#{CLI::Output.term_line(query)}"
      end

      # The name column's width for one listing, in TERMINAL CELLS — the measure `view_row`
      # pads against, and `colormarker_color_width`'s twin. A view name is operator text, so a
      # CJK one (`한글 호스트` is 6 characters and 11 cells) makes a codepoint count under-measure
      # the column and step the query beside it out of line on that row alone. Never below 4,
      # so a library of short names keeps the shape it has always had.
      def self.view_name_width(views : Array(SavedViews::View)) : Int32
        measure_view_names(views) { }
      end

      private def self.measure_view_names(views, & : Int32, String, Int32 ->) : Int32
        width = 4
        views.each_with_index do |view, i|
          name = CLI::Output.term_line(view.name)
          cells = CLI::Output.cell_width(name)
          width = cells if cells > width
          yield i, name, cells
        end
        width
      end

      # Include the two spaces before the query. Reuse common gaps
      # without allocating a padded copy of each display name.
      private VIEW_GAPS = Array.new(33) { |i| " " * (i + 2) }

      # Reuse the escaped label and its cell width from the alignment pass.
      def self.each_view_row(views : Array(SavedViews::View), active : SavedViews::View?, & : String ->) : Nil
        # Plain names already carry their exact width in bytes. Save the
        # measured result only if escaping, trimming or cell width differs.
        labels = nil.as(Array(Tuple(String, Int32)?)?)
        width = measure_view_names(views) do |i, name, cells|
          next if name.same?(views[i].name) && cells == name.bytesize
          labels ||= Array(Tuple(String, Int32)?).new(views.size, nil)
          labels[i] = {name, cells}
        end
        views.each_with_index do |view, i|
          name, cells = labels.try(&.[i]) || {view.name, view.name.bytesize}
          padding = width - cells
          gap = VIEW_GAPS[padding]? || " " * (padding + 2)
          yield format_view_row(view, active, name, gap)
        end
      end

      # As in list_views, use the builder for any string that needs escaping.
      def self.views_json(views : Array(SavedViews::View), active : SavedViews::View?) : String
        size = 32_i64
        views.each do |view|
          unless view.plain_json_fields?(with_key: true)
            return SavedViews.list_json(views) { |j| j.array { views.each { |v| view_json(j, v, active) } } }
          end
          size += view.name.bytesize.to_i64 + view.query.bytesize + view.id.bytesize + view.scope.bytesize + 68
        end
        String.build(size.clamp(32, 16 * 1024 * 1024).to_i) do |io|
          io << '['
          views.each_with_index do |view, index|
            io << ',' unless index.zero?
            io << '{'
            view.write_plain_json_fields(io, with_key: true)
            io << %(,"active":) << view.marked_active?(active) << '}'
          end
          io << ']'
        end
      end

      # Public for the same reason as the row above.
      def self.view_json(j : JSON::Builder, view : SavedViews::View, active : SavedViews::View?) : Nil
        j.object do
          j.field "name", view.name
          j.field "query", view.query
          j.field "scope", view.scope
          j.field "key", view.key
          j.field "active", view.marked_active?(active)
        end
      end

      private def self.cmd_views_add(args : Array(String)) : Nil
        proj = ProjectFlags.new
        query : String? = nil
        scope = "project"
        format = :text
        name = views_one_positional(args, "add", "<name>") do |p|
          p.banner = "Usage: gori run views add <name> --query=QL [options]\n\n" \
                     "--query is a History QL query — the same language the filter bar and\n" \
                     "`gori run history -q` take. It is validated here rather than at apply time:\n" \
                     "a query whose every term drops would narrow NOTHING while a `v:` chip on the\n" \
                     "filter row claims it does."
          project_options(p, proj, "update")
          p.on("-qQL", "--query=QL", "The view's query (required)") { |v| query = once(query, v, "-q/--query") }
          p.on("--scope=SCOPE", "project (default) | global — a global view appears in EVERY project") { |v| scope = parse_view_scope(v) }
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end
        abort "gori run views add: --query is required" if (q = query).nil?
        views_refuse_bad_name(name, "add")
        views_refuse_bad_query(q, "add")

        with_views_store(proj.name, proj.db) do |store|
          if SavedViews.name_taken?(store, name, scope)
            abort "gori run views add: a #{scope} view named '#{name}' already exists — use `set` to change its query"
          end
          unless created = SavedViews.add(store, name, q, scope)
            busy_abort("gori run views add", "failed to persist the view (#{views_write_hint(scope)})")
          end
          puts view_added_output(store, created, format)
        end
      end

      # What `views add` prints once the write committed. `--format json` (#1117) is the view's
      # `gori run views --format json` object, through the same `view_json`. It has no `id`,
      # because the listing has none: a view is addressed by name, and `key` is its unique
      # spelling across the three scopes (see the header). `SavedViews.add` answers with the
      # row it wrote, so there is nothing to read back — only `active`, which the listing
      # computes from the project's stored choice.
      private def self.view_added_output(store : Store, created : SavedViews::View, format : Symbol) : String
        if format == :json
          JSON.build { |j| view_json(j, created, SavedViews.active(store)) }
        elsif created.global?
          "Global view '#{CLI::Output.term_line(created.name)}' added — it appears in every project."
        else
          "View '#{CLI::Output.term_line(created.name)}' added."
        end
      end

      private def self.cmd_views_rm(args : Array(String)) : Nil
        proj = ProjectFlags.new
        scope = "project"
        format = :text
        name = views_one_positional(args, "rm", "<name>") do |p|
          p.banner = "Usage: gori run views rm <name> [--scope=project|global]"
          yes_flag(p)
          project_options(p, proj, "update")
          p.on("--scope=SCOPE", "Which <name>: project (default) | global") { |v| scope = parse_view_scope(v) }
          format_flag(p, [:text, :json], delete_format_help("name")) { |f| format = f }
        end

        with_views_store(proj.name, proj.db) do |store|
          view = views_find_or_abort(store, name, scope, "rm", format)
          # A project pointing at this view keeps a `history_view` key naming it. THIS project's
          # is kept off it (see `SavedViews.delete`). Only a GLOBAL view can be named from another
          # project, and that pointer stays inert: global ids come from a monotonic counter and
          # are never reused — the same reasoning `colormarker rm` records. A project view's id
          # is a rowid and is not.
          case SavedViews.delete(store, view)
          in SavedViews::DeleteOutcome::NotDeleted
            busy_abort("gori run views rm", "failed to reset the project's active view, so nothing was deleted " \
                                            "(#{views_write_hint("project")})")
          in SavedViews::DeleteOutcome::RemoveRefused
            busy_abort("gori run views rm", "failed to delete the view (#{views_write_hint(scope)}); " \
                                            "if it was the project's active view, that is All now")
          in SavedViews::DeleteOutcome::PointerLeft
            STDERR.puts "gori run views rm: warning: another gori made '#{CLI::Output.term_line(view.name)}' the project's active view " \
                        "meanwhile and that pointer could not be reset (#{views_write_hint("project")}); it names " \
                        "the deleted id, which the next project view created can take"
          in SavedViews::DeleteOutcome::Deleted
          end
          if format == :json
            puts deleted_json("name", view.name)
          else
            puts scope == "global" ? "Global view '#{CLI::Output.term_line(view.name)}' deleted — from every project." : "View '#{CLI::Output.term_line(view.name)}' deleted."
          end
        end
      end

      private def self.cmd_views_rename(args : Array(String)) : Nil
        proj = ProjectFlags.new
        scope = "project"
        to : String? = nil
        name = views_one_positional(args, "rename", "<name>") do |p|
          p.banner = "Usage: gori run views rename <name> --to=NAME [--scope=project|global]"
          project_options(p, proj, "update")
          p.on("--to=NAME", "The new name (required)") { |v| to = v }
          p.on("--scope=SCOPE", "Which <name>: project (default) | global") { |v| scope = parse_view_scope(v) }
        end
        abort "gori run views rename: --to is required" if (dest = to).nil?
        views_refuse_bad_name(dest, "rename")

        with_views_store(proj.name, proj.db) do |store|
          view = views_find_or_abort(store, name, scope, "rename")
          if SavedViews.name_taken?(store, dest, scope, except: view)
            abort "gori run views rename: a #{scope} view named '#{dest}' already exists"
          end
          unless SavedViews.update(store, view, dest, view.query)
            busy_abort("gori run views rename", "failed to rename the view (#{views_write_hint(scope)})")
          end
          puts "View '#{CLI::Output.term_line(view.name)}' renamed to '#{dest.strip}'."
        end
      end

      private def self.cmd_views_set(args : Array(String)) : Nil
        proj = ProjectFlags.new
        scope = "project"
        query : String? = nil
        name = views_one_positional(args, "set", "<name>") do |p|
          p.banner = "Usage: gori run views set <name> --query=QL [--scope=project|global]\n\n" \
                     "Replace a view's query, keeping its name."
          project_options(p, proj, "update")
          p.on("-qQL", "--query=QL", "The view's new query (required)") { |v| query = once(query, v, "-q/--query") }
          p.on("--scope=SCOPE", "Which <name>: project (default) | global") { |v| scope = parse_view_scope(v) }
        end
        abort "gori run views set: --query is required" if (q = query).nil?
        views_refuse_bad_query(q, "set")

        with_views_store(proj.name, proj.db) do |store|
          view = views_find_or_abort(store, name, scope, "set")
          unless SavedViews.update(store, view, view.name, q)
            busy_abort("gori run views set", "failed to update the view (#{views_write_hint(scope)})")
          end
          puts "View '#{CLI::Output.term_line(view.name)}' now matches #{CLI::Output.term_line(q)}."
        end
      end

      # Re-home a view between the two stores. The TUI reaches the same operation by saving an
      # existing name into the other scope; here it is its own verb because a CLI has no filter
      # bar to save FROM.
      private def self.cmd_views_scope(args : Array(String)) : Nil
        proj = ProjectFlags.new
        from = "project"
        to : String? = nil
        name = views_one_positional(args, "scope", "<name>") do |p|
          p.banner = "Usage: gori run views scope <name> --to=project|global [--scope=project|global]\n\n" \
                     "Move a view to the other store. A `src:` view belongs in every project; a\n" \
                     "`host:api.acme.test` one belongs in this engagement."
          project_options(p, proj, "update")
          p.on("--to=SCOPE", "Destination: project | global (required)") { |v| to = parse_view_scope(v) }
          p.on("--scope=SCOPE", "Which <name>: project (default) | global") { |v| from = parse_view_scope(v) }
        end
        abort "gori run views scope: --to is required (project|global)" if (dest = to).nil?

        with_views_store(proj.name, proj.db) do |store|
          view = views_find_or_abort(store, name, from, "scope")
          abort "gori run views scope: '#{CLI::Output.term_line(view.name)}' is already #{dest}" if view.scope == dest
          if SavedViews.name_taken?(store, view.name, dest)
            abort "gori run views scope: a #{dest} view named '#{CLI::Output.term_line(view.name)}' already exists"
          end
          unless moved = SavedViews.set_scope(store, view, dest)
            busy_abort("gori run views scope", "failed to move the view (#{views_write_hint(dest)}); it was left where it was")
          end
          # The move minted a new id in the destination store, so a `history_view` key naming
          # the OLD one is now dangling. Re-point it rather than leaving the project to fall
          # back to All on the next open.
          # The move itself committed, so a refused re-point is a warning with a success exit,
          # never a failure: a retry would find the view already moved (MCP answers the same way).
          unless SavedViews.repoint_active_if(store, view, moved)
            STDERR.puts "gori run views scope: warning: the project's active view was not re-pointed to " \
                        "'#{CLI::Output.term_line(moved.name)}' (#{views_write_hint("project")}) and still names its old id, which the " \
                        "next project view created can take"
          end
          puts "View '#{CLI::Output.term_line(moved.name)}' moved to #{dest}."
        end
      end

      # --- shared helpers ---------------------------------------------------------------

      # Exactly one positional, which is the view's name. Parsed through `parse_args`, so a bare
      # word after `--` is counted rather than vanishing.
      private def self.views_one_positional(args : Array(String), sub : String, what : String,
                                            & : OptionParser ->) : String
        positional = parse_args(args, "gori run views #{sub}") { |p| yield p }
        abort "gori run views #{sub}: missing #{what}" if positional.empty?
        abort "gori run views #{sub}: too many arguments (expected one #{what})" if positional.size > 1
        positional[0]
      end

      # The engine owns what is legal, so the CLI, the TUI and MCP cannot disagree.
      private def self.views_refuse_bad_name(name : String, sub : String) : Nil
        (reason = SavedViews.unusable_name_reason(name)) && abort("gori run views #{sub}: #{reason}")
      end

      private def self.views_refuse_bad_query(query : String, sub : String) : Nil
        (reason = SavedViews.unusable_query_reason(query)) && abort("gori run views #{sub}: #{reason}")
      end

      private def self.views_write_hint(scope : String) : String
        scope == "global" ? "settings not writable" : "project is busy — try again"
      end

      # A global view needs no project at all — it lives in settings.json — but a project is
      # resolved for every subcommand anyway, so `--project` means the same thing throughout and
      # `merged`/`name_taken?` can see both halves.
      private def self.with_views_store(project_name : String?, db_path : String?, &) : Nil
        with_store(resolve_read_project(project_name, db_path)) { |store| yield store }
      end

      # Resolve BY SCOPE, not through `resolve_by_name` — that one is for `--view`, where the
      # operator names a view and gori picks the most specific. A mutator must touch the one the
      # operator said, so the two stores stay independently addressable.
      private def self.views_find_or_abort(store : Store, name : String, scope : String,
                                           sub : String, format : Symbol = :text) : SavedViews::View
        found = SavedViews.resolve_for_edit(store, name, scope)
        return found if found.is_a?(SavedViews::View)
        if found == :builtin
          abort "gori run views #{sub}: '#{name}' is a built-in view — it can't be edited or deleted"
        end
        if found == :other_scope
          not_found_abort("gori run views #{sub}", "no #{scope} view named '#{name}' (it exists in another scope — pass --scope)", format)
        end
        not_found_abort("gori run views #{sub}", "no view named '#{name}'", format)
      end
    end
  end
end
