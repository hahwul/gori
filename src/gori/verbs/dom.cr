require "../verb"

module Gori
  module Verbs
    # The DOM tab's actions, on both of its sub-tabs.
    def self.register_dom(r : Verb::Registry) : Nil
      selected = ->(ctx : Verb::ExecContext) { ctx.dom_row_selected? }

      # `m`, as Probe's scan mode: the switch of what this tab does to traffic.
      r.register Verb::Definition.new(
        "dom.hooks", "Turn DOM hooks on / off",
        "Add gori's script to HTML pages in scope and record what they write to dangerous sinks",
        Verb::Scope::Dom, [Verb::Chord.new("m")], group: :view, mnemonic: 'm',
        keywords: ["dom invader", "dom xss", "postmessage"]) { |ctx| ctx.dom_hooks; nil }

      r.register Verb::Definition.new(
        "dom.open-page", "Open page flow", "Open the page's captured request in History",
        Verb::Scope::Dom, [Verb::Chord.new("p")], group: :view, mnemonic: 'p',
        available: ->(ctx : Verb::ExecContext) { ctx.dom_page_flow? }) { |ctx| ctx.dom_open_page; nil }

      r.register Verb::Definition.new(
        "dom.open-script", "Open script flow", "Open the captured response of the script that did it",
        Verb::Scope::Dom, [Verb::Chord.new("s")], group: :view, mnemonic: 's',
        available: ->(ctx : Verb::ExecContext) { ctx.dom_script_flow? }) { |ctx| ctx.dom_open_script; nil }

      r.register Verb::Definition.new(
        "dom.filter", "Filter list", "Filter by sink, source, value, script, page or origin",
        Verb::Scope::Dom, [Verb::Chord.new("/")], group: :view, intent: :filter) { |ctx| ctx.dom_filter; nil }

      # `u`, and not the `a` Probe and Params answer: the menu's `a` files an issue here.
      r.register Verb::Definition.new(
        "dom.show-all", "Unmatched writes",
        "Also list the writes whose value matched nothing the page received",
        Verb::Scope::Dom, [Verb::Chord.new("u")], group: :view, intent: :show_all,
        available: ->(ctx : Verb::ExecContext) { ctx.dom_events_shown? }) { |ctx| ctx.dom_show_all; nil }

      r.register Verb::Definition.new(
        "dom.copy", "Copy", "Copy the value, or in the detail the selected text or all of it",
        Verb::Scope::Dom, [Verb::Chord.new("y")], group: :copy, intent: :copy, available: selected) { |ctx| ctx.read_copy; nil }

      r.register Verb::Definition.new(
        "dom.issue", "Add issue", "File the selected row as an Issue, linked to the page's flow",
        Verb::Scope::Dom, [Verb::Chord.new("f", shift: true)], group: :triage, intent: :file_issue,
        available: selected) { |ctx| ctx.dom_issue; nil }

      r.register Verb::Definition.new(
        "dom.delete", "Delete event", "Delete the selected row; it comes back if a page does the same again",
        Verb::Scope::Dom, [Verb::Chord.new("d")], group: :danger, intent: :delete, available: selected) { |ctx| ctx.dom_delete; nil }

      r.register Verb::Definition.new(
        "dom.clear", "Clear DOM events", "Delete every DOM event and listener of this project",
        Verb::Scope::Dom, [Verb::Chord.new("x", shift: true)], group: :wipe, intent: :wipe) { |ctx| ctx.dom_clear; nil }
    end
  end
end
