require "../verb"

module Gori
  module Verbs
    def self.register_authorize(r : Verb::Registry) : Nil
      queued = ->(ctx : Verb::ExecContext) { ctx.current_tab == :authorize && ctx.authorize_has_target? }
      # The run verbs go quiet while a run is in flight — one batch at a time, and the menu
      # should not offer a second one that would only be refused.
      idle = ->(ctx : Verb::ExecContext) {
        ctx.current_tab == :authorize && ctx.authorize_has_target? && !ctx.authorize_running?
      }
      # Every hand-off acts on the selected identity's result, in the list and in an opened one.
      result = ->(ctx : Verb::ExecContext) { ctx.current_tab == :authorize && ctx.authorize_result_selected? }
      busy = ->(ctx : Verb::ExecContext) { ctx.current_tab == :authorize && ctx.authorize_running? }

      # ^R / ^X are what every other workbench binds run / stop to (fuzz, mine, sequence,
      # discover), and they are free here because each is gated to its own tab.
      r.register Verb::Definition.new(
        "authorize.run", "Run pending",
        "Replay every queued request that has no result yet (never run, or the send failed)",
        Verb::Scope::Authorize, [Verb::Chord.new("r", ctrl: true)],
        available: idle, intent: :run) { |ctx| ctx.authorize_run; nil }

      # ⇧R against ^R mirrors Intercept's `f` / `⇧F` pair: the working set vs everything.
      # `Chord.new("r", shift: true)`, never `Chord.new("R")` — the latter never fires.
      r.register Verb::Definition.new(
        "authorize.run-all", "Run all",
        "Replay every queued request, re-sending the ones that already have a result",
        Verb::Scope::Authorize, [Verb::Chord.new("r", shift: true)],
        available: idle, mnemonic: 'A') { |ctx| ctx.authorize_run_all; nil }

      # `t` for "this", NOT Enter: `Verb::Reserved` holds Enter for activate/open across the
      # whole app, and a run is not an open. (Enter would also be exempt from the reserved
      # check only by carrying a second chord, which is not a reason to add one.)
      r.register Verb::Definition.new(
        "authorize.run-one", "Run this request",
        "Replay only the selected request under each identity",
        Verb::Scope::Authorize, [Verb::Chord.new("t")],
        available: idle, mnemonic: 't') { |ctx| ctx.authorize_run_one; nil }

      r.register Verb::Definition.new(
        "authorize.stop", "Stop",
        "Stop the run — no further identity is sent once the current one returns",
        Verb::Scope::Authorize, [Verb::Chord.new("x", ctrl: true)],
        available: busy, intent: :stop) { |ctx| ctx.authorize_stop; nil }

      # Available even with an empty queue: configuring who you are is what you do BEFORE
      # sending anything here. Only a live run locks it.
      r.register Verb::Definition.new(
        "authorize.identities", "Identities",
        "Edit the identities every request is replayed under (saved with the project)",
        Verb::Scope::Authorize, [Verb::Chord.new("i")],
        available: ->(ctx : Verb::ExecContext) { ctx.current_tab == :authorize && !ctx.authorize_running? },
        mnemonic: 'i') { |ctx| ctx.authorize_identities; nil }

      # No bare chord: it opens a form that sends, so the menu is the deliberate way in.
      r.register Verb::Definition.new(
        "authorize.object-ids", "Test object ids…",
        "Ask for each identity's object id as every other identity (IDOR)",
        Verb::Scope::Authorize, available: idle, mnemonic: 'o',
        keywords: ["idor", "bola", "object id"]) { |ctx| ctx.authorize_object_ids; nil }

      # OFF by default and reachable only here. Passive replay is the one control in this tab
      # that sends without a keypress per request, so it gets an explicit switch rather than
      # riding on some other action.
      r.register Verb::Definition.new(
        "authorize.passive", "Passive replay",
        "Replay authenticated GETs under each identity as they are captured (off by default)",
        Verb::Scope::Authorize, [Verb::Chord.new("p")],
        available: ->(ctx : Verb::ExecContext) { ctx.current_tab == :authorize },
        mnemonic: 'p') { |ctx| ctx.authorize_toggle_passive; nil }

      # Not `pinned:` as Send to Repeater is elsewhere: `r` runs this tab and `⇧R` runs all of it.
      r.register Verb::Definition.new(
        "authorize.repeater", "Send to Repeater", "Open the selected identity's request in Repeater",
        Verb::Scope::Authorize, available: result, intent: :to_repeater, group: :send) { |ctx| ctx.authorize_to_repeater; nil }

      r.register Verb::Definition.new(
        "authorize.fuzzer", "Send to Fuzzer", "Open the selected identity's request in Fuzzer",
        Verb::Scope::Authorize, available: result, intent: :to_fuzzer, group: :send,
        keywords: ["send to intruder", "send to automate"]) { |ctx| ctx.authorize_to_fuzzer; nil }

      r.register Verb::Definition.new(
        "authorize.comparer", "Send to Comparer",
        "Compare the selected identity's response with the baseline's",
        Verb::Scope::Authorize, available: result, intent: :to_comparer, group: :send) { |ctx| ctx.authorize_to_comparer; nil }

      r.register Verb::Definition.new(
        "authorize.issue", "Add issue",
        "File an issue about the selected identity's result, with its request and the baseline's as evidence",
        Verb::Scope::Authorize, [Verb::Chord.new("f", shift: true)],
        available: result, intent: :file_issue, keywords: ["new issue"]) { |ctx| ctx.authorize_issue; nil }

      r.register Verb::Definition.new(
        "authorize.filter", "Filter requests", "Filter the queue by method / host / path / verdict",
        Verb::Scope::Authorize, [Verb::Chord.new("/")], available: queued, intent: :filter) { |ctx| ctx.authorize_filter; nil }

      r.register Verb::Definition.new(
        "authorize.copy", "Copy", "Copy the selected request as `METHOD host/path`, or in an opened result the selected text or the whole message",
        Verb::Scope::Authorize, [Verb::Chord.new("y")], available: queued, intent: :copy) { |ctx| ctx.read_copy; nil }

      r.register Verb::Definition.new(
        "authorize.remove", "Remove request", "Drop the selected request from the queue",
        Verb::Scope::Authorize, [Verb::Chord.new("d")],
        available: queued, intent: :delete, group: :danger) { |ctx| ctx.authorize_remove; nil }

      # ⇧X + the menu key 'X', the house shape for "wipe this tab" — `history.clear`,
      # `probe.clear`, `activity.clear` and `issues.clear` answer the same chord, each gated to
      # its own scope. Bare `x` is bound nowhere in Authorize, so the shifted key has no unmodified neighbour
      # to be mistyped from. `^X` above it is the run STOP — a different modifier, and `Chord`
      # equality carries the modifiers, so the two never collide; reaching for one and getting
      # the other costs nothing either way, because `AuthorizeController#clear` refuses while a
      # run is in flight and says "^X to stop it first", which is the key the operator wanted.
      # Spelled Chord.new("x", shift: true), NEVER Chord.new("X") — from_event
      # normalises a typed capital to shift+lowercase, so the capital spelling never fires;
      # menu_key skips shift chords, hence the intent's lexicon letter.
      r.register Verb::Definition.new(
        "authorize.clear", "Clear", "Empty the request queue and its results",
        Verb::Scope::Authorize, [Verb::Chord.new("x", shift: true)],
        available: queued, intent: :wipe, group: :wipe) { |ctx| ctx.authorize_clear; nil }

      register_send_to_authorize(r)
    end

    # The "Send to Authorize" verbs, registered here (in the TARGET tab's file) rather than
    # scattered across each source — the same rule `register_send_to_comparer` follows.
    def self.register_send_to_authorize(r : Verb::Registry) : Nil
      r.register Verb::Definition.new(
        "history.authorize", "Send to Authorize",
        "Queue the selected flows in the Authorize (access-control) tab",
        Verb::Scope::Body,
        available: ->(ctx : Verb::ExecContext) { ctx.current_tab == :history && !ctx.selected_flow_ids.empty? },
        intent: :to_authorize, group: :send, keywords: ["send to autorize"]) { |ctx| ctx.authorize_seed_selected; nil }

      r.register Verb::Definition.new(
        "sitemap.authorize", "Send to Authorize",
        "Queue the selected endpoint's captured flow in the Authorize tab",
        Verb::Scope::Sitemap, intent: :to_authorize, group: :send, keywords: ["send to autorize"]) { |ctx| ctx.authorize_seed_sitemap; nil }
    end
  end
end
