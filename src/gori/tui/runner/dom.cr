# The DOM tab: ExecContext verb implementations, reopens Gori::Tui::Runner (see tui/runner.cr).
class Gori::Tui::Runner < Gori::Verb::ExecContext
  forward dom_hooks : Nil,
    dom_filter : Nil,
    dom_show_all : Nil,
    dom_copy : Nil,
    dom_delete : Nil,
    dom_detail_readable? : Bool,
    to: dom_controller

  def dom_open_page : Nil
    dom_controller.view.flows[0].try { |id| open_flow_detail(id, "that page is no longer in History") }
  end

  def dom_open_script : Nil
    dom_controller.view.flows[1].try { |id| open_flow_detail(id, "that script is no longer in History") }
  end

  def dom_row_selected? : Bool
    !dom_controller.view.selected.nil?
  end

  def dom_events_shown? : Bool
    dom_controller.events_sub?
  end

  def dom_page_flow? : Bool
    !dom_controller.view.flows[0].nil?
  end

  def dom_script_flow? : Bool
    !dom_controller.view.flows[1].nil?
  end

  # Medium, the form's own default: a value reached a sink, and whether it runs is not known.
  def dom_issue : Nil
    unless draft = dom_controller.issue_draft
      @toast = "no DOM event selected"
      return
    end
    flow = draft.flow
    open_issue_form(IssueForm.new(draft.title, draft.host, flow, notes: draft.notes,
      link_ref: flow ? {Store::LinkRefKind::Flow, flow} : nil))
  end

  def dom_clear : Nil
    count = Dom::Kind.values.sum { |kind| @session.store.dom_event_count(kind) }
    if count == 0
      @toast = "no DOM events to clear"
      return
    end
    confirm("CLEAR DOM EVENTS", "Delete #{Gori.plural(count, "DOM event")} of this project? This can't be undone.",
      confirm_label: "clear") do
      ok = @session.store.clear_dom_events
      dom_controller.reload
      @toast = ok ? "DOM events cleared" : "DOM events NOT cleared (project busy)"
    end
  end

  # On the bar only while the hooks change pages, like Authorize's passive replay.
  private def dom_chip_label : String
    @session.dom.active? ? "dom:hooks" : ""
  end
end
