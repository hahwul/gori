require "json"
require "../../steps"

module Gori
  module MCP
    class Tools
      # The Steps tab and `gori run steps` for an agent: a flow of several requests, and the same
      # flow with one step left out, repeated, moved or sent as another session slot. The engine
      # is `Steps`; a step is named by its position here, as it is on the CLI.

      @[Tool("list_steps", feature: "steps")]
      private def list_steps(h) : Result
        Result.new(JSON.build do |j|
          j.object do
            j.field("scenarios") { j.array { store.steps_scenarios.each { |s| j.object { Serialize.steps_scenario(j, store, s) } } } }
          end
        end)
      end

      @[Tool("get_steps", feature: "steps")]
      private def get_steps(h) : Result
        scenario = steps_scenario(h)
        return scenario if scenario.is_a?(Result)
        run = nil.as(Store::StepsRun?)
        if present?(h, "run_id")
          run = store.get_steps_run(required_id(h, "run_id"))
          return not_found("scenario #{scenario.id} has no run #{h["run_id"]}") unless run && run.scenario_id == scenario.id
        end
        steps_reply(h, scenario, run) do |j|
          j.field("runs") { j.array { store.steps_runs(scenario.id).each { |r| j.object { Serialize.steps_run(j, r) } } } }
        end
      end

      @[Tool("create_steps", gated: true, agent_action: true, permission: "write", open_world: false, destructive: false, feature: "steps")]
      private def create_steps(h) : Result
        name = required_str(h, "name").strip
        repeaters = id_list_arg(h, "repeater_ids", unique: false)
        flows = id_list_arg(h, "flow_ids", unique: false)
        if repeaters.empty? == flows.empty?
          return err("name the steps with 'repeater_ids' or 'flow_ids', one of the two", "INVALID_ARGUMENT", field: "repeater_ids")
        end
        sessions = steps_sessions(repeaters, flows)
        return sessions if sessions.is_a?(Result)
        id = store.create_steps_scenario(name, sessions)
        return busy("nothing created (store busy or unwritable)") if id == 0
        scenario = store.get_steps_scenario(id) || return not_found("scenario #{id} was deleted meanwhile")
        if bool_arg(h, "skip_each", false)
          refused = steps_add_variants(scenario, [] of {String, Array(String)}, true)
          return refused if refused
        end
        steps_reply(h, scenario)
      end

      @[Tool("update_steps", gated: true, agent_action: true, permission: "write", open_world: false, feature: "steps")]
      private def update_steps(h) : Result
        scenario = steps_scenario(h)
        return scenario if scenario.is_a?(Result)
        # One per call: some renumber the steps others name, and a call refused halfway would have
        # changed something.
        given = STEPS_EDITS.select { |key| present?(h, key) && h[key].raw != false }
        if given.size > 1
          return err("pass one of #{given.join(", ")} per call", "INVALID_ARGUMENT", field: given[1])
        end
        variants = steps_variant_args(h)
        return variants if variants.is_a?(Result)
        refused = steps_edit(h, scenario.id) || steps_drop_variants(h, scenario.id) ||
                  steps_add_variants(scenario, variants, bool_arg(h, "skip_each", false)) || steps_rename(h, scenario.id)
        return refused if refused
        fresh = store.get_steps_scenario(scenario.id) || return not_found("scenario #{scenario.id} was deleted meanwhile")
        steps_reply(h, fresh)
      end

      STEPS_EDITS = %w[add_variants skip_each delete_variant_ids add_repeater_ids remove_step move_step]

      @[Tool("delete_steps", gated: true, agent_action: true, permission: "write", open_world: false, feature: "steps")]
      private def delete_steps(h) : Result
        scenario = steps_scenario(h)
        return scenario if scenario.is_a?(Result)
        return busy("NOT deleted (store busy or unwritable)") unless store.delete_steps_scenario(scenario.id)
        Result.new({"deleted" => true, "id" => scenario.id, "name" => scenario.name}.to_json)
      end

      @[Tool("run_steps", gated: true, agent_action: true, env_refresh: true, permission: "send", feature: "steps")]
      private def run_steps(h) : Result
        scenario = steps_scenario(h)
        return scenario if scenario.is_a?(Result)
        only = present?(h, "variant_ids") ? id_list_arg(h, "variant_ids") : nil
        if missing = only.try(&.find { |v| store.steps_variants(scenario.id).none?(&.id.==(v)) })
          return not_found("scenario #{scenario.id} has no variant #{missing}")
        end
        plan = Steps::Plan.build(store, scenario, steps_slots, only)
        plan.problem.try { |why| return err(why, "INVALID_ARGUMENT", field: "id") }
        if plan.state_changing > 0 && !bool_arg(h, "confirm", false)
          return err("#{plan.confirm_note} Pass confirm:true to send it.", "CONFIRM_REQUIRED", field: "confirm",
            details: JSON.parse({"requests" => plan.requests, "state_changing" => plan.state_changing}.to_json))
        end
        backend = Steps::LiveBackend.new(store, outbound(bool_arg(h, "allow_unscoped", false)), plan,
          surface: Gori::FlowSource::Surface::Mcp, overrides: HostOverrides.load(store),
          # The argument can only make verification stricter than the server's own setting.
          verify: bool_arg(h, "verify", true) && @verify_upstream,
          timeout: bounded_int_arg(h, "timeout_ms", Steps::LiveBackend::DEFAULT_TIMEOUT.total_milliseconds.to_i64,
            min: 100_i64, max: 120_000_i64).milliseconds)
        run, cells = Steps.execute(store, plan, backend, surface: Gori::FlowSource::Surface::Mcp,
          keep_going: bool_arg(h, "keep_going", false), stop: cancel_signal)
        steps_reply(h, scenario, run, cells, is_error: run.requests < plan.requests) do |j|
          j.field "complete", run.requests >= plan.requests
          j.field "saved", run.id > 0
        end
      end

      @[Tool("create_steps_issue", gated: true, agent_action: true, permission: "write", open_world: false, destructive: false, feature: "steps")]
      private def create_steps_issue(h) : Result
        scenario = steps_scenario(h)
        return scenario if scenario.is_a?(Result)
        item = steps_item(scenario.id, required_id(h, "step"))
        return item if item.is_a?(Result)
        text = str(h, "severity")
        bad_severity(text).try { |refused| return refused }
        filed = Steps::Finding.file(store, Steps::Grid.load(store, scenario, steps_slots), required_id(h, "variant_id"), item.id,
          expect: str(h, "expect").presence, title: str(h, "title").presence,
          severity: severity_from(text) || Store::Severity::Info)
        return err(filed, "INVALID_ARGUMENT", field: "step") if filed.is_a?(String)
        Result.new(JSON.build { |j| j.object { Serialize.steps_filed(j, filed) } }, is_error: !filed.problem.nil?)
      end

      private def steps_scenario(h) : Store::StepsScenario | Result
        id = required_id(h, "id")
        store.get_steps_scenario(id) || not_found("no scenario with id #{id} (list_steps has them)")
      end

      private def steps_slots : Array(String)
        fresh_slots.names
      end

      private def steps_item(scenario : Int64, position : Int64) : Store::StepsItem | Result
        items = store.steps_items(scenario)
        items.find(&.position.==(position)) || not_found("no step #{position} (this scenario has #{Gori.plural(items.size, "step")})")
      end

      private def steps_reply(h, scenario : Store::StepsScenario, run : Store::StepsRun? = nil) : Result
        steps_reply(h, scenario, run) { }
      end

      private def steps_reply(h, scenario : Store::StepsScenario, run : Store::StepsRun?,
                              cells : Array(Store::StepsCell)? = nil, is_error : Bool = false, & : JSON::Builder ->) : Result
        matcher = bool_arg(h, "include_sensitive", false) ? nil : Redact::Policy.ambient(store)
        grid = Steps::Grid.load(store, scenario, steps_slots, run, cells)
        Result.new(JSON.build do |j|
          j.object do
            Serialize.steps_grid(j, grid, matcher)
            yield j
          end
        end, is_error: is_error)
      end

      # The sessions named, or new ones made from the flows.
      private def steps_sessions(repeaters : Array(Int64), flows : Array(Int64)) : Array(Int64) | Result
        if missing = repeaters.find { |id| store.get_repeater(id).nil? }
          return not_found("no repeater with id #{missing}, nothing changed")
        end
        return repeaters if flows.empty?
        # `create_repeater`'s gate: a capture can carry a `§v¦exec:…§` too, and each flow becomes
        # a Repeater tab.
        commands = flows_commands(flows)
        return commands if commands.is_a?(Result)
        if commands && (denied = exec_refusal(commands))
          return denied
        end
        made = Steps.sessions_from(store, flows)
        made.is_a?(String) ? err("#{made}, no scenario created", "INVALID_ARGUMENT", field: "flow_ids") : made
      end

      # Every command sessions made from `flows` would hold, or the refusal when a card could not
      # show them all: "Allow once" allows the whole call, the ones cut from the middle too.
      private def flows_commands(flows : Array(Int64)) : String | Result | Nil
        commands = flows.compact_map { |id| flow_commands(id) }.uniq!
        return nil if commands.empty?
        text = commands.join(" ; ")
        if commands.size > 1 && approval_asks.includes?("exec") && approval_command_cut?(text)
          return err("these flows bring #{commands.size} commands, more than one approval card can show — " \
                     "pass fewer flows per call. NOTHING was created.", "INVALID_ARGUMENT", field: "flow_ids")
        end
        text
      end

      private def flow_commands(id : Int64) : String?
        return nil unless detail = store.get_flow(id)
        marker_commands(String.new(Repeater::FlowRequest.build(detail).bytes))
      rescue Gori::Error
        nil # `Steps.sessions_from` says why it cannot be sent again
      end

      # Add, remove or move a step. nil when it went in or none was asked for.
      private def steps_edit(h, scenario : Int64) : Result?
        wrote = if present?(h, "add_repeater_ids")
                  sessions = steps_sessions(id_list_arg(h, "add_repeater_ids", unique: false), [] of Int64)
                  return sessions if sessions.is_a?(Result)
                  store.add_steps_items(scenario, sessions)
                elsif present?(h, "remove_step")
                  item = steps_item(scenario, required_id(h, "remove_step"))
                  return item if item.is_a?(Result)
                  store.remove_steps_item(item.id)
                elsif present?(h, "move_step")
                  from, _, to = required_str(h, "move_step").partition(':')
                  at, position = from.strip.to_i64?, to.strip.to_i?
                  return err("'move_step' is STEP:POSITION, as in \"5:2\"", "INVALID_ARGUMENT", field: "move_step") unless at && position
                  item = steps_item(scenario, at)
                  return item if item.is_a?(Result)
                  store.move_steps_item(item.id, position)
                end
        return if wrote.nil? || wrote.ok?
        wrote.gone? ? not_found("the scenario or step was deleted meanwhile") : busy("steps NOT changed (store busy or unwritable)")
      end

      private def steps_drop_variants(h, scenario : Int64) : Result?
        return unless present?(h, "delete_variant_ids")
        ids = id_list_arg(h, "delete_variant_ids")
        have = store.steps_variants(scenario).map(&.id)
        if missing = ids.find { |id| !have.includes?(id) }
          return not_found("scenario #{scenario} has no variant #{missing}, no variant deleted")
        end
        failed = ids.reject { |id| store.delete_steps_variant(id) }
        busy("variant #{failed.join(", ")} NOT deleted (store busy or unwritable)") unless failed.empty?
      end

      private def steps_rename(h, scenario : Int64) : Result?
        return unless present?(h, "name")
        busy("NOT renamed (store busy or unwritable)") unless store.rename_steps_scenario(scenario, required_str(h, "name").strip)
      end

      # `add_variants` as {name, changes}: each entry one change, or an object that combines some.
      private def steps_variant_args(h) : Array({String, Array(String)}) | Result
        return [] of {String, Array(String)} unless present?(h, "add_variants")
        entries = h["add_variants"].as_a? || [h["add_variants"]]
        entries.map do |entry|
          if text = entry.as_s?
            next {"", [text]}
          end
          changes = entry.as_h?.try { |o| str_list(o, "changes") } || [] of String
          if changes.empty?
            return err("an 'add_variants' entry is a change (#{Steps::EDIT_FORMS}) or {\"name\":…,\"changes\":[…]}",
              "INVALID_ARGUMENT", field: "add_variants")
          end
          {str(entry.as_h, "name").try(&.strip) || "", changes}
        end
      end

      private def steps_add_variants(scenario : Store::StepsScenario, typed : Array({String, Array(String)}), skip_each : Bool) : Result?
        slots = steps_slots
        items = store.steps_items(scenario.id)
        rows = typed.map do |(name, changes)|
          edits = Steps.read_variant(changes, items, slots)
          return err("#{edits}, no variant added", "INVALID_ARGUMENT", field: "add_variants") if edits.is_a?(String)
          {name, edits}
        end
        if skip_each
          rows.concat(Steps.skip_each(Steps::Plan.build(store, scenario, slots).steps, store.steps_variants(scenario.id)))
        end
        return if rows.empty?
        busy("no variant added (store busy or unwritable)") if store.add_steps_variants(scenario.id, rows).empty?
      end

      private def list_steps_tools(j : JSON::Builder) : Nil
        tool j, "list_steps",
          "The project's Steps scenarios. A scenario is a flow of Repeater sessions sent in order, " \
          "tested by sending it again with a step skipped, repeated, moved or sent as another " \
          "session slot: skipped payment, reused coupon, another user's order." { }

        tool j, "get_steps",
          "One scenario: its steps, its variants with their ids, and for each what its newest run " \
          "changed against the normal run (`differs`, `changes`). A difference is a lead to read, " \
          "not a verdict. `run_sends` says what run_steps will send." do |s|
          s.field "id", intprop("scenario id (list_steps)"), required: true
          s.field "run_id", intprop("only this run's results (ids in `runs`)")
          s.field "include_sensitive", boolprop("skip the project's redaction of changed values")
        end

        return unless @allow_actions

        tool j, "create_steps",
          "Make a scenario from Repeater sessions or History flows, in the order given. A step sends " \
          "what its session holds at run time. A value one answer gives a later request (session, " \
          "cart id) is carried by an extract rule (create_extract_rule) and its $BIND.NAME in that " \
          "request (update_repeater)." do |s|
          s.field "name", strprop("scenario name"), required: true
          s.field "repeater_ids", id_list_prop("Repeater sessions, in order; the same id may repeat")
          s.field "flow_ids", id_list_prop("instead: History flows, in order; each becomes a new Repeater session")
          s.field "skip_each", boolprop("also add one variant per step that leaves it out")
        end

        tool j, "update_steps",
          "Change a scenario: `name`, and one of the others per call. A step is named by its position." do |s|
          s.field "id", intprop("scenario id"), required: true
          s.field "name", strprop("new name")
          s.field "add_variants", arrprop("variants to add. Each is one change, \"skip:4\", \"repeat:3:3\" (step 3 three times), " \
                                          "\"move:5:2\" (step 5 second) or \"as:5:bob\" (step 5 as slot bob), " \
                                          "or {\"name\":…,\"changes\":[…]} for several together")
          s.field "skip_each", boolprop("add one variant per step that leaves it out")
          s.field "delete_variant_ids", id_list_prop("variants to delete")
          s.field "add_repeater_ids", id_list_prop("Repeater sessions to append as steps")
          s.field "remove_step", intprop("step to remove; variants that change it stay and are not run")
          s.field "move_step", strprop("STEP:POSITION, as in \"5:2\"")
        end

        tool j, "run_steps",
          "Send the normal flow twice, then every variant, one request at a time, and return get_steps " \
          "for that run. What differs between the two normal runs is not compared. Each pass starts " \
          "without the session the one before logged in to. Refused (CONFIRM_REQUIRED, with the " \
          "count) until confirm:true when a request changes state; when the normal run is answered " \
          "4xx or 5xx the variants are not sent. isError unless `complete`. Sends land in History as `src:steps`." do |s|
          s.field "id", intprop("scenario id"), required: true
          s.field "confirm", boolprop("required when a request changes state")
          s.field "variant_ids", id_list_prop("only these variants (the normal run always goes); splits a long run")
          s.field "keep_going", boolprop("send the variants even when the normal run is refused")
          s.field "allow_unscoped", boolprop("send even outside the project scope; Sandbox and explicit excludes still apply")
          s.field "include_sensitive", boolprop("skip the project's redaction of changed values")
          s.field "verify", boolprop("verify upstream TLS (default true; can only tighten the server's setting)")
          s.field "timeout_ms", intprop("per-request connect + idle timeout, ms (default #{Steps::LiveBackend::DEFAULT_TIMEOUT.total_milliseconds.to_i}, 100-120000)")
        end

        tool j, "create_steps_issue",
          "File one variant's answer as an Issue whose retest sends the variant up to that step " \
          "(run_retest); `no_retest` says why it has none. Read the answer first: file only what you judged to be a flaw." do |s|
          s.field "id", intprop("scenario id"), required: true
          s.field "variant_id", intprop("variant that differs"), required: true
          s.field "step", intprop("position of the step whose answer is wrong"), required: true
          s.field "expect", strprop("what a fixed target answers there: status:403, json:total=90 (default: status:4xx; for a repeat, the normal value)")
          s.field "title", strprop("Issue title")
          s.field "severity", enumprop("default info", SEVERITIES)
        end

        tool j, "delete_steps",
          "Delete a scenario with its variants and runs. Its Repeater sessions and History flows stay." do |s|
          s.field "id", intprop("scenario id"), required: true
        end
      end
    end
  end
end
