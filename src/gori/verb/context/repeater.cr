# Repeater workbench — verbs, reopens Gori::Verb::ExecContext (see verb/context.cr for
# the full facade and the class-reopening convention this mirrors store/compact.cr).
abstract class Gori::Verb::ExecContext
  # repeater workbench (text editing + focus/pane nav stay inline; these request-pane
  # toggles are verbs so they're keymap-driven and rebindable)
  abstract def repeater_selected : Nil                   # load History's selection into Repeater
  abstract def repeater_new : Nil                        # open a blank, hand-authored repeater request
  abstract def repeater_paste_curl : Nil                 # open the curl paste box; each request becomes a sub-tab
  abstract def repeater_send : Nil                       # resend the (edited) request to the target
  abstract def repeater_stop : Nil                       # end the send in flight (an event stream keeps what arrived)
  abstract def repeater_stoppable? : Bool                # the Repeater is in front with an HTTP send in flight
  abstract def repeater_follow_redirect : Nil            # take ONE hop off the last 3xx and send it like ^R
  abstract def repeater_redirect_followable? : Bool      # the front tab's last answer is a 3xx with a Location
  abstract def repeater_toggle_ws_session : Nil          # open/close a persistent WebSocket session (#1630)
  abstract def repeater_toggle_ws_heartbeat : Nil        # answer Engine.IO heartbeats on the live session
  abstract def repeater_ws_send_binary : Nil             # send the MESSAGES cursor line as a binary (hex) frame
  abstract def repeater_ws_session_connected? : Bool     # a live WebSocket session is open on the active tab
  abstract def repeater_send_group : Nil                 # pipeline %%%-split requests on one connection
  abstract def repeater_send_race : Nil                  # race the marked sub-tabs together (h1 last-byte / h2 single-packet)
  abstract def repeater_timing_analysis : Nil            # differential timing of the two marked sub-tabs (order + quartiles, #1246)
  abstract def repeater_find_subtab : Nil                # open the sub-tab search picker (filter + jump)
  abstract def repeater_subtab_count : Int32             # open repeater session count (gates the search menu entry)
  abstract def repeater_rename_subtab : Nil              # open the rename prompt for the active sub-tab
  abstract def repeater_past_sends : Nil                 # pick one of this tab's past sends and restore it (#1808)
  abstract def repeater_tag_subtab : Nil                 # open the tag editor for the active sub-tab (issue #121)
  abstract def repeater_use_as_refresh : Nil             # append the active sub-tab to a session slot's refresh steps (#1233)
  abstract def repeater_filter_subtabs : Nil             # open the `/` tag-filter bar over the sub-tab strip
  abstract def repeater_close_subtab : Nil               # close the active sub-tab (confirm-gated)
  abstract def repeater_duplicate_subtab : Nil           # clone the active sub-tab's content into a new sibling
  abstract def repeater_toggle_hex : Nil                 # toggle byte-exact hex editing of the request pane
  abstract def repeater_toggle_decoded : Nil             # toggle the envelope/decoded split sub-pane (SAML/GraphQL)
  abstract def repeater_toggle_sni : Nil                 # toggle the SNI-override sub-field (target pane)
  abstract def repeater_toggle_auto_content_length : Nil # recompute Content-Length on send
  abstract def repeater_toggle_http2 : Nil               # flip the request transport h1↔h2 (override captured protocol)
  abstract def repeater_toggle_http3 : Nil               # put the request on HTTP/3 or back to HTTP/1.1 (#825)
  abstract def repeater_toggle_ws_deflate : Nil
  abstract def repeater_toggle_ws_key : Nil          # WebSocket: send the typed Sec-WebSocket-Key instead of a fresh one
  abstract def repeater_cycle_tls_preset : Nil       # cycle this tab's per-send TLS fingerprint override (#844)
  abstract def repeater_toggle_grpc_reframe : Nil    # gRPC: recompute the 5-byte length prefix over the payload on send
  abstract def repeater_toggle_grpc_fields : Nil     # gRPC: edit the request message by field through the loaded .proto
  abstract def repeater_grpc_json_edit : Nil         # gRPC: edit the whole request message as proto3 JSON in $EDITOR
  abstract def repeater_grpc_add_field : Nil         # gRPC: set or add one field from a path=value spec
  abstract def repeater_toggle_resp_diff : Nil       # switch the response pane between raw and diff-vs-previous
  abstract def repeater_toggle_resp_hex : Nil        # toggle a raw hex dump of the response bytes
  abstract def repeater_toggle_unicode_escapes : Nil # decode JSON Unicode escapes in the response display
  abstract def repeater_pretty_request : Nil
  # Rewrite the request as a POST of the (legacy) GraphQL introspection query.
  abstract def repeater_graphql_introspection(legacy : Bool) : Nil
  # Multiply this operation into N copies in one request body (batched array, or aliased).
  abstract def repeater_graphql_multiply(alias_form : Bool) : Nil
  # Request transforms (`Repeater::Transform`), each one undoable edit of the draft.
  abstract def repeater_open_field_list : Nil # the request as an exact h2/h3 field list, in a sub-tab of its own
  abstract def repeater_saml_attacks : Nil    # pick a signature-bypass variant into DECODED
  abstract def repeater_saml_tab? : Bool      # the Repeater is in front on a tab with a decoded SAML message
  abstract def repeater_change_method : Nil   # GET/HEAD → POST with the query as the body; else → GET
  abstract def repeater_convert_body(to : Gori::Repeater::Transform::Encoding) : Nil
  abstract def repeater_minimize : Nil      # squash the request (strip cosmetic headers/cookies/params) in the background
  abstract def repeater_auto_mark : Nil     # wrap every request param value in §…§
  abstract def repeater_mark_word : Nil     # toggle a marker around the token at the cursor
  abstract def repeater_insert_marker : Nil # drop a single § at the cursor (bracket by hand)
  abstract def repeater_clear_marks : Nil   # strip all markers (and their chains)
  abstract def repeater_attach_chain : Nil  # open the chain-edit prompt for the marker at the cursor
  abstract def repeater_read_mode? : Bool   # focused pane is READ (y/copy verbs gate on this)
  # The Repeater is in front and its tab splits the request into envelope and decoded payload
  # (a SAML/GraphQL decode or a WebSocket handshake), so ^T flips a view rather than dropping
  # a marker.
  abstract def repeater_split_request? : Bool
  # The Repeater is in front and the active tab is a WebSocket handshake / a gRPC call, so a
  # transport-only Protocol… toggle (key reuse, live session, heartbeat / reframe, fields) has
  # something to act on. A plain HTTP tab's card does not list them.
  abstract def repeater_ws_tab? : Bool
  abstract def repeater_grpc_tab? : Bool

  # Open the ACTIVE sub-tab's last response in the desktop's viewer — History's
  # `open_response_external` for a response that is not a stored flow but the result of the
  # send in hand. Two intents rather than one because the two read their bytes from
  # different places (a `Store::FlowDetail` vs the live `Repeater::Result`), which is the
  # same split `repeater_copy` / `detail_copy` already draw.
  abstract def repeater_open_response_external : Nil
end
