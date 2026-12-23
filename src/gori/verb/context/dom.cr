# The DOM tab: verbs, reopens Gori::Verb::ExecContext (see verb/context.cr).
abstract class Gori::Verb::ExecContext
  abstract def dom_hooks : Nil       # turn the page hooks on or off
  abstract def dom_filter : Nil      # open the list's `/` bar
  abstract def dom_show_all : Nil    # list the writes that matched nothing the page received too
  abstract def dom_open_page : Nil   # the page's flow, in History
  abstract def dom_open_script : Nil # the script's flow, in History
  abstract def dom_issue : Nil       # file the selected row as an Issue
  abstract def dom_copy : Nil
  abstract def dom_delete : Nil
  abstract def dom_clear : Nil
  abstract def dom_row_selected? : Bool
  abstract def dom_events_shown? : Bool # the Events sub-tab is in front
  abstract def dom_page_flow? : Bool    # the page's flow is still in History
  abstract def dom_script_flow? : Bool
  abstract def dom_detail_readable? : Bool # the detail has focus: the gate of its read verbs
end
