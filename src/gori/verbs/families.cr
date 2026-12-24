require "../verb"

module Gori
  module Verbs
    # The space menu's verb families (#1274 WP9, `Verb::Family`). A verb joins one by naming a
    # member intent; the letter table here is the only place its level-2 letter is spelled.
    #
    # "Send flow to…" (`>`) holds the cross-tool sends of the selected flow(s). Send to
    # Repeater is `pinned:` on every tab that has it, so it keeps its level-1 letter (`r`, or
    # `R` where `r` runs the tab) and `space > r` also reaches it everywhere. Active scan and
    # Mock stay direct rows: one scans and one creates a rule, neither hands the flow on.
    # A bare `>` opens the card from the tab too (`chord:`, #1295): no scope and no Global
    # binds `>`, and a hand that drops the `space` before `> f` still lands in the card.
    SEND_FLOW = Verb::Family.new(:send_flow, "Send flow to…", '>', :send, chord: Verb::Chord.new(">"), letters: [
      {:to_repeater, Verb::TOOL_LETTERS[:repeater]},
      {:to_fuzzer, Verb::TOOL_LETTERS[:fuzzer]},
      {:to_steps, Verb::TOOL_LETTERS[:steps]},
      {:to_comparer, Verb::TOOL_LETTERS[:comparer]},
      {:to_miner, Verb::TOOL_LETTERS[:miner]},
      {:to_sequencer, Verb::TOOL_LETTERS[:sequencer]},
      {:to_authorize, Verb::TOOL_LETTERS[:authorize]},
      {:to_discover, Verb::TOOL_LETTERS[:discover]},
      {:to_browser, Verb::TOOL_LETTERS[:browser]},
    ])

    # "Display…" (`Z`) holds the toggles that change how a pane DRAWS what it holds — never a
    # write-back like pretty-print-request, which changes the request itself. Sticky: after a
    # flip the card comes back at the same row, whose `●`/`○` says what the pane now shows.
    # `a` shows every row a default lens leaves out — Probe's closed issues, the Params tab's
    # standard headers — the letter both tabs already answer bare (#1295).
    # Not `V`: under the vim keyset ⇧V selects a line in every read pane this row is drawn in,
    # so a dropped space would select instead of opening the card. `z` is vim's view-and-fold
    # prefix, and the capital keeps the lower case for single rows.
    # One intent reads one letter everywhere, so hex is `x` in the History detail and in both
    # Repeater panes (it was `e`, `x` and `h`). The Fuzzer's sort is a direct row: it is the
    # key a results triage presses most.
    # A bare `⇧Z` opens the card as `>` opens Send flow to… (`chord:`): without it a dropped
    # `space` made `Z` a no-op and read the member letter bare, so `Z c` stopped capture and
    # `Z x` selected a line. No scope and no Global binds `⇧Z`.
    DISPLAY = Verb::Family.new(:display, "Display…", 'Z', :view, chord: Verb::Chord.new("z", shift: true), letters: [
      {:hex, 'x'},
      {:pretty, 'p'},
      {:unicode, 'u'},
      {:whitespace, 'b'},
      {:diff, 'd'},
      {:envelope, 'e'},
      {:static_assets, 's'},
      {:follow, 'f'},
      {:columns, 'c'},
      {:fold_ids, 'g'},
      {:fold_queries, 'q'},
      {:js_refs, 'J'},
      {:untested, 'U'}, # Sitemap: endpoints no active tool has tested
      {:matched_only, 'm'},
      {:distribution, 'v'},
      {:shape_groups, 'G'},
      {:compare_pane, 't'},
      {:fold_unchanged, 'z'},
      {:show_all, 'a'},
      {:group_by, 'C'},     # Probe: one row per check, per site, or per finding
      {:split_detail, 'S'}, # History detail: request beside response
      {:reflected, 'r'},    # a response's own request values, marked
    ], sticky: true)

    # "Protocol…" (`P`) holds the per-request transport settings of the Repeater and the
    # Fuzzer: what goes on the wire, not what the pane draws. Sticky, for the same reason as
    # Display…, and because smuggling and TLS work flips two or three of them together. The
    # TLS fingerprint row shows its preset's name rather than `●`. A bare `⇧P` opens it, for
    # Display…'s reason: `P c` stopped capture and `P 2` jumped to the second tab. `⇧P` is
    # previous-item in the detail views and the Comparer, none of which has a member.
    PROTOCOL = Verb::Family.new(:protocol, "Protocol…", 'P', :none, chord: Verb::Chord.new("p", shift: true), letters: [
      {:http2, '2'},
      {:http3, '3'}, # HTTP/3 over QUIC (#825); no chord of its own, ^V stays h1 ⇄ h2
      {:sni, 's'},
      {:auto_content_length, 'c'},
      {:ws_key, 'w'},
      {:ws_deflate, 'd'},
      {:grpc_reframe, 'r'},
      {:grpc_fields, 'f'},
      {:tls_fingerprint, 't'},
      {:ws_session, 'o'},   # a persistent WebSocket session: connect/disconnect (#1630)
      {:ws_heartbeat, 'b'}, # answer Engine.IO 2→3 heartbeats on the open session (#1630)
    ], sticky: true)

    # The gate of every strip's Mark sub-tab row (#1274): on its own tab, with a second chip to
    # mark alongside — the same gate as Mark all. Shared so nine registrations spell it once.
    def self.subtab_mark_ready(tab : Symbol) : Verb::ExecContext -> Bool
      ->(ctx : Verb::ExecContext) { ctx.current_tab == tab && ctx.subtab_search_count >= 2 }
    end

    def self.register_families(r : Verb::Registry) : Nil
      r.register_family(SEND_FLOW)
      r.register_family(DISPLAY)
      r.register_family(PROTOCOL)
    end
  end
end
