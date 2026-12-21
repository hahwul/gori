# Param Miner — verbs, reopens Gori::Verb::ExecContext (see verb/context.cr for
# the full facade and the class-reopening convention this mirrors store/compact.cr).
abstract class Gori::Verb::ExecContext
  # param miner (cross-tab seeds open a config popup, then mining runs in background)
  abstract def mine_selected : Nil            # mine History's selected flow (opens the config popup)
  abstract def mine_from_repeater : Nil       # mine the current Repeater request
  abstract def mine_run : Nil                 # re-run mining for the focused Miner session
  abstract def mine_stop : Nil                # stop the running mine
  abstract def miner_duplicate_subtab : Nil   # clone the active miner sub-tab's content into a new sibling
  abstract def mine_reconfigure : Nil         # reopen the config popup on the focused miner session
  abstract def miner_rename_subtab : Nil      # open the rename prompt for the active sub-tab
  abstract def miner_close_subtab : Nil       # close the active sub-tab (confirm-gated)
  abstract def miner_finding_selected? : Bool # a finding is selected in the focused miner session
  abstract def mine_repeater_selected : Nil   # send the selected miner finding to Repeater
  # The selected finding is a header or query parameter, the inputs a cache-poisoning check takes.
  abstract def miner_cache_poisonable? : Bool
  # Check the selected finding for web cache poisoning (#2276). OUTBOUND: a few requests.
  abstract def miner_cache_poisoning : Nil
  # The FINDING pane holds focus — the gate for its row select / copy verbs. A mined parameter's
  # fields are what go into a report, and the pane had no copy at all.
  abstract def miner_detail_readable? : Bool

  # The FINDINGS list holds focus and a finding is under the cursor — the row-copy gate.
  abstract def miner_results_readable? : Bool
  abstract def mine_filter : Nil # open the FINDINGS `/` filter bar
end
