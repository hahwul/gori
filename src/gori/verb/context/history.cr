# History (list + detail pane) — verbs, reopens Gori::Verb::ExecContext (see verb/context.cr for
# the full facade and the class-reopening convention this mirrors store/compact.cr).
abstract class Gori::Verb::ExecContext
  # History view
  abstract def move_selection(delta : Int32) : Nil
  abstract def open_detail : Nil
  # Close the detail on the way to another tool (`detail.repeater`, …).
  abstract def close_detail : Nil
  # Leave the detail for where it was opened: the list, or the tab that opened the flow.
  abstract def leave_detail : Nil
  # `⇧N`/`⇧P` inside the drill-in — open the next/previous flow without returning to the list.
  abstract def detail_step_item(delta : Int32) : Nil
  abstract def toggle_follow : Nil
  abstract def back_to_live : Nil
  abstract def selected_flow_id : Int64?

  # --- multi-select marks (#442) ---
  # The effective target set every BATCH-capable History verb acts on:
  #
  #     the marks if any are set, else the cursor row
  #
  # (and, when the flow detail is open, just that flow — it's pinned to one). One rule, so
  # a verb never needs a notion of "batch mode" and keeps its single registered call path
  # (P1). `selected_flow_id` above is UNCHANGED — it still means the cursor row alone, so
  # every single-only verb needs no edit.
  abstract def selected_flow_ids : Array(Int64)
  # The project holds no flow at all (a typed query does not change that).
  abstract def history_awaiting_traffic? : Bool
  # The TRUE mark count — 0 means "cursor mode", which selected_flow_ids.size cannot say
  # (it returns 1 either way). Gates the clear-marks verb and drives the menu titles.
  abstract def marked_flow_count : Int32
  abstract def history_mark_toggle : Nil                # flip the cursor row's mark, then advance
  abstract def history_mark_all : Nil                   # mark every row in the current filtered list
  abstract def history_mark_clear : Nil                 # drop every mark
  abstract def history_mark_extend(delta : Int32) : Nil # ⇧↑/⇧↓: extend a range from the anchor

  abstract def copy_selection : Nil
  abstract def history_query : Nil        # focus the QL filter bar
  abstract def history_view_pick : Nil    # open the view picker (#776)
  abstract def toggle_static_assets : Nil # hide/show static assets in History + Sitemap (#1239)
  abstract def history_columns_edit : Nil # open the user-defined column editor (#819)
  abstract def history_sort(rank : Gori::Store::Rank?) : Nil
  abstract def history_toggle_timing_column(kind : Symbol) : Nil
  # Fetch the selected flow's target schema by gRPC server reflection (#827). An OUTBOUND
  # request, made only here — never on capture and never on opening a flow (P4).
  abstract def history_grpc_reflect : Nil
  # Fetch (or inline-parse) the selected flow's source map and recover the endpoints hidden in
  # its original sources (#1932). An OUTBOUND request (unless the map is inline), opt-in here.
  abstract def history_unpack_sourcemap : Nil
  # Check the selected flow for web cache deception (#2276). OUTBOUND: up to three requests.
  abstract def history_cache_deception : Nil
  # History destructive actions (confirmation-gated; list shortcuts dispatch these intents).
  abstract def history_delete : Nil # delete the selected/open flow
  abstract def history_clear : Nil  # wipe every History flow for this project

  # detail view
  abstract def scroll_detail(delta : Int32) : Nil
  # Copy from the navigable detail text pane: the selection when one is held, else the
  # whole pane — the same rule read_copy applies on every other tab.
  abstract def detail_copy : Nil
  # (There is no horizontal companion to scroll_detail: the detail's req/res panes
  # soft-wrap, so a long line is already on the next row rather than off the edge.)
  abstract def toggle_detail_pane : Nil
  # Walk the detail panes (REQ→RES→FRAMES) by `dir` (+1 right, −1 left); left
  # past REQUEST returns to the History list.
  abstract def move_detail_pane(dir : Int32) : Nil
  # Toggle a raw hex dump of the current detail pane (request/response bytes).
  abstract def toggle_detail_hex : Nil
  # Toggle whitespace reveal (·→␍␊) in the req/res views (smuggling inspection).
  abstract def toggle_reveal : Nil
  # Decode JSON Unicode escapes in the req/res display without changing the captured bytes.
  abstract def toggle_unicode_escapes : Nil
  abstract def toggle_detail_split : Nil # request beside response on a wide detail (saved)
  # Mark the values a response repeats from its request, in the History detail and the Repeater
  # response alike (saved).
  abstract def toggle_reflected : Nil
  # Is the open flow's WebSocket MESSAGES pane on screen? Gates `detail.narrow-messages`.
  abstract def detail_messages_pane? : Bool
  # Narrow the MESSAGES pane to the last ^F query (in SQL, past the display window), or
  # restore the full window.
  abstract def toggle_ws_narrow : Nil
  # Does this process still relay the open flow's h1 WebSocket? Gates `detail.inject-frame`.
  abstract def detail_ws_injectable? : Bool
  # Open the Inject frame form over the drill-in (#1630).
  abstract def detail_inject_frame : Nil
  # Toggle pretty-print of req/res bodies (display only; `p` in History detail).
  abstract def toggle_pretty : Nil

  # Write the selected flow's DECODED response body to a preview file and hand it to the
  # desktop's opener — the terminal's way to actually SEE a page, an image or a PDF.
  #
  # Its own intent rather than a `copy_as` variant because it leaves the process: a copy
  # ends at the clipboard, this spawns a viewer against a file gori just wrote, and the two
  # want different refusals (no body / no opener on this platform / the write failed).
  # Single-target on purpose — it opens the CURSOR row even when marks are set, since N
  # marked flows would mean N windows.
  abstract def open_response_external : Nil
  # "Mock this response" (#1237): open the Rewriter rule form prefilled with a short-circuit
  # rule that answers this flow's request with its captured response, or say why it cannot.
  abstract def mock_response_from_flow : Nil
end
