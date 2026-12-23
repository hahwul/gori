# `gori run colormarker` — manage History row-colour rules (list, add, rm, enable/disable,
# move, preview). Display only: a colour rule never modifies traffic.
module Gori
  module CLI
    module Run
      @[Subcommand("colormarker", help: [
        {"colormarker", "Manage History row-colour rules (list, add, update, rm, enable/disable, move, preview)"},
      ])]
      private def self.cmd_colormarker(args : Array(String)) : Nil
        case sub = args.first?
        when "add"             then cmd_colormarker_add(args[1..])
        when "update", "edit"  then cmd_colormarker_update(args[1..])
        when "rm", "delete"    then cmd_colormarker_rm(args[1..])
        when "enable"          then cmd_colormarker_set_enabled(true, args[1..])
        when "disable"         then cmd_colormarker_set_enabled(false, args[1..])
        when "move"            then cmd_colormarker_move(args[1..])
        when "preview"         then cmd_colormarker_preview(args[1..])
        when "color", "colors" then cmd_colormarker_color(args[1..])
        when "list"            then cmd_colormarker_list(args[1..])
        when nil               then cmd_colormarker_list(args)
        else
          sub.try(&.starts_with?('-')) ? cmd_colormarker_list(args) : colormarker_usage_error(sub)
        end
      end

      # The refusal for a word that is neither a subcommand nor an option — a typo'd verb must
      # not fall through to `list`, which would report success for a command nobody ran.
      private def self.colormarker_usage_error(sub : String?) : NoReturn
        usage_abort "gori run colormarker: unknown subcommand '#{sub}'\n" \
                    "Usage: gori run colormarker [list options] | add | update|edit <id> | rm|delete <id> | enable <id> | disable <id>\n" \
                    "       gori run colormarker move <id> --up|--down | preview --when=FILTER\n" \
                    "       gori run colormarker color list | add --name=NAME --hex=#rrggbb | update <name> | rm <name>"
      end

      # `gori run colormarker color …` — the GLOBAL custom-colour palette (settings.json), the
      # colours the picker offers in every project on top of the six built-ins. Display-time
      # only, like the rules: a colour paints a row that is already captured.
      private def self.cmd_colormarker_color(args : Array(String)) : Nil
        case sub = args.first?
        when "add"            then cmd_colormarker_color_add(args[1..])
        when "update", "edit" then cmd_colormarker_color_update(args[1..])
        when "rm", "delete"   then cmd_colormarker_color_rm(args[1..])
        when "list", nil      then cmd_colormarker_color_list(sub.nil? ? args : args[1..])
        else
          if (s = sub) && s.starts_with?('-')
            cmd_colormarker_color_list(args)
          else
            abort "gori run colormarker color: unknown subcommand '#{sub}' (list | add | update | rm)"
          end
        end
      end

      private def self.cmd_colormarker_color_list(args : Array(String)) : Nil
        format = :text
        leftover = parse_args(args, "gori run colormarker color list") do |p|
          p.banner = "Usage: gori run colormarker color list [--format=text|json]\n\n" \
                     "The GLOBAL custom colours, offered in every project's picker alongside the\n" \
                     "six built-ins. A built-in tracks the active theme; a custom is an absolute hex.\n\n" \
                     "Or run with a subcommand (each takes -h):\n" \
                     "  gori run colormarker color add --name=NAME --hex=#rrggbb\n" \
                     "  gori run colormarker color update|edit <name> [--name=NEW] [--hex=#rrggbb]\n" \
                     "  gori run colormarker color rm|delete <name>"
          format_flag(p, [:text, :json], "text (default) | json") { |f| format = f }
        end
        refuse_list_leftovers(leftover, "colormarker color", "add, update/edit, rm/delete, list")
        colors = Settings.colormarker_colors
        if format == :json
          puts(JSON.build do |j|
            j.array { colors.each { |c| j.object { j.field "name", c.name; j.field "hex", c.hex } } }
          end)
        elsif colors.empty?
          puts "No custom colours configured."
        else
          colors.each { |c| puts "#{CLI::Output.pad(c.name, 16)} #{c.hex}" }
        end
      end

      private def self.cmd_colormarker_color_add(args : Array(String)) : Nil
        name = ""
        hex = ""
        parse_no_positionals(args, "gori run colormarker color add",
          "pass the colour as --name NAME and --hex #rrggbb") do |p|
          p.banner = "Usage: gori run colormarker color add --name=NAME --hex=#rrggbb\n\n" \
                     "Defines a global custom colour. The name is what a rule's --color references\n" \
                     "and what the picker shows; it must not be blank or one of the built-in words."
          p.on("--name=NAME", "The colour's name (the picker label + a rule's --color)") { |v| name = v }
          p.on("--hex=HEX", "The colour, as #rrggbb (or #rgb)") { |v| hex = v }
        end
        abort "gori run colormarker color add: --name is required" if name.strip.empty?
        abort "gori run colormarker color add: --hex is required" if hex.strip.empty?
        if err = Settings.add_colormarker_color(name, hex)
          abort "gori run colormarker color add: #{err}"
        end
        puts "Custom colour “#{name.strip.downcase}” added — it is offered in every project's picker."
      end

      # Edit a custom colour in place, keyed by its CURRENT name. Present here (and on MCP)
      # because `Settings.update_colormarker_color` existed with exactly one caller — the TUI's
      # colour editor — so a headless operator could add and delete a colour but never recolour
      # one, and had to delete + re-add instead. That is not the same action: a delete leaves
      # every rule naming the colour dangling on a fallback hue until the re-add lands, in this
      # project and in every other one.
      #
      # Both fields are optional and default to the colour's current value, so `--hex` alone is
      # a recolour and `--name` alone is a rename. A rename deliberately does NOT rewrite the
      # rules that name the old colour — same as a delete, and for the same reason: this surface
      # cannot reach every project's DB.
      private def self.cmd_colormarker_color_update(args : Array(String)) : Nil
        new_name : String? = nil
        hex : String? = nil
        positional = parse_args(args, "gori run colormarker color update") do |p|
          p.banner = "Usage: gori run colormarker color update <name> [--name=NEW] [--hex=#rrggbb]\n\n" \
                     "Edits a global custom colour in place. Rules that name it follow the change;\n" \
                     "a RENAME leaves them naming the old colour, which then falls back to a visible\n" \
                     "default (the same trade a delete makes)."
          p.on("--name=NAME", "Rename the colour (default: unchanged)") { |v| new_name = v }
          p.on("--hex=HEX", "Recolour it, as #rrggbb (or #rgb) (default: unchanged)") { |v| hex = v }
        end
        abort "gori run colormarker color update: missing <name>" if positional.empty?
        abort "gori run colormarker color update: too many arguments (expected one <name>)" if positional.size > 1
        old = positional[0].strip.downcase
        current = Settings.colormarker_colors.find { |c| c.name == old }
        not_found_abort("gori run colormarker color update", "no custom colour named '#{old}'") unless current
        # Copied out of the OptionParser closure before use: Crystal will not narrow a variable
        # a block assigns to, so `new_name || …` would stay `String?` at the call below.
        want_name = new_name
        want_hex = hex
        if want_name.nil? && want_hex.nil?
          abort "gori run colormarker color update: pass --name and/or --hex — there is nothing else to change"
        end
        final_name = want_name || current.name
        if err = Settings.update_colormarker_color(old, final_name, want_hex || current.hex)
          abort "gori run colormarker color update: #{err}"
        end
        after = Settings.colormarker_colors.find { |c| c.name == final_name.strip.downcase }
        puts "Custom colour “#{after.try(&.name) || old}” updated (#{after.try(&.hex) || current.hex})."
        warn_dangling_color_rules(old) if after && after.name != old
      end

      # A rename or delete leaves every rule naming the colour on a fallback hue — deliberately
      # (see `Settings.update_colormarker_color`), but the operator should know which ones. The
      # global rules are named; project rules live in each project's DB, beyond this command.
      def self.dangling_color_rules_warning(name : String) : String?
        ids = Settings.colormarker_rules.select { |r| r.color.downcase == name }.map { |r| "G##{r.id}" }
        return nil if ids.empty?
        "warning: #{Gori.plural(ids.size, "global rule")} still name “#{name}” (#{ids.join(", ")}) and now " \
        "fall back to a default colour; project rules naming it keep it too"
      end

      private def self.warn_dangling_color_rules(name : String) : Nil
        dangling_color_rules_warning(name).try { |w| STDERR.puts w }
      end

      private def self.cmd_colormarker_color_rm(args : Array(String)) : Nil
        format = :text
        positional = parse_args(args, "gori run colormarker color rm") do |p|
          p.banner = "Usage: gori run colormarker color rm <name>"
          yes_flag(p)
          format_flag(p, [:text, :json], delete_format_help("name")) { |f| format = f }
        end
        abort "gori run colormarker color rm: missing <name>" if positional.empty?
        abort "gori run colormarker color rm: too many arguments (expected one <name>)" if positional.size > 1
        name = positional[0].strip.downcase
        unless Settings.colormarker_colors.any? { |c| c.name == name }
          not_found_abort("gori run colormarker color rm", "no custom colour named '#{name}'", format)
        end
        busy_abort("gori run colormarker color rm", "settings not writable (nothing was deleted)") unless Settings.delete_colormarker_color(name)
        # A rule that still names it is left inert — it falls back to a visible default rather
        # than this surface reaching into every project's DB to rewrite the rules.
        puts format == :json ? deleted_json("name", name) : "Custom colour “#{name}” deleted."
        warn_dangling_color_rules(name)
      end

      # One text row: `G*#2 [ ] strip  yellow  [name]  status:401 OR status:403`.
      #
      # The scope letter leads because it is half of the rule's identity — the two stores
      # number independently, so `#2` alone does not say which rule the next command addresses.
      # `*` after it = this project overrides the global default.
      #
      # Public so a spec can pin the shape, the same reason `list_leftover_error` is: the
      # commands that print it end in `abort`/`exit`, which cannot be exercised from a spec.
      #
      # `color_w` is the colour column's width, measured across the rules being printed
      # (`colormarker_color_width`). It was a literal 6, which fitted the longest built-in word
      # (`orange`) and nothing else — a custom colour is an operator-typed name of any length, so
      # a single `hotpink` shifted the name and condition columns on EVERY row of the listing.
      def self.colormarker_rule_row(r : Store::ColorRule, color_w : Int32 = 6) : String
        mark = r.enabled? ? "x" : " "
        # Name and condition are operator text, possibly synced from a shared settings file.
        name = r.name.empty? ? "" : " [#{CLI::Output.term_safe(r.name)}]"
        scope = "#{r.scope.badge}#{r.overridden? ? "*" : ""}"
        cond = r.match_filter.empty? ? "(every flow)" : CLI::Output.term_safe(r.match_filter)
        "#{scope}##{r.id} [#{mark}] #{r.style.label.ljust(5)} #{CLI::Output.pad(CLI::Output.term_safe(r.color), color_w)}#{name}  #{cond}"
      end

      # The colour column's width for one listing: the longest colour name in it, never narrower
      # than the built-in default so a list of built-ins keeps the shape it has always had.
      def self.colormarker_color_width(rules : Array(Store::ColorRule)) : Int32
        {rules.max_of? { |r| CLI::Output.cell_width(CLI::Output.term_safe(r.color)) } || 6, 6}.max
      end

      # A colour LABEL: one of the six built-in words, or the name of a user-defined custom
      # colour (settings.json `colormarker.colors`). Aborts rather than clamping — silently
      # reading an unknown colour as yellow would paint rows the operator did not ask to.
      private def self.parse_marker_color(s : String) : String
        key = s.downcase
        return key if Settings::COLORMARKER_COLORS.includes?(key)
        return key if Settings.colormarker_colors.any? { |c| c.name == key }
        abort "gori run colormarker: invalid --color '#{s}' (#{marker_color_choices})"
      end

      # The colour vocabulary this install offers: built-ins first, then any custom colours.
      def self.marker_color_choices : String
        (Settings::COLORMARKER_COLORS + Settings.colormarker_colors.map(&.name)).join("|")
      end

      private def self.parse_marker_style(s : String) : Store::MarkerStyle
        unless Settings::COLORMARKER_STYLES.includes?(s.downcase)
          abort "gori run colormarker: invalid --style '#{s}' (full|strip)"
        end
        Store::MarkerStyle.from_label(s)
      end

      # The non-fatal notes about a condition, on STDERR so they are visible without polluting
      # a piped stdout. Same words the TUI hint and the MCP `notes` use.
      private def self.print_color_advice(filter : String) : Nil
        Colormarker.advise(filter).each { |n| STDERR.puts "note: #{n}" }
      end

      private def self.cmd_colormarker_list(args : Array(String)) : Nil
        proj = ProjectFlags.new
        format = :text
        scope = nil.as(Store::RuleScope?)
        leftover = parse_args(args, "gori run colormarker") do |p|
          p.banner = "Usage: gori run colormarker [list] [options]\n\n" \
                     "Rules are listed in PRECEDENCE order: the global library first, then this\n" \
                     "project's own rows. The FIRST enabled match paints a History row and the\n" \
                     "rest are never consulted. Display only — a colour rule never modifies traffic.\n\n" \
                     "Or run with a subcommand: add, update/edit, rm/delete, enable, disable, move,\n" \
                     "preview, color (each takes -h)"
          project_options(p, proj, "read")
          p.on("--scope=SCOPE", "Show only project | global rules") { |v| scope = parse_rule_scope(v, "gori run colormarker") }
          format_flag(p, [:text, :json], "text (default) | json") { |f| format = f }
        end
        refuse_list_leftovers(leftover, "colormarker", "add, update/edit, rm/delete, enable, disable, move, preview, color")

        project = resolve_read_project(proj.name, proj.db)
        with_store(project, read_only: true) do |store|
          rules = Gori::Colormarker.merged(store)
          rules = rules.select { |r| r.scope == scope } if scope
          if format == :json
            puts(JSON.build do |j|
              j.array do
                rules.each { |r| MCP::Serialize.color_rule(j, r) }
              end
            end)
          elsif rules.empty?
            puts "No colour rules configured."
          else
            w = colormarker_color_width(rules)
            rules.each { |r| puts colormarker_rule_row(r, w) }
          end
        end
      end

      private def self.cmd_colormarker_add(args : Array(String)) : Nil
        proj = ProjectFlags.new
        color_s = "yellow"
        style_s = "full"
        name = ""
        filter : String? = nil
        disabled = false
        scope = Store::RuleScope::Project
        format = :text

        parse_no_positionals(args, "gori run colormarker add",
          "pass the condition as --when FILTER — quote it, an unquoted QL query splits into several arguments") do |p|
          p.banner = "Usage: gori run colormarker add --when=FILTER [options]\n\n" \
                     "--when is a History QL condition (#{Colormarker::USEFUL_FIELDS.join(": ")}:,\n" \
                     "plus ~regex, AND/OR/NOT and -negation) — the same query the History filter\n" \
                     "bar takes, matched against the captured flow. `body:` here SCANS the stored\n" \
                     "bytes rather than the text index, so it also paints matches that same term\n" \
                     "in the filter bar misses. `host:` is a SUBSTRING, not a DNS-label glob.\n" \
                     "Display only: a colour rule never modifies traffic."
          project_options(p, proj, "update")
          p.on("-wFILTER", "--when=FILTER", "Condition the flow must match (required)") { |v| filter = v }
          p.on("--color=NAME", "#{marker_color_choices} (default yellow)") { |v| color_s = v }
          p.on("--style=STYLE", "full (tint the whole row) | strip (one colour cell) — default full") { |v| style_s = v }
          p.on("--scope=SCOPE", "project (default) | global — a global rule applies in EVERY project") { |v| scope = parse_rule_scope(v, "gori run colormarker") }
          p.on("--name=NAME", "Optional rule label") { |v| name = v }
          p.on("--disabled", "Create the rule disabled") { disabled = true }
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end

        abort "gori run colormarker add: --when is required" if (f = filter).nil?
        # The engine owns what is legal, so the CLI, the TUI form and MCP cannot disagree.
        if reason = Colormarker.unusable_reason(f)
          abort "gori run colormarker add: #{reason}"
        end
        color = parse_marker_color(color_s)
        style = parse_marker_style(style_s)

        # A global rule needs no project at all — it lives in settings.json — but a named one is
        # still resolved, so a misspelt `--project` fails here as it does on every subcommand.
        if scope.global?
          colormarker_global_project_check(proj.name, proj.db)
          id = Settings.add_colormarker_rule(f, color, style.label, name, !disabled)
          busy_abort("gori run colormarker add", "failed to persist rule (settings not writable)") if id == 0
          puts format == :json ? colormarker_added_json(id, nil) : "Global colour rule ##{id} added — it applies in every project."
          print_color_advice(f)
          return
        end

        project = resolve_read_project(proj.name, proj.db)
        with_store(project) do |store|
          id = store.insert_color_rule(f, color, style, name, !disabled)
          if id == 0
            busy_abort("gori run colormarker add", "project is busy (write did not commit) — try again", store)
          end
          puts format == :json ? colormarker_added_json(id, store) : "Colour rule ##{id} added."
          print_color_advice(f)
        end
      end

      # A `--scope global` write touches settings.json only, but a `--project`/`--db` beside it
      # is still checked: accepting a project that does not exist reads as having written to it.
      private def self.colormarker_global_project_check(project_name : String?, db_path : String?) : Nil
        resolve_read_project(project_name, db_path) if project_name || db_path
      end

      # `add --format json` (#1117): the new rule's `colormarker list --format json` object,
      # through the same `MCP::Serialize.color_rule`, read back from the store it was written to —
      # settings.json for a global rule (`store` nil: that path opens no project), this
      # project's table otherwise. A global rule needs no project's override map: ids are
      # never reused (`Settings.add_colormarker_rule`), so no project can override one that
      # did not exist a moment ago, and `enabled` is its default. A rule a peer removed in
      # that instant has no row, and the command refuses rather than print one the listing
      # never shows.
      private def self.colormarker_added_json(id : Int64, store : Store?) : String
        found = store ? store.color_rules.find(&.id.==(id)) : Settings.colormarker_rules.find(&.id.==(id)).try(&.to_rule)
        rule = found || not_found_abort("gori run colormarker add", "rule ##{id} was created, but it was gone before it could be read back", store: store)
        JSON.build { |j| MCP::Serialize.color_rule(j, rule) }
      end

      # Edit an existing rule's fields in place. Present for the same reason `colormarker color
      # update` is, one level up: `update_color_rule` existed on MCP and in the TUI form and had
      # no CLI, so a headless operator could create and delete a rule but never change one — and
      # delete + re-add is NOT the same action here. A colour rule's POSITION is its meaning
      # (the first enabled match paints the row and the rest are never consulted), and a re-add
      # lands at the END of its scope block, so the rule that used to outrank three others comes
      # back outranking none of them. It also burns an id, which a project's override map for a
      # GLOBAL rule is keyed by.
      #
      # Every field is optional and defaults to the rule's current value, so `--color` alone is
      # a recolour and `--when` alone a re-aim. `enabled` is NOT among them: that is `enable` /
      # `disable`, which for a global rule is a statement about THIS project rather than the
      # library, and folding the two would make one flag mean two different scopes.
      private def self.cmd_colormarker_update(args : Array(String)) : Nil
        proj = ProjectFlags.new
        color_s : String? = nil
        style_s : String? = nil
        name : String? = nil
        filter : String? = nil
        scope_flag : Store::RuleScope? = nil

        positional = parse_args(args, "gori run colormarker update") do |p|
          p.banner = "Usage: gori run colormarker update <id> [options]\n\n" \
                     "Edits a rule in place, keeping its PRECEDENCE — which delete + re-add does\n" \
                     "not: a re-added rule lands at the end of its scope block. Every field is\n" \
                     "optional and defaults to the rule's current value. Use enable/disable to\n" \
                     "change whether it is armed. Display only: a colour rule never modifies traffic."
          project_options(p, proj, "update")
          p.on("-wFILTER", "--when=FILTER", "New condition (default: unchanged)") { |v| filter = v }
          p.on("--color=NAME", "#{marker_color_choices} (default: unchanged)") { |v| color_s = v }
          p.on("--style=STYLE", "full | strip (default: unchanged)") { |v| style_s = v }
          p.on("--name=NAME", "New rule label — pass an empty string to clear it (default: unchanged)") { |v| name = v }
          p.on("--scope=SCOPE", "Which <id>: project (default) | global; a listed P#/G# id names it itself") { |v| scope_flag = parse_rule_scope(v, "gori run colormarker") }
        end
        id, scope = rule_id_arg(positional, "gori run colormarker update", scope_flag)
        # Copied out of the OptionParser closures before use, so Crystal narrows them below —
        # a block-assigned variable stays nilable at the call site (see `color update`).
        want_filter, want_color, want_style, want_name = filter, color_s, style_s, name
        if {want_filter, want_color, want_style, want_name}.all?(Nil)
          abort "gori run colormarker update: pass --when, --color, --style and/or --name — there is nothing else to change"
        end
        if (f = want_filter) && (reason = Colormarker.unusable_reason(f))
          abort "gori run colormarker update: #{reason}"
        end
        # Vetted BEFORE the store is opened, because these abort: `abort` exits the process, so
        # an `ensure` never runs and a refusal past `open_store` would leak the handle — the same
        # reason every branch below closes the store by hand before its own abort.
        new_color = want_color ? parse_marker_color(want_color) : nil
        new_style = want_style ? parse_marker_style(want_style) : nil

        if scope.global?
          colormarker_global_project_check(proj.name, proj.db)
          colormarker_update_global(id, want_filter, new_color, new_style, want_name)
        else
          colormarker_update_project(proj.name, proj.db, id, want_filter, new_color, new_style, want_name)
        end
      end

      # The library half. Read against the list on DISK, for the reason `move`'s global branch
      # spells out: the mutator re-reads the section itself, so a check made against this
      # process's start-up copy can pass while the write refuses for not-found — reporting
      # "settings not writable" for a rule a peer had already deleted.
      private def self.colormarker_update_global(id : Int64, filter : String?, color : String?,
                                                 style : Store::MarkerStyle?, name : String?) : Nil
        Settings.reload_colormarker_from_disk
        current = Settings.colormarker_rules.find { |r| r.id == id }
        not_found_abort("gori run colormarker update", "no global rule with id #{id}") unless current
        f = filter || current.match_filter
        unless Settings.update_colormarker_rule(id, f, color || current.color,
                 style.try(&.label) || current.style, name || current.name)
          busy_abort("gori run colormarker update", "settings not writable — the rule is unchanged")
        end
        puts "Global colour rule ##{id} updated — in every project."
        print_color_advice(f)
      end

      private def self.colormarker_update_project(project_name : String?, db_path : String?,
                                                  id : Int64, filter : String?, color : String?,
                                                  style : Store::MarkerStyle?, name : String?) : Nil
        project = resolve_read_project(project_name, db_path)
        with_store(project) do |store|
          current = store.color_rules.find { |r| r.id == id }
          current || not_found_abort("gori run colormarker update", "no colour rule with id #{id}", store: store)
          f = filter || current.match_filter
          unless store.update_color_rule(id, f, color || current.color,
                   style || current.style, name || current.name)
            busy_abort("gori run colormarker update", "project is busy (write did not commit) — the rule is unchanged", store)
          end
          puts "Colour rule ##{id} updated."
          print_color_advice(f)
        end
      end

      private def self.cmd_colormarker_rm(args : Array(String)) : Nil
        proj = ProjectFlags.new
        scope_flag : Store::RuleScope? = nil
        format = :text
        positional = parse_args(args, "gori run colormarker rm") do |p|
          p.banner = "Usage: gori run colormarker rm <id> [options]"
          yes_flag(p)
          project_options(p, proj, "update")
          p.on("--scope=SCOPE", "Which <id>: project (default) | global; a listed P#/G# id names it itself") { |v| scope_flag = parse_rule_scope(v, "gori run colormarker") }
          format_flag(p, [:text, :json], delete_format_help) { |f| format = f }
        end
        id, scope = rule_id_arg(positional, "gori run colormarker rm", scope_flag)

        # A project that had overridden this rule keeps a row pointing at the id, and this
        # surface cannot reach every project's DB to sweep it. It stays inert: global ids come
        # from a monotonic counter and are never reused, so nothing can inherit the override.
        if scope.global?
          colormarker_global_project_check(proj.name, proj.db)
          # Against the list on DISK — see `colormarker_update_global`. `delete_colormarker_rule`
          # opens with its own `reload_colormarker_from_disk` and answers false for BOTH "no such
          # rule" and "not saved", so an existence check made against this process's start-up copy
          # hands back the wrong one of the two sentences whenever a peer wrote the file in
          # between: "no global rule with id N" for a rule that exists, or "settings not writable"
          # for one that is already gone.
          Settings.reload_colormarker_from_disk
          unless Settings.colormarker_rules.any? { |r| r.id == id }
            not_found_abort("gori run colormarker rm", "no global rule with id #{id}", format)
          end
          busy_abort("gori run colormarker rm", "settings not writable (nothing was deleted)") unless Settings.delete_colormarker_rule(id)
          puts format == :json ? deleted_json("id", id) : "Global colour rule ##{id} deleted — from every project."
          return
        end

        project = resolve_read_project(proj.name, proj.db)
        with_store(project) do |store|
          store.color_rules.any? { |r| r.id == id } || not_found_abort("gori run colormarker rm", "no colour rule with id #{id}", format, store)
          store.delete_color_rule(id) || busy_abort("gori run colormarker rm", "project is busy (write did not commit) — the row colour is unchanged", store)
          puts format == :json ? deleted_json("id", id) : "Colour rule ##{id} deleted."
        end
      end

      private def self.cmd_colormarker_set_enabled(enable : Bool, args : Array(String)) : Nil
        proj = ProjectFlags.new
        scope_flag : Store::RuleScope? = nil
        everywhere = false
        action = enable ? "enable" : "disable"
        positional = parse_args(args, "gori run colormarker #{action}") do |p|
          p.banner = "Usage: gori run colormarker #{action} <id> [options]\n\n" \
                     "With --scope=global this writes THIS project's override of the rule, the\n" \
                     "way `x` does in the Colormarker tab. --everywhere changes the rule's own\n" \
                     "default instead, which every project without an override follows."
          project_options(p, proj, "update")
          p.on("--scope=SCOPE", "Which <id>: project (default) | global; a listed P#/G# id names it itself") { |v| scope_flag = parse_rule_scope(v, "gori run colormarker") }
          p.on("--everywhere", "global rules only: change the default for every project") { everywhere = true }
        end
        id, scope = rule_id_arg(positional, "gori run colormarker #{action}", scope_flag)
        if everywhere && !scope.global?
          abort "gori run colormarker #{action}: --everywhere needs --scope=global — a project rule has no default"
        end

        # The rule's own default, read once: `everywhere` writes it, and the per-project branch
        # below compares against it to decide between an override and dropping one.
        default = nil.as(Bool?)
        if scope.global?
          colormarker_global_project_check(proj.name, proj.db)
          Settings.reload_colormarker_from_disk # the list the mutator acts on — see `cmd_colormarker_rm`
          rule = Settings.colormarker_rules.find { |r| r.id == id }
          not_found_abort("gori run colormarker #{action}", "no global rule with id #{id}") unless rule
          default = rule.enabled
          if everywhere
            busy_abort("gori run colormarker #{action}", "settings not writable (the rule is unchanged)") unless Settings.set_colormarker_rule_enabled(id, enable)
            puts "Global colour rule ##{id} #{enable ? "enabled" : "disabled"} by default (every project without an override)."
            return
          end
        end

        project = resolve_read_project(proj.name, proj.db)
        with_store(project) do |store|
          if scope.global?
            # Same disposition `Colormarker#toggle` writes: agreeing with the default DROPS the
            # override rather than pinning it, so this project keeps following the library.
            ok = default == enable ? store.clear_colormarker_override(id) : store.set_colormarker_override(id, enable)
            ok || busy_abort("gori run colormarker #{action}", "project is busy (write did not commit) — try again", store)
            puts "Global colour rule ##{id} #{enable ? "enabled" : "disabled"} in project #{CLI::Output.term_safe(project.name)}."
            return
          end
          store.color_rules.any? { |r| r.id == id } || not_found_abort("gori run colormarker #{action}", "no colour rule with id #{id}", store: store)
          store.set_color_rule_enabled(id, enable) || busy_abort("gori run colormarker #{action}", "project is busy (write did not commit) — the row colour is unchanged", store)
          puts "Colour rule ##{id} #{enable ? "enabled" : "disabled"}."
        end
      end

      # Reordering exists here, unlike `gori run rewriter`, and that is not parity padding:
      # rewrite rules compose so their order is a tiebreak, while the FIRST matching colour rule
      # paints the row and the rest are skipped. Order IS the rule set's meaning, so every
      # surface that can create a rule has to be able to reorder one.
      private def self.cmd_colormarker_move(args : Array(String)) : Nil
        proj = ProjectFlags.new
        scope_flag : Store::RuleScope? = nil
        dir = 0
        positional = parse_args(args, "gori run colormarker move") do |p|
          p.banner = "Usage: gori run colormarker move <id> --up|--down [options]\n\n" \
                     "Moves the rule within its OWN scope. The scope boundary is not a position:\n" \
                     "every global rule resolves before every project one, so moving past the end\n" \
                     "of a block is a scope change, not a step."
          project_options(p, proj, "update")
          p.on("--scope=SCOPE", "Which <id>: project (default) | global; a listed P#/G# id names it itself") { |v| scope_flag = parse_rule_scope(v, "gori run colormarker") }
          # Refused like `repeater move`: last-flag-wins moved the rule the other way.
          p.on("--up", "Give the rule higher precedence") do
            abort "gori run colormarker move: pass one of --up or --down" if dir == 1
            dir = -1
          end
          p.on("--down", "Give the rule lower precedence") do
            abort "gori run colormarker move: pass one of --up or --down" if dir == -1
            dir = 1
          end
        end
        id, scope = rule_id_arg(positional, "gori run colormarker move", scope_flag)
        abort "gori run colormarker move: pass --up or --down" if dir == 0

        if scope.global?
          colormarker_global_project_check(proj.name, proj.db)
          # The edge is established HERE, before the write, exactly as the project branch below
          # does it and as MCP's `move_color_rule` does. `Settings.move_colormarker_rule` answers
          # false for an edge AND for a refused save, so reporting one message for both told an
          # operator whose settings.json was read-only that the rule was already at the top —
          # and the same command would keep saying so however many times they retried.
          #
          # Against the list on DISK, because that is the list the mutator will act on: it opens
          # with its own `reload_colormarker_from_disk` and re-derives the index there, so a
          # check made against this process's start-up copy can pass while the write refuses for
          # not-found or edge — handing back "settings not writable" for a rule that is simply
          # at the top. That is the same wrong-message class this branch exists to remove.
          Settings.reload_colormarker_from_disk
          globals = Settings.colormarker_rules
          i = globals.index { |r| r.id == id }
          not_found_abort("gori run colormarker move", "no global rule with id #{id}") unless i
          j = i + dir
          if j < 0 || j >= globals.size
            abort "gori run colormarker move: rule ##{id} is already at the #{dir < 0 ? "top" : "bottom"} of the global block"
          end
          unless Settings.move_colormarker_rule(id, dir)
            busy_abort("gori run colormarker move", "settings not writable — the precedence order is unchanged")
          end
          puts "Global colour rule ##{id} moved #{dir < 0 ? "up" : "down"}."
          return
        end

        project = resolve_read_project(proj.name, proj.db)
        with_store(project) do |store|
          ids = store.color_rules.map(&.id)
          i = ids.index(id)
          i || not_found_abort("gori run colormarker move", "no colour rule with id #{id}", store: store)
          j = i + dir
          if j < 0 || j >= ids.size
            abort_closing(store, "gori run colormarker move: rule ##{id} is already at the #{dir < 0 ? "top" : "bottom"} of the project block")
          end
          store.move_color_rule(id, dir) || busy_abort("gori run colormarker move", "project is busy (write did not commit) — the precedence order is unchanged", store)
          puts "Colour rule ##{id} moved #{dir < 0 ? "up" : "down"}."
        end
      end

      private def self.cmd_colormarker_preview(args : Array(String)) : Nil
        proj = ProjectFlags.new
        filter : String? = nil
        format = :text
        scope = Store::RuleScope::Project
        limit = Colormarker::PREVIEW_SCAN
        parse_no_positionals(args, "gori run colormarker preview",
          "pass the condition as --when FILTER — quote it, an unquoted QL query splits into several arguments") do |p|
          p.banner = "Usage: gori run colormarker preview --when=FILTER [options]\n\n" \
                     "Reports how many recent flows the condition MATCHES, and how many it would\n" \
                     "actually PAINT once the rules that already resolve ahead of it are counted.\n" \
                     "The two differ whenever an earlier enabled rule claims a row first."
          project_options(p, proj, "read")
          p.on("-wFILTER", "--when=FILTER", "Condition to test (required)") { |v| filter = v }
          # Not decoration: every global rule resolves before every project one, so the scope
          # the rule would be CREATED at decides which existing rules can claim a row from it.
          # Without this the answer was always the project one, and a `--scope=global` rule was
          # previewed as though every project rule outranked it.
          p.on("--scope=SCOPE", "Preview as a project (default) | global rule — global resolves first") { |v| scope = parse_rule_scope(v, "gori run colormarker") }
          p.on("--limit=N", "Recent flows to scan (default #{Colormarker::PREVIEW_SCAN})") { |v| limit = parse_count(v, "--limit") }
          format_flag(p, [:text, :json], "text (default) | json") { |f| format = f }
        end
        abort "gori run colormarker preview: --when is required" if (f = filter).nil?
        if reason = Colormarker.unusable_reason(f)
          abort "gori run colormarker preview: #{reason}"
        end

        project = resolve_read_project(proj.name, proj.db)
        with_store(project) do |store|
          ahead = Gori::Colormarker.rules_ahead(Gori::Colormarker.merged(store), 0_i64, scope)
          pv = Gori::Colormarker.preview(store, f, ahead, limit)
          notes = Colormarker.advise(f)
          if format == :json
            puts(JSON.build do |j|
              j.object do
                # WHICH scope the numbers below were computed for, the same field MCP's
                # `preview_color_rule` returns: `would_paint` depends on it, so a machine reader
                # must not have to remember which flag it passed to interpret the answer.
                j.field "scope", scope.label
                j.field "would_match", pv.matched
                j.field "would_paint", pv.painted
                j.field "scanned", pv.scanned
                j.field "total_flows", pv.total
                j.field "scan_capped", pv.total > pv.scanned
                j.field "notes" { j.array { notes.each { |n| j.string n } } }
              end
            end)
          else
            more = pv.total > pv.scanned ? " (of #{pv.total} total; scan capped)" : ""
            claimed = pv.matched - pv.painted
            tail = claimed > 0 ? "; #{pv.painted} would actually be painted (#{claimed} claimed by an earlier rule)" : ""
            # The scope LEADS, and it is printed even at the default: `would be painted` depends
            # on it, so a transcript of `preview --scope=global` that looked identical to the
            # project answer would be a number nobody could interpret afterwards. The JSON branch
            # above carries the same field for the same reason.
            puts "As a #{scope.label} rule: would match #{pv.matched} of #{pv.scanned} recent flows#{more}#{tail}."
            notes.each { |n| STDERR.puts "note: #{n}" }
          end
        end
      end
    end
  end
end
