require "../verb"

module Gori
  module Verbs
    # Verbs for the Discover sub-tab (under Target). Runs are launched from the Sitemap/
    # History space menu ("Discover here") or on a typed URL (`discover.new`); the rest control
    # the current run in the sub-tab.
    def self.register_discover(r : Verb::Registry) : Nil
      # These act on a run or its findings: with the RUNS list empty they were dead rows on the
      # tab's menu. `discover.run` is left ungated on purpose: with no run selected it opens the
      # config popup on a typed URL (`Runner#discover_run`), as `discover.new` always does.
      has_run = ->(ctx : Verb::ExecContext) { ctx.discover_has_run? }
      r.register Verb::Definition.new(
        "discover.run", "Run / re-run", "Start (or re-run) the selected discovery run",
        Verb::Scope::Discover, [Verb::Chord.new("r", ctrl: true)], intent: :run) { |ctx| ctx.discover_run; nil }

      # ^R re-runs the selected row, so with a finished run listed a typed URL needs a key of its own.
      r.register Verb::Definition.new(
        "discover.new", "New run", "Start a discovery run on a URL you type",
        Verb::Scope::Discover, [Verb::Chord.new("n")], intent: :new) { |ctx| ctx.discover_new; nil }

      r.register Verb::Definition.new(
        "discover.stop", "Stop", "Stop the selected discovery run (in-flight requests finish)",
        Verb::Scope::Discover, [Verb::Chord.new("x", ctrl: true)], available: has_run, intent: :stop) { |ctx| ctx.discover_stop; nil }

      # No chord (the RUNS list's own ↑/↓ steps runs; ctrl-p is the command palette's), and
      # palette-only (#1282): stepping runs from the other pane is found by name.
      r.register Verb::Definition.new(
        "discover.prev-run", "Previous run", "Select the run above (the RUNS list's ↑, from either pane)",
        Verb::Scope::Discover, [] of Verb::Chord, available: has_run, menu: :palette) { |ctx| ctx.discover_prev_run; nil }
      r.register Verb::Definition.new(
        "discover.next-run", "Next run", "Select the run below (the RUNS list's ↓, from either pane)",
        Verb::Scope::Discover, [] of Verb::Chord, available: has_run, menu: :palette) { |ctx| ctx.discover_next_run; nil }

      r.register Verb::Definition.new(
        "discover.pause", "Pause / resume", "Pause or resume the running discovery",
        Verb::Scope::Discover, [Verb::Chord.new("p")], available: has_run, mnemonic: 'p') { |ctx| ctx.discover_toggle_pause; nil }

      # `o`/`↵` on a findings row opens the bytes that row was found with, in the same History
      # detail the Sitemap's `o` opens (the run persisted the exchange when it recorded the
      # finding). The `enter` chord only ever arrives from the FINDINGS pane — in the RUNS list
      # ↵ is the drill-in step and the controller consumes it (handle_runs_key).
      r.register Verb::Definition.new(
        "discover.open-flow", "Open flow", "Open the selected finding's captured request/response in History",
        Verb::Scope::Discover, [Verb::Chord.new("o"), Verb::Chord.new("enter")],
        available: has_run, intent: :open, group: :view) { |ctx| ctx.discover_open_flow; nil }

      # `d` clears a finished row from the RUNS list, which is append-only for the session.
      # Never a running one — the controller refuses and says to stop it first.
      r.register Verb::Definition.new(
        "discover.dismiss", "Dismiss run", "Remove the selected finished run from the RUNS list",
        Verb::Scope::Discover, [Verb::Chord.new("d")], available: has_run, mnemonic: 'd') { |ctx| ctx.discover_dismiss; nil }

      r.register Verb::Definition.new(
        "discover.filter", "Filter findings", "Filter the FINDINGS table by status / source / URL",
        Verb::Scope::Discover, [Verb::Chord.new("/")], available: has_run, intent: :filter) { |ctx| ctx.discover_filter; nil }

      r.register Verb::Definition.new(
        "discover.copy", "Copy", "Copy the selected finding's URL",
        Verb::Scope::Discover, [Verb::Chord.new("y")], available: has_run, intent: :copy) { |ctx| ctx.read_copy; nil }

      r.register Verb::Definition.new(
        "discover.to-menu", "Back to sub-tabs", "Move focus up to the Sitemap/Discover strip", Verb::Scope::Discover,
        [Verb::Chord.new("escape")], hidden: true) { |ctx| ctx.focus_pane(:subtabs); nil }
    end
  end
end
