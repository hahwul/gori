# `gori run steps`: a flow of several requests, and the same flow with one step left out,
# repeated, moved or sent as another user. The headless twin of the Steps tab.
require "../../steps"
require "../../mcp/serialize"
require "../../plural"

module Gori
  module CLI
    module Run
      STEPS_VERBS = "list, create, show, update, vary, run, runs, issue, delete"

      @[Subcommand("steps", help: [
        {"steps (list)", "List multi-request scenarios"},
        {"steps create <name>", "Make a scenario from Repeater sessions or History flows, in order"},
        {"steps show <id>", "Its steps, its variants and what the last run found"},
        {"steps update <id>", "Rename it, or add, remove and move steps"},
        {"steps vary <id>", "Add a variant: a step skipped, repeated, moved or sent as another slot"},
        {"steps run <id>", "Send the normal flow twice, then every variant, and report what changed"},
        {"steps runs <id>", "List its kept runs"},
        {"steps issue <id>", "File one variant's answer as an Issue with a retest"},
        {"steps delete <id>", "Delete a scenario, its variants and its runs"},
      ])]
      private def self.cmd_steps(args : Array(String)) : Nil
        case sub = args.first?
        when "list", "ls"   then cmd_steps_list(args[1..])
        when "create"       then cmd_steps_create(args[1..])
        when "show"         then cmd_steps_show(args[1..])
        when "update"       then cmd_steps_update(args[1..])
        when "vary"         then cmd_steps_vary(args[1..])
        when "run"          then cmd_steps_run(args[1..])
        when "runs"         then cmd_steps_runs(args[1..])
        when "issue"        then cmd_steps_issue(args[1..])
        when "delete", "rm" then cmd_steps_delete(args[1..])
        else
          if (s = sub) && verb_token?(s)
            usage_abort "gori run steps: unknown subcommand '#{s}' (#{STEPS_VERBS})"
          end
          cmd_steps_list(args)
        end
      end

      private def self.cmd_steps_list(args : Array(String)) : Nil
        proj = ProjectFlags.new
        format = :text
        parse_no_positionals(args, "gori run steps", "to read one scenario use `gori run steps show ID`") do |p|
          p.banner = "Usage: gori run steps [list]\n\nLists the project's scenarios. A scenario is a list of Repeater sessions sent in order."
          project_options(p, proj, "read")
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end
        with_store(resolve_read_project(proj.name, proj.db), read_only: true) do |store|
          rows = store.steps_scenarios
          if format == :json
            puts(JSON.build { |j| j.array { rows.each { |s| j.object { MCP::Serialize.steps_scenario(j, store, s) } } } })
          elsif rows.empty?
            puts "No scenarios. Make one with `gori run steps create NAME --repeaters=ID,ID,…`."
          else
            rows.each { |s| puts steps_scenario_line(store, s) }
          end
        end
      end

      def self.steps_scenario_line(store : Store, s : Store::StepsScenario) : String
        run = store.steps_runs(s.id, 1).first?
        last = run ? "last run #{LocalTime.format(run.started_at, "%Y-%m-%d %H:%M")}" : "never run"
        "##{s.id}  #{CLI::Output.term_line(s.name)}  #{Gori.plural(store.steps_items(s.id).size, "step")}, " \
        "#{Gori.plural(store.steps_variants(s.id).size, "variant")}, #{last}"
      end

      private def self.cmd_steps_create(args : Array(String)) : Nil
        cmd = "gori run steps create"
        proj = ProjectFlags.new
        repeaters = [] of Int64
        flows = [] of Int64
        format = :text
        name = one_positional(args, cmd, "<name>") do |p|
          p.banner = "Usage: #{cmd} NAME --repeaters=ID,ID,… | --flows=ID,ID,…\n\n" \
                     "The steps are sent in the order given, each on a connection of its own. A step\n" \
                     "sends what its Repeater session holds when the run happens.\n\n" \
                     "A value one step's answer gives the next (a session, a cart id) is carried by an\n" \
                     "extract rule and its $BIND.NAME in the later request (`gori run session`)."
          project_options(p, proj, "update")
          p.on("--repeaters=IDS", "Repeater sessions, in order (ids from `gori run repeater list`)") { |v| repeaters.concat(id_list(v, cmd, "--repeaters")) }
          p.on("--flows=IDS", "History flows, in order; each becomes a new Repeater session") { |v| flows.concat(id_list(v, cmd, "--flows")) }
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end
        usage_abort "#{cmd}: <name> is required" if name.nil? || name.blank?
        usage_abort "#{cmd}: name the steps with --repeaters or --flows, one of the two" if repeaters.empty? == flows.empty?
        with_store(resolve_read_project(proj.name, proj.db)) do |store|
          repeaters = steps_sessions(store, repeaters, flows, cmd)
          id = store.create_steps_scenario(name.strip, repeaters)
          busy_abort(cmd, "nothing created (project busy or unwritable)", store) if id == 0
          steps_print(store, id, format, "Created scenario ##{id} with #{Gori.plural(repeaters.size, "step")}.")
        end
      end

      private def self.id_list(text : String, cmd : String, flag : String) : Array(Int64)
        text.split(',', remove_empty: true).map { |t| parse_id(t.strip, cmd, flag) }
      end

      # The Repeater sessions a scenario takes its steps from, made from flows when it was given those.
      private def self.steps_sessions(store : Store, repeaters : Array(Int64), flows : Array(Int64), cmd : String) : Array(Int64)
        if missing = repeaters.find { |id| store.get_repeater(id).nil? }
          not_found_abort(cmd, "no repeater session ##{missing} (ids from `gori run repeater list`)", store: store)
        end
        return repeaters if flows.empty?
        made = Gori::Steps.sessions_from(store, flows)
        abort_closing(store, "#{cmd}: #{made}") if made.is_a?(String)
        repeaters + made
      end

      private def self.steps_scenario!(store : Store, id : Int64, cmd : String) : Store::StepsScenario
        store.get_steps_scenario(id) || not_found_abort(cmd, "no scenario with id #{id} (list them with `gori run steps`)", store: store)
      end

      private def self.steps_slots : Array(String)
        Env.layer.as?(Gori::Bindings).try(&.slots).try(&.names) || [] of String
      end

      private def self.cmd_steps_show(args : Array(String)) : Nil
        cmd = "gori run steps show"
        proj = ProjectFlags.new
        run_id = nil.as(Int64?)
        include_sensitive = false
        format = :text
        positional = parse_args(args, cmd) do |p|
          p.banner = "Usage: #{cmd} ID [--run=N]\n\nThe steps and variants, and for each variant what its newest kept run changed."
          project_options(p, proj, "read")
          p.on("--run=N", "Show one run (ids from `gori run steps runs`)") { |v| run_id = parse_id(v, cmd, "--run") }
          p.on("--include-sensitive", "Print changed values as recorded, even when redaction is the project's default") { include_sensitive = true }
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end
        id = require_positional_id(positional, cmd, "id", cmd)
        with_store(resolve_read_project(proj.name, proj.db), read_only: true) do |store|
          scenario = steps_scenario!(store, id, cmd)
          run = run_id.try do |n|
            found = store.get_steps_run(n)
            not_found_abort(cmd, "scenario ##{id} has no run ##{n}", store: store) unless found && found.scenario_id == id
            found
          end
          steps_report(Gori::Steps::Grid.load(store, scenario, steps_slots, run), format, steps_matcher(store, include_sensitive))
        end
      end

      private def self.steps_matcher(store : Store, include_sensitive : Bool) : Redact::Matcher?
        include_sensitive ? nil : Redact::Policy.ambient(store)
      end

      private def self.steps_print(store : Store, id : Int64, format : Symbol, said : String) : Nil
        scenario = store.get_steps_scenario(id) || return
        grid = Gori::Steps::Grid.load(store, scenario, steps_slots)
        puts said unless format == :json
        steps_report(grid, format, steps_matcher(store, false))
      end

      private def self.steps_report(grid : Gori::Steps::Grid, format : Symbol, matcher : Redact::Matcher?) : Nil
        if format == :json
          puts(JSON.build { |j| j.object { MCP::Serialize.steps_grid(j, grid, matcher) } })
        else
          puts steps_grid_text(grid, matcher)
        end
      end

      # The grid as a table, then every difference under it.
      def self.steps_grid_text(grid : Gori::Steps::Grid, matcher : Redact::Matcher? = nil) : String
        shown = grid.columns.select(&.run)
        String.build do |io|
          io << '#' << grid.plan.scenario.id << ' ' << CLI::Output.term_line(grid.plan.scenario.name) << "\n\n"
          rows = [["#", "STEP", "REQUEST", "SETS"] + shown.map { |c| CLI::Output.term_line(c.label) }]
          grid.plan.steps.each { |s| rows << steps_row(grid, shown, s) }
          widths = rows.transpose.map { |column| column.max_of { |t| CLI::Output.cell_width(t) } }
          rows.each { |row| io << row.map_with_index { |t, i| CLI::Output.pad_cell(t, widths[i] + 2) }.join.rstrip << '\n' }
          grid.plan.steps.each { |s| s.problem.try { |why| io << "\nstep " << s.item.position << " cannot be sent: " << CLI::Output.term_line(why) << '\n' } }
          steps_variant_lines(io, grid)
          shown.each { |c| steps_changes(io, grid, c, matcher) }
          steps_run_notes(io, grid, shown)
        end.rstrip
      end

      private def self.steps_row(grid : Gori::Steps::Grid, shown : Array(Gori::Steps::Grid::Column), s : Gori::Steps::Step) : Array(String)
        path = Issues::Export.one_line(URI.parse(s.url).path.presence || "/") rescue s.url
        [s.item.position.to_s, CLI::Output.term_line(s.label), CLI::Output.term_line("#{s.method} #{path}"), grid.sets(s.id).join(' ')] +
          shown.map { |c| grid.mark(c, s.id).to_s }
      end

      private def self.steps_variant_lines(io : IO, grid : Gori::Steps::Grid) : Nil
        return if grid.plan.passes.empty?
        io << "\nVariants\n"
        grid.columns.reject(&.base?).each do |c|
          io << "  [" << c.id << "] " << CLI::Output.term_line(c.label)
          if why = c.problem
            io << "  (not run: " << CLI::Output.term_line(why) << ')'
          elsif c.run.nil?
            io << "  (never run)"
          end
          io << '\n'
        end
      end

      private def self.steps_changes(io : IO, grid : Gori::Steps::Grid, column : Gori::Steps::Grid::Column, matcher : Redact::Matcher?) : Nil
        grid.plan.steps.each do |s|
          cells = column.cells(s.id)
          last = cells.last? || next
          next if last.changed == 0 && last.detail.nil?
          last = Gori::Steps.redact(last, matcher) if matcher
          io << '\n' << CLI::Output.term_line(s.label) << " · " << CLI::Output.term_line(column.label)
          last.flow_id.try { |f| io << "  flow #" << f }
          io << '\n'
          Gori::Steps.detail_rows([last]).each { |(sign, text)| io << "  " << sign << ' ' << CLI::Output.term_line(text) << '\n' }
        end
      end

      private def self.steps_run_notes(io : IO, grid : Gori::Steps::Grid, shown : Array(Gori::Steps::Grid::Column)) : Nil
        ignored = grid.plan.steps.compact_map { |s| (names = grid.ignored(s.id)).empty? ? nil : "#{s.label}: #{names.join(", ")}" }
        io << "\nDifferent on every normal run, so not compared: " << CLI::Output.term_line(ignored.join("; ")) << '\n' unless ignored.empty?
        shown.compact_map(&.run).uniq!(&.id).each do |run|
          io << "\nrun #" << run.id << "  " << LocalTime.format(run.started_at, "%Y-%m-%d %H:%M:%S") << "  " << Gori.plural(run.requests, "request")
          run.note.try { |n| io << "  " << CLI::Output.term_line(n) }
          io << "  (the steps changed since)" if run.started_at < grid.plan.scenario.changed_at
          io << '\n'
        end
      end

      private def self.cmd_steps_update(args : Array(String)) : Nil
        cmd = "gori run steps update"
        proj = ProjectFlags.new
        name = nil.as(String?)
        add = [] of Int64
        remove = nil.as(Int32?)
        move = nil.as({Int32, Int32}?)
        format = :text
        positional = parse_args(args, cmd) do |p|
          p.banner = "Usage: #{cmd} ID [--name=NAME] [--add=REPEATER,…] [--remove=STEP] [--move=STEP:POSITION]\n\n" \
                     "STEP is the step's position. One of --add, --remove and --move at a time."
          project_options(p, proj, "update")
          p.on("--name=NAME", "Rename the scenario") { |v| name = v.strip }
          p.on("--add=IDS", "Append these Repeater sessions as steps") { |v| add.concat(id_list(v, cmd, "--add")) }
          p.on("--remove=STEP", "Remove one step; variants that change it stay and are not run") { |v| remove = parse_count(v, "--remove") }
          p.on("--move=STEP:POSITION", "Move one step") { |v| move = steps_pair(v, cmd, "--move") }
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end
        id = require_positional_id(positional, cmd, "id", cmd)
        changes = [!add.empty?, !remove.nil?, !move.nil?].count(true)
        usage_abort "#{cmd}: --add, --remove and --move renumber the steps; give one at a time" if changes > 1
        usage_abort "#{cmd}: nothing to change" if changes == 0 && name.nil?
        name.try { |n| usage_abort "#{cmd}: --name is empty" if n.empty? }
        with_store(resolve_read_project(proj.name, proj.db)) do |store|
          steps_scenario!(store, id, cmd)
          items = store.steps_items(id)
          wrote = [] of Store::StepsWrite
          wrote << store.add_steps_items(id, steps_sessions(store, add, [] of Int64, cmd)) unless add.empty?
          remove.try { |n| wrote << store.remove_steps_item(steps_item!(store, items, n, cmd).id) }
          move.try { |(n, to)| wrote << store.move_steps_item(steps_item!(store, items, n, cmd).id, to) }
          name.try { |n| wrote << (store.rename_steps_scenario(id, n) ? Store::StepsWrite::Ok : Store::StepsWrite::Busy) }
          not_found_abort(cmd, "the scenario or step was deleted meanwhile", store: store) if wrote.any?(&.gone?)
          busy_abort(cmd, "not saved (project busy or unwritable)", store) if wrote.any?(&.busy?)
          steps_print(store, id, format, "Updated scenario ##{id}.")
        end
      end

      private def self.steps_pair(text : String, cmd : String, flag : String) : {Int32, Int32}
        a, _, b = text.partition(':')
        {parse_count(a, flag), parse_count(b, flag)}
      end

      private def self.steps_item!(store : Store, items : Array(Store::StepsItem), position : Int32, cmd : String) : Store::StepsItem
        items.find(&.position.==(position)) || not_found_abort(cmd, "no step #{position} (this scenario has #{Gori.plural(items.size, "step")})", store: store)
      end

      private def self.cmd_steps_vary(args : Array(String)) : Nil
        cmd = "gori run steps vary"
        proj = ProjectFlags.new
        texts = [] of String
        name = ""
        each_skip = false
        delete = nil.as(Int64?)
        format = :text
        positional = parse_args(args, cmd) do |p|
          p.banner = "Usage: #{cmd} ID --skip=STEP | --repeat=STEP:TIMES | --move=STEP:POSITION | --as=STEP:SLOT [--name=NAME]\n" \
                     "       #{cmd} ID --skip-each\n" \
                     "       #{cmd} ID --delete=VARIANT\n\n" \
                     "Adds one variant: the scenario with those changes, all of them together. STEP is\n" \
                     "the step's position."
          project_options(p, proj, "update")
          p.on("--skip=STEP", "Leave a step out") { |v| texts << "skip:#{v}" }
          p.on("--repeat=STEP:TIMES", "Send a step several times in a row (2 to #{Gori::Steps::Edit::MAX_REPEAT})") { |v| texts << "repeat:#{v}" }
          p.on("--move=STEP:POSITION", "Send a step at another position") { |v| texts << "move:#{v}" }
          p.on("--as=STEP:SLOT", "Send a step as another session slot (`gori run session`)") { |v| texts << "as:#{v}" }
          p.on("--name=NAME", "The variant's name (default: what it changes)") { |v| name = v.strip }
          p.on("--skip-each", "Add one variant per step that leaves it out") { each_skip = true }
          p.on("--delete=VARIANT", "Delete a variant (ids in brackets in `steps show`)") { |v| delete = parse_id(v, cmd, "--delete") }
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end
        id = require_positional_id(positional, cmd, "id", cmd)
        usage_abort "#{cmd}: give the variant's changes, --skip-each or --delete, one of the three" unless [!texts.empty?, each_skip, !delete.nil?].one?
        with_store(resolve_read_project(proj.name, proj.db)) do |store|
          scenario = steps_scenario!(store, id, cmd)
          said = if gone = delete
                   steps_delete_variant(store, id, gone, cmd)
                 else
                   steps_add_variants(store, scenario, each_skip ? nil : {name, texts}, cmd)
                 end
          steps_print(store, id, format, said)
        end
      end

      private def self.steps_delete_variant(store : Store, id : Int64, variant : Int64, cmd : String) : String
        unless store.steps_variants(id).any?(&.id.==(variant))
          not_found_abort(cmd, "scenario ##{id} has no variant #{variant}", store: store)
        end
        busy_abort(cmd, "NOT deleted (project busy or unwritable)", store) unless store.delete_steps_variant(variant)
        "Deleted variant #{variant}."
      end

      # One variant from its changes, or one per step when `typed` is nil.
      private def self.steps_add_variants(store : Store, scenario : Store::StepsScenario, typed : {String, Array(String)}?, cmd : String) : String
        if typed
          edits = Gori::Steps.read_variant(typed[1], store.steps_items(scenario.id), steps_slots)
          abort_closing(store, "#{cmd}: #{edits}") if edits.is_a?(String)
          rows = [{typed[0], edits}]
        else
          rows = Gori::Steps.skip_each(Gori::Steps::Plan.build(store, scenario, steps_slots).steps, store.steps_variants(scenario.id))
          return "Every step already has a variant that skips it." if rows.empty?
        end
        ids = store.add_steps_variants(scenario.id, rows)
        busy_abort(cmd, "nothing added (project busy or unwritable)", store) if ids.empty?
        "Added #{Gori.plural(ids.size, "variant")}."
      end

      private def self.cmd_steps_run(args : Array(String)) : Nil
        cmd = "gori run steps run"
        proj = ProjectFlags.new
        only = nil.as(Array(Int64)?)
        yes = keep_going = allow_unscoped = insecure = include_sensitive = false
        slot = nil.as(String?)
        timeout = Gori::Steps::LiveBackend::DEFAULT_TIMEOUT
        format = :text
        positional = parse_args(args, cmd) do |p|
          p.banner = "Usage: #{cmd} ID --yes\n\n" \
                     "Sends the normal flow twice, then each variant, one request at a time, and compares\n" \
                     "every answer with the normal run's. Values that differ between the two normal runs\n" \
                     "are left out. A difference is a lead to read, not a verdict.\n\n" \
                     "Every pass starts without the session the pass before it logged in to. Sends are\n" \
                     "recorded in History as `src:steps`. Without --yes it prints the number of requests\n" \
                     "and sends nothing.\n\n" \
                     "Exit code: 0 when every request went out, whatever differed; 1 otherwise."
          project_options(p, proj, "run in")
          p.on("-y", "--yes", "Send it") { yes = true }
          p.on("--variants=IDS", "Only these variants (the normal run always goes)") { |v| only = id_list(v, cmd, "--variants") }
          p.on("--keep-going", "Send the variants even when the normal run is refused (4xx or 5xx)") { keep_going = true }
          p.on("--slot=NAME", "Send the flow as this session slot; a variant's own slot still wins for its step") { |v| slot = v.strip }
          p.on("--allow-unscoped", "Send even if a target is outside the project scope (Sandbox/exclude still apply)") { allow_unscoped = true }
          p.on("-k", "--insecure-upstream", "Do not verify the upstream TLS certificate") { insecure = true }
          p.on("--timeout=SEC", "Per-step connect + idle timeout (seconds, default #{timeout.total_seconds.to_i})") { |v| timeout = parse_count(v, "--timeout").seconds }
          p.on("--include-sensitive", "Print changed values as recorded, even when redaction is the project's default") { include_sensitive = true }
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end
        id = require_positional_id(positional, cmd, "id", cmd)
        refresh_verify_upstream(!insecure)
        # Resolved once: a run is long, and "the most recent project" may be another one by its end.
        project = resolve_read_project(proj.name, proj.db)
        complete = with_store(project, long_running: true) do |store|
          scenario = steps_scenario!(store, id, cmd)
          plan = steps_plan!(store, scenario, only, cmd)
          unless yes
            usage_abort("#{cmd}: #{CLI::Output.term_safe(plan.confirm_note)}\n#{cmd}: refusing without --yes", "CONFIRM_REQUIRED", store: store)
          end
          activate_slot(slot, cmd)
          backend = Gori::Steps::LiveBackend.new(store, project_outbound(project, allow_unscoped), plan,
            surface: Gori::FlowSource::Surface::Cli, overrides: Gori::HostOverrides.load(store), verify: !insecure, timeout: timeout)
          run, cells = Gori::Steps.execute(store, plan, backend, surface: Gori::FlowSource::Surface::Cli, keep_going: keep_going)
          report_unbound_slot_overlay(cmd)
          STDERR.puts "#{cmd}: the results were not saved (project busy or unwritable)" if run.id == 0
          grid = Gori::Steps::Grid.load(store, scenario, steps_slots, run, cells)
          steps_report(grid, format, steps_matcher(store, include_sensitive))
          run.id > 0 && run.requests >= plan.requests
        end
        # After the store closed: `exit` does not unwind.
        exit(complete ? 0 : 1)
      end

      private def self.steps_plan!(store : Store, scenario : Store::StepsScenario, only : Array(Int64)?, cmd : String) : Gori::Steps::Plan
        if missing = only.try(&.find { |v| store.steps_variants(scenario.id).none?(&.id.==(v)) })
          not_found_abort(cmd, "scenario ##{scenario.id} has no variant #{missing}", store: store)
        end
        plan = Gori::Steps::Plan.build(store, scenario, steps_slots, only)
        plan.problem.try { |why| abort_closing(store, "#{cmd}: #{CLI::Output.term_line(why)}") }
        plan.passes.each { |p| p.problem.try { |why| STDERR.puts "#{cmd}: skipping variant #{p.id} (#{CLI::Output.term_line(p.label)}): #{CLI::Output.term_line(why)}" } }
        plan
      end

      private def self.cmd_steps_runs(args : Array(String)) : Nil
        cmd = "gori run steps runs"
        proj = ProjectFlags.new
        delete = nil.as(Int64?)
        format = :text
        positional = parse_args(args, cmd) do |p|
          p.banner = "Usage: #{cmd} ID\n\nThe newest #{Store::STEPS_RUNS_KEPT} runs are kept. Read one with `gori run steps show ID --run=N`."
          project_options(p, proj, "read")
          p.on("--delete=RUN", "Delete one run's results; its History flows stay") { |v| delete = parse_id(v, cmd, "--delete") }
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end
        id = require_positional_id(positional, cmd, "id", cmd)
        with_store(resolve_read_project(proj.name, proj.db), read_only: delete.nil?) do |store|
          steps_scenario!(store, id, cmd)
          runs = store.steps_runs(id)
          if gone = delete
            not_found_abort(cmd, "scenario ##{id} has no run ##{gone}", store: store) if runs.none?(&.id.==(gone))
            busy_abort(cmd, "NOT deleted (project busy or unwritable)", store) unless store.delete_steps_run(gone)
            puts format == :json ? deleted_json("id", gone) : "Deleted run ##{gone}."
          elsif format == :json
            puts(JSON.build { |j| j.array { runs.each { |r| j.object { MCP::Serialize.steps_run(j, r) } } } })
          else
            runs.each { |r| puts "##{r.id}  #{LocalTime.format(r.started_at, "%Y-%m-%d %H:%M:%S")}  #{Gori.plural(r.requests, "request")}  #{CLI::Output.term_line(r.note || "")}".rstrip }
            puts "Never run." if runs.empty?
          end
        end
      end

      private def self.cmd_steps_issue(args : Array(String)) : Nil
        cmd = "gori run steps issue"
        proj = ProjectFlags.new
        variant = nil.as(Int64?)
        position = nil.as(Int32?)
        expect = title = nil.as(String?)
        severity = Store::Severity::Info
        format = :text
        positional = parse_args(args, cmd) do |p|
          p.banner = "Usage: #{cmd} ID --variant=V --step=N [--expect=EXPR] [--title=TEXT] [--severity=LEVEL]\n\n" \
                     "Files what a variant answered at one step as an Issue. Its retest sends the variant\n" \
                     "up to that step and expects the answer a fixed target gives (`gori run retest run\n" \
                     "--issue=…`). A variant that sends as another slot, or without a session the flow logs\n" \
                     "in to, is filed without a retest: one could not send the same requests.\n\n" \
                     "Without --expect: a repeated step expects the normal run's value, any other change\n" \
                     "expects a refusal (status:4xx)."
          project_options(p, proj, "update")
          p.on("--variant=V", "The variant's id, in brackets in `steps show`") { |v| variant = parse_id(v, cmd, "--variant") }
          p.on("--step=N", "The step whose answer is wrong, by position") { |v| position = parse_count(v, "--step") }
          p.on("--expect=EXPR", "What a fixed target answers there, as `gori run retest add --assert` takes it") { |v| expect = v }
          p.on("--title=TEXT", "The Issue's title") { |v| title = v.strip }
          p.on("--severity=LEVEL", "info (default) | low | medium | high | critical") { |v| severity = Store::Severity.parse?(v) || usage_abort("#{cmd}: invalid --severity #{v.inspect}") }
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end
        id = require_positional_id(positional, cmd, "id", cmd)
        v, n = variant, position
        usage_abort "#{cmd}: --variant and --step are required" unless v && n
        with_store(resolve_read_project(proj.name, proj.db)) do |store|
          scenario = steps_scenario!(store, id, cmd)
          grid = Gori::Steps::Grid.load(store, scenario, steps_slots)
          item = steps_item!(store, store.steps_items(id), n, cmd)
          filed = Gori::Steps::Finding.file(store, grid, v, item.id, expect: expect, title: title.presence, severity: severity)
          abort_closing(store, "#{cmd}: #{CLI::Output.term_line(filed)}") if filed.is_a?(String)
          if format == :json
            puts(JSON.build { |j| j.object { MCP::Serialize.steps_filed(j, filed) } })
          else
            told = filed.no_retest.try { |why| "without a retest: #{CLI::Output.term_line(why)}" }
            puts "Issue ##{filed.issue} filed #{told || "with #{Gori.plural(filed.steps, "retest step")}, expecting #{CLI::Output.term_line(filed.expect)}"}."
          end
          filed.problem.try { |why| busy_abort(cmd, "issue ##{filed.issue} was filed, but #{why}", store) }
        end
      end

      private def self.cmd_steps_delete(args : Array(String)) : Nil
        cmd = "gori run steps delete"
        proj = ProjectFlags.new
        format = :text
        positional = parse_args(args, cmd) do |p|
          p.banner = "Usage: #{cmd} ID\n\nDeletes the scenario, its variants and its runs. Its Repeater sessions and History flows stay."
          yes_flag(p)
          project_options(p, proj, "update")
          format_flag(p, [:text, :json], delete_format_help) { |f| format = f }
        end
        id = require_positional_id(positional, cmd, "id", cmd)
        with_store(resolve_read_project(proj.name, proj.db)) do |store|
          scenario = steps_scenario!(store, id, cmd)
          busy_abort(cmd, "NOT deleted (project busy or unwritable)", store) unless store.delete_steps_scenario(id)
          puts format == :json ? deleted_json("id", id) : "Deleted scenario ##{id} (#{CLI::Output.term_line(scenario.name)})."
        end
      end
    end
  end
end
