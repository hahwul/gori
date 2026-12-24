# Discover (spider + dir-brute) — verbs, reopens Gori::Verb::ExecContext (see verb/context.cr for
# the full facade and the class-reopening convention this mirrors store/compact.cr).
abstract class Gori::Verb::ExecContext
  abstract def sitemap_discover : Nil      # spider + brute-force the selected host/path
  abstract def history_discover : Nil      # spider + brute-force the selected flow's host
  abstract def discover_run : Nil          # start / re-run the current Discover run
  abstract def discover_new : Nil          # start a run on a typed URL, beside the listed ones
  abstract def discover_stop : Nil         # stop the running Discover run
  abstract def discover_toggle_pause : Nil # pause / resume the running Discover run
  abstract def discover_prev_run : Nil     # select the run above, from either pane
  abstract def discover_next_run : Nil     # select the run below, from either pane
  abstract def discover_dismiss : Nil      # drop the selected FINISHED run's row from the list
  abstract def discover_open_flow : Nil    # open the selected finding's captured request/response
  abstract def goto_discover : Nil         # focus the Target tab's Discover sub-tab
  abstract def discover_filter : Nil       # open the FINDINGS `/` filter bar
  abstract def discover_has_run? : Bool    # the RUNS list is not empty (gates the verbs that act on a run)
end
