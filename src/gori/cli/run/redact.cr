# `gori run redact` — manage the safe-evidence-export profiles (#1035), and the three flags
# every command that writes SHAREABLE output carries. See `Gori::Redact` for what a profile
# does to a body and `Redact::Policy` for how the project and global scopes fold.
module Gori
  module CLI
    module Run
      # The redaction flags a command collected, in one place so `gori run show` and
      # `gori run history --format har` cannot spell them differently. A class and not a record
      # because OptionParser fills it in from callbacks.
      class RedactFlags
        # `--redact=NAME`. nil = no name was given, which is not the same as "no profile": the
        # configured active profile then decides.
        property profile : String? = nil

        # The tri-state the two flags produce — true from `--redact`, false from `--no-redact`,
        # nil when neither was given and the configuration decides.
        property mode : Bool? = nil

        # `--redact-preview`: say what would be replaced and emit no document at all.
        property? preview : Bool = false
      end

      # Add the flags to a command's parser. One helper, so the help text is identical
      # everywhere and a command cannot accidentally offer `--redact` without `--no-redact`.
      private def self.redact_options(p : OptionParser, flags : RedactFlags) : Nil
        p.on("--redact [PROFILE]",
          "Sanitize request/response BODIES before printing, using PROFILE " \
          "(default: the project's, else the global one, else the built-in `default`)") do |v|
          flags.mode = agree(flags.mode, true, "--redact/--no-redact")
          if (had = flags.profile) && (named = v.presence) && named != had
            abort "gori run: --redact names two profiles (#{had}, #{named}) — pass one"
          end
          flags.profile ||= v.presence
        end
        p.on("--no-redact", "Print bodies exactly as captured, even when redaction is the configured default") do
          flags.mode = agree(flags.mode, false, flags.preview? ? "--redact-preview/--no-redact" : "--redact/--no-redact")
        end
        p.on("--redact-preview", "List what --redact would replace and print nothing else") do
          flags.mode = agree(flags.mode, true, "--redact-preview/--no-redact")
          flags.preview = true
        end
      end

      # Resolve the flags against the open project. Deliberately returns the `Choice` rather
      # than aborting on a bad profile name: every caller here is holding an open store, and
      # `abort` skips `ensure` (see `cmd_show`), so the refusal has to happen after the close.
      private def self.redact_choice(store : Store?, flags : RedactFlags) : Redact::Policy::Choice
        choice = Redact::Policy.resolve(store, flags.profile, flags.mode)
        return choice unless (e = choice.error) && flags.profile.nil?
        choice.copy_with(error: "#{e}#{redact_dangling_hint(store)}")
      end

      # The way out when the CONFIGURED profile name no longer resolves (a hand-edited
      # settings.json, a profile removed before `rm` refused that): the `use` that names
      # another, at the scope that holds the stale name. "" when the name still resolves.
      def self.redact_dangling_hint(store : Store?) : String
        project = Redact::Policy.project_scope(store).active.presence
        name = project || Settings.redaction_active.presence
        return "" if name.nil? || Redact::Policy.profile(store, name)
        flag = project ? "" : " --global"
        " — pick another with `gori run redact use#{flag} <name>`, or clear it with `gori run redact use#{flag} --none`"
      end

      # Why `rm` must not take `name`: it is the profile a safe export uses at that scope, and
      # removing it leaves every later `--redact` refusing a name nothing defines. `project_active`
      # is nil for `--global`, which can only see settings.json's choice. nil when free to go.
      #
      # A project rm is pointed at a project `use` even when settings.json holds the choice:
      # clearing that would change every other project too.
      def self.redact_rm_refusal(name : String, project_active : String?, global_active : String,
                                 still_resolves : Bool = false) : String?
        in_project = project_active.presence
        return nil unless (in_project || global_active) == name
        return nil if still_resolves # a global or built-in of the same name takes over
        flag = project_active ? "" : " --global"
        clear = in_project || project_active.nil? ? " or clear the choice (`gori run redact use#{flag} --none`)" : ""
        "#{name.inspect} is the redaction profile in use — pick another first (`gori run redact use#{flag} <name>`)#{clear}"
      end

      # One flow's report in the shape the reporters below take. `nil` for the id: there is no
      # flow COLUMN to draw and no flow count to state when the export is one flow.
      private def self.redact_one(report : Redact::Report?) : Array({Int64?, Redact::Report})
        report ? [{nil.as(Int64?), report}] : [] of {Int64?, Redact::Report}
      end

      # Everything a sanitized artifact has to SAY, on STDERR — never mixed into the document on
      # STDOUT, the rule this file already holds for every other caveat.
      #
      # ONE reporter for one flow and for five thousand. The pair this replaced restated all
      # four of these sentences at each other, and had already drifted in the way two copies
      # do: the single-flow preview called its notes without `salt_persisted`, so
      # `gori run show --redact-preview` silently dropped the "these tags will NOT match
      # another session's" warning that every other path printed. Taking the whole `Choice`
      # rather than a bare Bool is what makes that omission unspellable.
      #
      # An empty `reports` with a profile in hand cannot happen — a report and a matcher are
      # produced together — and the early return covers the no-profile case, so there is no
      # "0 of 0 flows" sentence to write.
      private def self.redact_notes(reports : Array({Int64?, Redact::Report}),
                                    choice : Redact::Policy::Choice, command : String,
                                    io : IO = STDERR) : Nil
        profile = choice.matcher.try(&.profile) || return
        return if reports.empty?
        total = reports.sum { |(_, r)| r.count }
        # The flow-count clause earns its place only across a SET: on one flow "across 1 of 1
        # flow" is noise, and on 5000 it is the difference between "nothing matched anywhere"
        # and "nothing matched in the twelve I was looking at".
        across = if reports.size == 1
                   ""
                 else
                   touched = reports.count { |(_, r)| r.redacted? }
                   " across #{touched} of #{reports.size} flows"
                 end
        io.puts "gori run #{command}: sanitized with profile #{profile.name.inspect}: " \
                "#{Gori.plural(total, "value")} redacted from request/response " \
                "bodies and WebSocket frames#{across} (heads, URLs and query strings are NOT redacted)"
        if reports.any? { |(_, r)| r.decoded? }
          io.puts "gori run #{command}: a body was content-decoded to be read, so the sanitized " \
                  "head drops Content-Encoding/Transfer-Encoding and carries the new Content-Length"
        end
        # A body that did not PARSE was sanitized by the conservative text pass alone, which
        # cannot see structure — a JSON Pointer rule never fired on it. That changes what the
        # artifact is worth, so it is said rather than left in a field nobody reads.
        if reports.any? { |(_, r)| r.fell_back? }
          io.puts "gori run #{command}: a body did not parse as the structure its Content-Type " \
                  "declared, so only the conservative text pass ran over it — a json_pointer " \
                  "rule cannot match there"
        end
        # Every report carries the SAME matcher's errors, so report them once.
        reports.first?.try(&.[1].pattern_errors).try &.each do |err|
          io.puts "gori run #{command}: redaction pattern skipped, it does not compile — #{CLI::Output.term_line(err)}"
        end
        unless choice.salt_persisted
          io.puts "gori run #{command}: the key behind the tags could not be saved to #{Paths.redaction_key_file}, " \
                  "so these tags are consistent within this export and will NOT match another session's"
        end
      end

      # `--redact-preview`: the replacements, one per line, as `[#id]  side  path  rule`. The
      # PLACEHOLDER is printed too — it is not a secret, and it is what an operator greps the
      # finished artifact for to confirm a value really went.
      private def self.print_redact_preview(reports : Array({Int64?, Redact::Report}),
                                            choice : Redact::Policy::Choice, command : String,
                                            io : IO = STDOUT, notes_io : IO = STDERR) : Nil
        rows = [] of {Int64?, String, Redact::Hit}
        reports.each { |(id, r)| r.replacements.each { |(side, hit)| rows << {id, side, hit} } }
        if rows.empty?
          profile = choice.matcher.try(&.profile.name.inspect) || "the active profile"
          io.puts "no body values match profile #{profile} in " \
                  "#{reports.size == 1 ? "this flow" : "these flows"}"
        else
          id_w = rows.max_of { |(id, _, _)| id.try(&.to_s.size) || 0 }
          side_w = rows.max_of { |(_, side, _)| side.size }
          path_w = rows.max_of { |(_, _, hit)| Output.cell_width(Output.term_safe(hit.path)) }
          rule_w = rows.max_of { |(_, _, hit)| Output.cell_width(Output.term_safe(hit.rule)) }
          rows.each do |(id, side, hit)|
            # The id column drops out entirely for a single flow rather than printing a blank
            # one: the row is then `side  path  rule  placeholder`, which is what it is about.
            prefix = id ? "##{Output.pad(id.to_s, id_w)}  " : ""
            io.puts "#{prefix}#{Output.pad(side, side_w)}  " \
                    "#{Output.pad(Output.term_safe(hit.path), path_w)}  " \
                    "#{Output.pad(Output.term_safe(hit.rule), rule_w)}  #{hit.placeholder}"
          end
        end
        # On STDERR, like every caveat this file reports, so `--redact-preview > rows.txt`
        # captures the rows and nothing else.
        redact_notes(reports, choice, command, notes_io)
      end

      # Read this project's redaction scope, hand it to the block, and write back what the block
      # returns — under one store open, one `ensure` close and one "the project is busy" refusal.
      #
      # Four verbs wrote this block out longhand, and each built `ProjectScope` POSITIONALLY out
      # of two fields it was not changing: adding or reordering a field would have silently
      # mis-assigned at all four sites, where `copy_with` names what actually moves. Each also
      # had to remember on its own that `abort` skips `ensure`, so a refusal must travel back out
      # rather than fire in place — which is exactly the leak this now gets right once.
      #
      # The block answers with the scope to write, or with a String to refuse by — a
      # `RedactMissing` when the refusal is that the row is not there, so `--json` gets NOT_FOUND.
      private def self.update_project_scope(project_name : String?, db_path : String?,
                                            command : String, format : Symbol = :text,
                                            &) : Nil
        ok, refusal, missing = with_store(resolve_read_project(project_name, db_path)) do |store|
          answer = yield store, Redact::Policy.project_scope(store)
          case answer
          when String        then {false, answer, false}
          when RedactMissing then {false, answer.reason, true}
          else                    {Redact::Policy.write_project_scope(store, answer), nil, false}
          end
        end
        not_found_abort("gori run #{command}", refusal, format) if refusal && missing
        abort "gori run #{command}: #{refusal}" if refusal
        busy_abort("gori run #{command}", "the project is busy — nothing was saved") unless ok
      end

      # `update_project_scope`'s refusal for a row that is not there (NOT_FOUND under `--json`).
      record RedactMissing, reason : String

      # --- the subcommand ------------------------------------------------------

      @[Subcommand("redact", help: [
        {"redact", "Manage safe-export redaction profiles (profiles, use, default, set, rm)"},
      ])]
      private def self.cmd_redact(args : Array(String)) : Nil
        case sub = args.first?
        when "profiles", "list", nil then cmd_redact_profiles(args.empty? ? args : args[1..])
        when "use"                   then cmd_redact_use(args[1..])
        when "default"               then cmd_redact_default(args[1..])
        when "set"                   then cmd_redact_set(args[1..])
        when "rm", "delete"          then cmd_redact_rm(args[1..])
        else
          if (s = sub) && s.starts_with?('-')
            cmd_redact_profiles(args)
          else
            usage_abort "gori run redact: unknown subcommand '#{sub}'\n" \
                        "Usage: gori run redact [profiles] | use <name>|--none | default on|off\n" \
                        "       gori run redact set <name> [--json-field F]… | rm <name>"
          end
        end
      end

      private def self.cmd_redact_profiles(args : Array(String)) : Nil
        proj = ProjectFlags.new
        format = :text
        parse_no_positionals(args, "gori run redact profiles",
          "`profiles` takes no positional arguments; to pick one use `gori run redact use <name>`") do |p|
          p.banner = "Usage: gori run redact [profiles] [options]\n\n" \
                     "Lists every redaction profile available here — the project's own first,\n" \
                     "then settings.json's, then the built-ins — and says which one a safe\n" \
                     "export would use.\n\n" \
                     "Subcommands: redact use <name>|--none · redact default on|off · " \
                     "redact set <name> [--json-field F]… · redact rm <name>"
          project_options(p, proj, "read")
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end

        scope, profiles, choice = with_store(resolve_read_project(proj.name, proj.db), read_only: true) do |store|
          {Redact::Policy.project_scope(store), Redact::Policy.profiles(store),
           Redact::Policy.resolve(store, nil, true)}
        end
        project_names = scope.profiles.map(&.name)
        global_names = Settings.redaction_profiles.map(&.name)
        active = choice.matcher.try(&.profile.name)
        if format == :json
          puts redact_profiles_json(profiles, project_names, global_names, active,
            Redact::Policy.default_on?(scope))
          return
        end
        if profiles.empty?
          puts "no redaction profiles"
          return
        end
        name_w = profiles.max_of { |p| Output.cell_width(p.name) }
        profiles.each do |p|
          scope_label = if project_names.includes?(p.name)
                          "project"
                        elsif global_names.includes?(p.name)
                          "global"
                        else
                          "built-in"
                        end
          mark = p.name == active ? "*" : " "
          puts "#{mark} #{Output.pad(Output.term_safe(p.name), name_w)}  #{Output.pad(scope_label, 8)}  " \
               "#{redact_rule_counts(p)}#{p.description.empty? ? "" : "  #{Output.term_safe(p.description)}"}"
        end
        puts
        puts "* = what a safe export uses here. Redaction #{Redact::Policy.default_on?(scope) ? "is ON by default" : "applies only with --redact"}."
      end

      private def self.redact_rule_counts(p : Redact::Profile) : String
        parts = [] of String
        parts << Gori.plural(p.json_fields.size, "field") unless p.json_fields.empty?
        parts << Gori.plural(p.json_pointers.size, "pointer") unless p.json_pointers.empty?
        parts << "#{p.form_keys.size} form key#{p.form_keys.size == 1 ? "" : "s"}" unless p.form_keys.empty?
        parts << Gori.plural(p.patterns.size, "pattern") unless p.patterns.empty?
        parts.empty? ? "no rules" : parts.join(", ")
      end

      private def self.redact_profiles_json(profiles : Array(Redact::Profile),
                                            project_names : Array(String),
                                            global_names : Array(String),
                                            active : String?, default_on : Bool) : String
        JSON.build do |j|
          j.object do
            j.field "active", active
            j.field "default", default_on
            j.field "profiles" do
              j.array do
                profiles.each do |p|
                  j.object do
                    j.field "name", p.name
                    j.field "scope", project_names.includes?(p.name) ? "project" : (global_names.includes?(p.name) ? "global" : "builtin")
                    j.field "description", p.description
                    {"json_fields" => p.json_fields, "json_pointers" => p.json_pointers,
                     "form_keys" => p.form_keys, "patterns" => p.patterns}.each do |key, values|
                      j.field key do
                        j.array { values.each { |v| j.string v } }
                      end
                    end
                  end
                end
              end
            end
          end
        end
      end

      private def self.cmd_redact_use(args : Array(String)) : Nil
        proj = ProjectFlags.new
        global = false
        none = false
        positional = [] of String
        parser = option_parser("gori run redact use") do |p|
          p.banner = "Usage: gori run redact use <name> [options]\n\n" \
                     "Picks the profile a safe export uses. Writes the PROJECT by default, so\n" \
                     "the choice stays with this engagement; --global writes settings.json."
          project_options(p, proj, "write")
          p.on("--global", "Write settings.json instead of this project") { global = true }
          p.on("--none", "Clear the choice at this scope (fall back to the wider one)") { none = true }
          p.unknown_args { |before, after| positional = one_positional_list(before, after, "gori run redact use", "profile name") }
        end
        parser.parse(args)
        abort "gori run redact use: name a profile, or pass --none\n#{parser}" if positional.empty? && !none
        abort "gori run redact use: --none takes no profile name" if none && !positional.empty?
        name = positional.first? || ""

        if global
          redact_use_global(name, none)
        else
          redact_use_project(proj.name, proj.db, name, none)
        end
      end

      private def self.redact_use_global(name : String, none : Bool) : Nil
        # `Policy` with no store — the same lookup and the same sentence the project branch
        # below uses, so "no such profile" cannot be worded two ways for one refusal.
        if !none && Redact::Policy.profile(nil, name).nil?
          abort "gori run redact use: #{Redact::Policy.unknown(nil, name)}"
        end
        Settings.redaction_active = none ? "" : name
        busy_abort("gori run redact use", "could not write #{Settings.path}") unless Settings.save
        puts none ? "cleared the global redaction profile" : "global redaction profile: #{name}"
      end

      private def self.redact_use_project(project_name : String?, db_path : String?,
                                          name : String, none : Bool) : Nil
        update_project_scope(project_name, db_path, "redact use") do |store, scope|
          if !none && Redact::Policy.profile(store, name).nil?
            Redact::Policy.unknown(store, name)
          else
            scope.copy_with(active: none ? "" : name)
          end
        end
        puts none ? "cleared this project's redaction profile" : "this project's redaction profile: #{name}"
      end

      private def self.cmd_redact_default(args : Array(String)) : Nil
        proj = ProjectFlags.new
        global = false
        clear = false
        positional = [] of String
        parser = option_parser("gori run redact default") do |p|
          p.banner = "Usage: gori run redact default on|off [options]\n\n" \
                     "Whether shareable output is sanitized WITHOUT --redact. Off at the factory;\n" \
                     "once on, --no-redact is the explicit path back to the captured bytes.\n" \
                     "Writes the PROJECT by default; --global writes settings.json."
          project_options(p, proj, "write")
          p.on("--global", "Write settings.json instead of this project") { global = true }
          p.on("--none", "Clear this project's answer and inherit the global one") { clear = true }
          p.unknown_args { |before, after| positional = one_positional_list(before, after, "gori run redact default", "`on` or `off`") }
        end
        parser.parse(args)
        abort "gori run redact default: --none is a project-scope answer, not a global one" if clear && global
        # Refused, as `redact use --none <name>` is: the word was silently dropped and the
        # project cleared, the opposite of `on` when the global default is off.
        abort "gori run redact default: --none takes no on/off" if clear && !positional.empty?
        value = if clear
                  nil
                else
                  case positional.first?
                  when "on", "true", "yes"  then true
                  when "off", "false", "no" then false
                  when nil                  then abort "gori run redact default: say `on` or `off`\n#{parser}"
                  else                           abort "gori run redact default: expected `on` or `off`, got #{positional.first.inspect}"
                  end
                end

        if global
          Settings.redaction_default = !!value
          busy_abort("gori run redact default", "could not write #{Settings.path}") unless Settings.save
          puts "global: redaction #{value ? "applies by default" : "applies only with --redact"}"
        else
          redact_default_project(proj.name, proj.db, value)
        end
      end

      private def self.redact_default_project(project_name : String?, db_path : String?,
                                              value : Bool?) : Nil
        update_project_scope(project_name, db_path, "redact default") do |_, scope|
          scope.copy_with(default: value)
        end
        if value.nil?
          puts "this project now inherits the global default"
        else
          puts "this project: redaction #{value ? "applies by default" : "applies only with --redact"}"
        end
      end

      private def self.cmd_redact_set(args : Array(String)) : Nil
        proj = ProjectFlags.new
        global = false
        description = ""
        fields = [] of String
        pointers = [] of String
        form_keys = [] of String
        patterns = [] of String
        positional = [] of String
        parser = option_parser("gori run redact set") do |p|
          p.banner = "Usage: gori run redact set <name> [--json-field F]… [options]\n\n" \
                     "Creates or REPLACES a profile. Every rule flag repeats. Writes the PROJECT\n" \
                     "by default (field names that describe one target belong to one engagement);\n" \
                     "--global writes settings.json."
          project_options(p, proj, "write")
          p.on("--global", "Write settings.json instead of this project") { global = true }
          p.on("--description=TEXT", "What this profile is for") { |v| description = v }
          p.on("--json-field=NAME", "A JSON member name, matched at any depth (repeatable)") { |v| fields << v }
          p.on("--json-pointer=PTR", "An RFC 6901 pointer; `-` means any array index (repeatable)") { |v| pointers << v }
          p.on("--form-key=KEY", "An x-www-form-urlencoded key (repeatable)") { |v| form_keys << v }
          p.on("--pattern=REGEX", "A regex over body text; group 1 is replaced if present (repeatable)") { |v| patterns << v }
          p.unknown_args { |before, after| positional = one_positional_list(before, after, "gori run redact set", "profile name") }
        end
        parser.parse(args)
        abort "gori run redact set: name the profile\n#{parser}" if positional.empty?
        name = positional.first
        profile = Redact::Profile.new(name: name, description: description, json_fields: fields,
          json_pointers: pointers, form_keys: form_keys, patterns: patterns)
        if profile.empty?
          abort "gori run redact set: a profile with no rules would sanitize nothing — " \
                "pass at least one of --json-field / --json-pointer / --form-key / --pattern"
        end
        # Compile now, so a regex that cannot compile is refused HERE rather than reported on
        # every export the profile is later used for.
        errs = Redact::Matcher.new(profile).pattern_errors
        abort "gori run redact set: #{errs.join("; ")}" unless errs.empty?

        if global
          Settings.redaction_profiles = Settings.redaction_profiles.reject(&.name.==(name)) << profile
          busy_abort("gori run redact set", "could not write #{Settings.path}") unless Settings.save
          puts "global profile #{name.inspect}: #{redact_rule_counts(profile)}"
          return
        end
        update_project_scope(proj.name, proj.db, "redact set") do |_, scope|
          scope.copy_with(profiles: scope.profiles.reject(&.name.==(name)) << profile)
        end
        puts "project profile #{name.inspect}: #{redact_rule_counts(profile)}"
      end

      private def self.cmd_redact_rm(args : Array(String)) : Nil
        proj = ProjectFlags.new
        global = false
        format = :text
        positional = [] of String
        parser = option_parser("gori run redact rm") do |p|
          p.banner = "Usage: gori run redact rm <name> [options]\n\n" \
                     "Deletes a profile from this project, or from settings.json with --global.\n" \
                     "A built-in profile cannot be deleted; define one of the same name to replace it."
          yes_flag(p)
          project_options(p, proj, "write")
          p.on("--global", "Write settings.json instead of this project") { global = true }
          format_flag(p, [:text, :json], delete_format_help("name")) { |f| format = f }
          p.unknown_args { |before, after| positional = one_positional_list(before, after, "gori run redact rm", "profile name") }
        end
        parser.parse(args)
        abort "gori run redact rm: name the profile\n#{parser}" if positional.empty?
        name = positional.first

        if global
          kept = Settings.redaction_profiles.reject(&.name.==(name))
          not_found_abort("gori run redact rm", "no global profile named #{name.inspect}", format) if kept.size == Settings.redaction_profiles.size
          builtin = Redact::BUILTIN_PROFILES.any?(&.name.==(name))
          redact_rm_refusal(name, nil, Settings.redaction_active, builtin).try { |r| abort "gori run redact rm: #{r}" }
          Settings.redaction_profiles = kept
          busy_abort("gori run redact rm", "could not write #{Settings.path}") unless Settings.save
          puts format == :json ? deleted_json("name", name) : "removed global profile #{name.inspect}"
          return
        end
        update_project_scope(proj.name, proj.db, "redact rm", format) do |_, scope|
          kept = scope.profiles.reject(&.name.==(name))
          if kept.size == scope.profiles.size
            RedactMissing.new("no profile named #{name.inspect} in this project")
          elsif refusal = redact_rm_refusal(name, scope.active, Settings.redaction_active,
                  (Settings.redaction_profiles + Redact::BUILTIN_PROFILES).any?(&.name.==(name)))
            refusal
          else
            scope.copy_with(profiles: kept)
          end
        end
        puts format == :json ? deleted_json("name", name) : "removed project profile #{name.inspect}"
      end
    end
  end
end
