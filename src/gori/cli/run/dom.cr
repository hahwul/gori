# `gori run dom`: what hooked pages reported, the headless twin of the DOM tab. Reading only:
# the hooks are turned on by `gori run capture --dom-hooks` or in the tab.
module Gori
  module CLI
    module Run
      DOM_LIMIT          = 100
      DOM_SENSITIVE_HELP = "Print values as recorded, even when redaction is the project's default (`gori run redact default`)"

      @[Subcommand("dom", help: [
        {"dom (events)", "List what hooked pages wrote to innerHTML, document.write and other sinks"},
        {"dom listeners", "List the message listeners they registered, and how each checks the sender's origin"},
        {"dom show <id>", "One event: the value, the call stack and the flows behind it"},
        {"dom delete <id>", "Delete one event"},
        {"dom clear", "Delete every DOM event (needs --yes)"},
      ])]
      private def self.cmd_dom(args : Array(String)) : Nil
        case sub = args.first?
        when "events", "list", "ls" then cmd_dom_list(args[1..], Dom::Kind::Sink)
        when "listeners"            then cmd_dom_list(args[1..], Dom::Kind::Listener)
        when "show"                 then cmd_dom_show(args[1..])
        when "delete", "rm"         then cmd_dom_delete(args[1..])
        when "clear"                then cmd_dom_clear(args[1..])
        else
          if (s = sub) && verb_token?(s)
            usage_abort "gori run dom: unknown subcommand '#{s}' (events, listeners, show, delete, clear)"
          end
          cmd_dom_list(args, Dom::Kind::Sink)
        end
      end

      private def self.cmd_dom_list(args : Array(String), kind : Dom::Kind) : Nil
        proj = ProjectFlags.new
        host = nil.as(String?)
        all = false
        limit = DOM_LIMIT
        include_sensitive = false
        format = :text
        word = kind.sink? ? "events" : "listeners"
        prefix = "gori run dom #{word}"

        parse_no_positionals(args, prefix, "to read one event use `gori run dom show ID`") do |p|
          p.banner = dom_list_banner(kind)
          project_options(p, proj, "read")
          p.on("--host=HOST", "Only pages of this host") { |v| host = once(host, v, "--host") }
          p.on("--all", "Also the writes whose value matched nothing the page received") { all = true } if kind.sink?
          p.on("--limit=N", "Rows to print, last seen first (default #{DOM_LIMIT})") { |v| limit = parse_count(v, "--limit") }
          p.on("--include-sensitive", DOM_SENSITIVE_HELP) { include_sensitive = true }
          format_flag(p, [:text, :json, :jsonl], "Output: text (default) | json | jsonl") { |f| format = f }
        end

        sourced = kind.sink? && !all
        rows, hidden = with_store(resolve_read_project(proj.name, proj.db), read_only: true) do |store|
          rows = dom_redacted(store, store.dom_events(kind, sourced: sourced, host: host, limit: limit), include_sensitive)
          {rows, sourced && rows.empty? ? store.dom_event_count(kind, host: host) : 0_i64}
        end
        case format
        when :json  then puts JSON.build { |j| j.array { rows.each { |e| j.object { MCP::Serialize.dom_event(j, e) } } } }
        when :jsonl then rows.each { |e| puts JSON.build { |j| j.object { MCP::Serialize.dom_event(j, e) } } }
        else
          rows.each { |e| puts Output.dom_event_text(e) }
          puts dom_empty_text(kind, hidden) if rows.empty?
        end
      end

      # The project's default redaction, as MCP `list_dom_events` applies it.
      private def self.dom_redacted(store : Store, rows : Array(Store::DomEvent), include_sensitive : Bool) : Array(Store::DomEvent)
        matcher = include_sensitive ? nil : Redact::Policy.ambient(store)
        matcher ? rows.map { |e| Dom.redact(e, matcher) } : rows
      end

      private def self.dom_list_banner(kind : Dom::Kind) : String
        if kind.sink?
          "Usage: gori run dom [events] [--all] [--host=HOST]\n\n" \
          "List what hooked pages wrote to a dangerous sink (innerHTML, document.write,\n" \
          "script.src, a string setTimeout, …), last seen first: the sink, where the value came\n" \
          "from, the value, the script position, the page and how often it was seen.\n\n" \
          "Only writes whose value was found in the URL, the referrer, window.name or a message\n" \
          "the page received are listed. --all adds the rest. A page can forge these rows, so\n" \
          "confirm one in a browser before reporting it."
        else
          "Usage: gori run dom listeners [--host=HOST]\n\n" \
          "List the `message` listeners hooked pages registered, last seen first: what the\n" \
          "handler does with the sender's origin, the origin of the last message, the script\n" \
          "position, the page and how many messages it was sent.\n\n" \
          "The origin check is read off the handler's own source. \"none seen\" is a lead: the\n" \
          "handler may call another function that checks."
        end
      end

      private def self.dom_empty_text(kind : Dom::Kind, hidden : Int64) : String
        return "no DOM event whose value came from outside the page (--all lists the other #{hidden})" if hidden > 0
        "no DOM #{kind.sink? ? "events" : "message listeners"} recorded. " \
        "Turn the hooks on with `gori run capture --dom-hooks` or in the DOM tab"
      end

      private def self.cmd_dom_show(args : Array(String)) : Nil
        proj = ProjectFlags.new
        include_sensitive = false
        format = :text
        positional = parse_args(args, "gori run dom show") do |p|
          p.banner = "Usage: gori run dom show ID [--include-sensitive] [--format=text|json]\n\n" \
                     "One DOM event: the value (or the listener's code and its last message), the call\n" \
                     "stack, and the captured flows of the page and of the script. A long value is cut\n" \
                     "to about 2000 characters around the part that matched."
          project_options(p, proj, "read")
          p.on("--include-sensitive", DOM_SENSITIVE_HELP) { include_sensitive = true }
          format_flag(p, [:text, :json], "Output: text (default) | json") { |f| format = f }
        end
        id = require_positional_id(positional, "gori run dom show", "id", "gori run dom")
        event, flows = with_store(resolve_read_project(proj.name, proj.db), read_only: true) do |store|
          e = store.dom_event(id) || not_found_abort("gori run dom show", "no DOM event with id #{id}", format, store)
          {dom_redacted(store, [e], include_sensitive).first, store.dom_event_flows(e)}
        end
        if format == :json
          puts JSON.build { |j| j.object { MCP::Serialize.dom_event_detail(j, event, flows[0], flows[1]) } }
        else
          puts Output.dom_event_detail_text(event, flows[0], flows[1])
        end
      end

      private def self.cmd_dom_delete(args : Array(String)) : Nil
        proj = ProjectFlags.new
        format = :text
        positional = parse_args(args, "gori run dom delete") do |p|
          p.banner = "Usage: gori run dom delete ID\n\nDelete one DOM event. It comes back if a hooked page does the same again."
          project_options(p, proj, "update")
          yes_flag(p)
          format_flag(p, [:text, :json], delete_format_help) { |f| format = f }
        end
        id = require_positional_id(positional, "gori run dom delete", "id", "gori run dom")
        with_store(resolve_read_project(proj.name, proj.db)) do |store|
          not_found_abort("gori run dom delete", "no DOM event with id #{id}", format, store) unless store.dom_event(id)
          busy_abort("gori run dom delete", "NOT deleted (project busy or unwritable)", store) unless store.delete_dom_event(id)
          puts format == :json ? deleted_json("id", id) : "DOM event ##{id} deleted."
        end
      end

      private def self.cmd_dom_clear(args : Array(String)) : Nil
        proj = ProjectFlags.new
        yes = false
        format = :text
        parse_no_positionals(args, "gori run dom clear", "this deletes every event. To delete one: `gori run dom delete ID`") do |p|
          p.banner = "Usage: gori run dom clear --yes\n\nDelete every DOM event in the project. This can't be undone."
          project_options(p, proj, "update")
          p.on("-y", "--yes", "Actually do it (required: there is no interactive prompt here)") { yes = true }
          format_flag(p, [:text, :json], delete_format_help("count")) { |f| format = f }
        end
        with_store(resolve_read_project(proj.name, proj.db)) do |store|
          count = Dom::Kind.values.sum { |kind| store.dom_event_count(kind) }
          usage_abort("gori run dom clear: refusing to delete #{Gori.plural(count, "DOM event")} without --yes", "CONFIRM_REQUIRED", store: store) unless yes
          busy_abort("gori run dom clear", "NOT cleared (project busy or unwritable)", store) unless store.clear_dom_events
          puts format == :json ? deleted_count_json(count) : "Deleted #{Gori.plural(count, "DOM event")}."
        end
      end
    end
  end
end
