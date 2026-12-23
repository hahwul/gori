require "../../store"
require "../../redact"
require "../../dom/redaction"
require "../serialize"

module Gori
  module MCP
    class Tools
      # What hooked pages reported (the DOM tab, `gori run dom`). Reading only: turning the hooks
      # on changes the pages the operator's browser receives, so no tool here does it.
      DOM_EVENTS_LIMIT = PageLimit.new(50, 500)

      @[Tool("list_dom_events", feature: "dom")]
      private def list_dom_events(h) : Result
        id = int(h, "id")
        return Result.new(id_error(h, "id"), is_error: true) if id.nil? && present?(h, "id")
        matcher = bool_arg(h, "include_sensitive", false) ? nil : Redact::Policy.ambient(store)
        return dom_event_result(id, matcher) if id
        kind = label_arg(h, "kind", Dom::Kind, Dom::Kind::Sink)
        return kind if kind.is_a?(Result)
        pg = page_args(h, DOM_EVENTS_LIMIT)
        host = str(h, "host").try(&.strip).presence
        sourced = kind.sink? && !bool_arg(h, "include_unmatched", false)
        page = store.dom_events(kind, sourced: sourced, host: host, limit: pg.limit, offset: pg.offset)
        parts = fit_rows(page) { |rj, e, _| rj.object { Serialize.dom_event(rj, dom_event_redacted(e, matcher)) } }
        unmatched = sourced ? store.dom_event_count(kind, host: host) - store.dom_event_count(kind, sourced: true, host: host) : 0_i64
        Result.new(JSON.build do |j|
          j.object do
            j.field("events") { raw_rows(j, parts) }
            emit_page(j, pg, parts.size, store.dom_event_count(kind, sourced: sourced, host: host), cut: parts.size < page.size, live: true)
            j.field "unmatched_hidden", unmatched if unmatched > 0
            j.field "note", dom_empty_note(unmatched) if parts.empty? && pg.offset == 0
          end
        end)
      end

      private def dom_event_result(id : Int64, matcher : Redact::Matcher?) : Result
        e = store.dom_event(id) || return not_found("no DOM event with id #{id}")
        page_flow, script_flow = store.dom_event_flows(e)
        Result.new(JSON.build { |j| j.object { Serialize.dom_event_detail(j, dom_event_redacted(e, matcher), page_flow, script_flow) } })
      end

      private def dom_event_redacted(e : Store::DomEvent, matcher : Redact::Matcher?) : Store::DomEvent
        matcher ? Dom.redact(e, matcher) : e
      end

      private def dom_empty_note(unmatched : Int64) : String
        return "every write recorded matched nothing the page received; include_unmatched:true lists them" if unmatched > 0
        "nothing recorded. Pages report only while the operator has the DOM hooks on (the DOM tab, or " \
        "`gori run capture --dom-hooks`), for hosts in scope; no tool turns them on"
      end

      private def list_dom_tools(j : JSON::Builder) : Nil
        tool j, "list_dom_events",
          "What instrumented pages did in the operator's browser: writes to DOM XSS sinks " \
          "(innerHTML, document.write, script.src, string timers) whose value came from the URL, " \
          "referrer, window.name or a message (`from`), or their `message` listeners and how each " \
          "checks the sender's origin. Leads, not findings: a page can forge them, and " \
          "`origin_check` is read off the handler's source. Sends nothing." do |s|
          s.field "id", intprop("one event, with its call stack and the page's and script's flow ids")
          s.field "kind", enumprop("default sink", Dom::Kind.values.map(&.label))
          s.field "host", strprop("only pages of this host (exact)")
          s.field "include_unmatched", boolprop("also writes whose value matched nothing the page received")
          s.field "include_sensitive", boolprop("skip the project's redaction of values, messages and URL fragments")
          s.field "limit", limitprop("rows, last seen first", DOM_EVENTS_LIMIT)
          s.field "offset", intprop("rows to skip (default 0)")
        end
      end
    end
  end
end
