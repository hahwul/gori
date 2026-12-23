# Opening a captured flow's detail from another tab, and the way back — reopens
# Gori::Tui::Runner (see tui/runner.cr for the event loop, Host facade and overlays).
class Gori::Tui::Runner < Gori::Verb::ExecContext
  # Where a flow detail was opened from, and what closing it puts back. The tab's cursor and
  # its own open item survive on their own, so this is the tab, the focus, and `reopen` for a
  # card that had to close to let the detail up (the links card, the retest card). `issue` is
  # the one open item that does not: filing another issue from the flow takes Issues' detail.
  record DetailOrigin, tab : Symbol, focus : Symbol, label : String, issue : Int64? = nil,
    reopen : Proc(Nil)? = nil

  @detail_origin : DetailOrigin? = nil

  # The one hop every other tab makes to show a flow: drive the History controller, switch to
  # History (the detail's own keys are gated on that tab) and raise the detail overlay. False,
  # with nothing moved, when the flow is gone.
  #
  # From any tab but History the detail is a GUEST there: the crumb names the tab it came
  # from, leaving it returns there, and History's own cursor and follow stay as they were.
  private def show_flow_detail(id : Int64, reopen : Proc(Nil)? = nil) : Bool
    unless @active_tab == :history
      issue = issues_controller.view.detail_issue.try(&.id) if @active_tab == :issues
      origin = DetailOrigin.new(@active_tab, @focus, detail_origin_label(@active_tab), issue, reopen)
    end
    return false unless history_controller.view.open_detail_id(id, @session.store, from: origin.try(&.label))
    goto_tab(:history)
    @overlay = OverlayKind::Detail
    @detail_origin = origin
    true
  end

  # What the crumb calls the place a detail returns to. Target is a shell over four sub-tabs,
  # so its own name would not say which of them comes back.
  private def detail_origin_label(tab : Symbol) : String
    return TargetController::SUBS[target_controller.subtab_index] if tab == :target
    Runner.filing_origin_label(tab)
  end

  # The other half: `HistoryController#leave_detail` has closed a guest detail. Refreshed as an
  # external change rather than an entry, because an entry may reset what the tab was showing
  # (Activity drops the one event a notification opened).
  def return_to_detail_origin : Nil
    origin = @detail_origin
    @detail_origin = nil
    return unless origin
    # The archive tab can empty while the detail is up; History's list is what is left.
    if origin.tab == :evidence && !@evidence_available
      @toast = "Evidence is empty now, so this is History"
      return
    end
    flush_active_tab_edits
    @active_tab = origin.tab
    @focus = origin.focus
    @overlay = OverlayKind::None
    @tabs[@active_tab]?.try(&.on_external_change)
    origin.issue.try do |id|
      view = issues_controller.view
      view.open_by_id(@session.store, id) unless view.detail_issue
    end
    origin.reopen.try(&.call)
  end

  forward leave_detail : Nil, to: history_controller
end
