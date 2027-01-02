require "uri"
require "./screen"
require "./theme"
require "./frame"
require "./traffic_empty_state"
require "./highlight"
require "./reflect_marks"
require "../env"
require "./hex_view"
require "./hex_edit"
require "./text_area"
require "./wrap"
require "./gutter"
require "./reveal"
require "./fmt"
require "../store"
require "../proxy/h2/grpc"
require "./protobuf_tree"
require "../repeater/engine"
require "../repeater/h2_engine"
require "../repeater/ws_engine"
require "../repeater/diff"
require "../repeater/changed_parts"
require "../repeater/field_list"
require "../repeater/flow_request"
require "../repeater/legacy_group"
require "../repeater/subtab_filter"
require "./comparer_slot" # a send can be handed to the Comparer as one side of a diff
require "../fuzz"
require "../captured_text"
require "../decoder"
require "./chain_pane"
require "./chain_overlay"
require "./input_mode"
require "./read_cursor"
require "./text_read_state"
require "./line_field_read"
require "./subtab_clone"
require "../hotkeys"
# The class body continues in `repeater_view/` — one class-reopen file per slice, the same
# shape `runner.cr` uses. This file keeps the state (ivars + initialize) every slice reads.
require "./repeater_view/content"
require "./repeater_view/decode"
require "./repeater_view/evidence_baselines"
require "./repeater_view/field_list"
require "./repeater_view/focus"
require "./repeater_view/geometry"
require "./repeater_view/legacy_group"
require "./repeater_view/grpc"
require "./repeater_view/grpc_fields"
require "./repeater_view/hex"
require "./repeater_view/live"
require "./repeater_view/markers"
require "./repeater_view/pointer"
require "./repeater_view/read_copy"
require "./repeater_view/redirect"
require "./repeater_view/reflect"
require "./repeater_view/reflected"
require "./repeater_view/render"
require "./repeater_view/render_request"
require "./repeater_view/render_response"
require "./repeater_view/request_edit"
require "./repeater_view/response"
require "./repeater_view/response_wrap"
require "./repeater_view/saml_attacks"
require "./repeater_view/search"
require "./repeater_view/send"
require "./repeater_view/session"
require "./repeater_view/target_field"
require "./repeater_view/ws"
require "./repeater_view/ws_live"
require "./subtab_marks"
require "../plural"

module Gori::Tui
  # The Repeater workbench (a tab). Layout: a target URL field on top, then a split
  # of REQUEST (inline editor, origin-form) | RESPONSE (toggles to DIFF). Request
  # and target default to READ (space cmds, select/copy); i/↵ enters INS. Tab
  # cycles focus (target → request → response); Ctrl-R resends byte-exact.
  class RepeaterView
    include SubtabRef # a sub-tab strip may hold a mark on this view (#683)
    getter? loaded : Bool
    getter? http2 : Bool
    # HTTP/3 (#825). Never true beside `@http2`: each toggle turns the other off, and a WebSocket
    # or gRPC tab never holds it (gori has no RFC 9220 client; gRPC rides h2).
    getter? http3 : Bool
    getter focus : Symbol  # :request | :response | :target
    getter target : String # the raw target URL (persistence + cross-session sync)
    # unsaved local edits — gates persistence + protects the tab from sync clobber
    @dirty : Bool = false
    # One-shot, armed only by load_blank (a fresh ^N tab). The first time the user edits the
    # target away from the placeholder, the Host header is mirrored to the new host so they
    # don't have to edit both; cleared after that first sync (and never armed for tabs loaded
    # from a captured flow / saved repeater), so a hand-set Host is never clobbered.
    @link_host_to_target : Bool = false

    def dirty? : Bool
      @dirty || @decoded_dirty
    end

    # A kind whose second editor or binary body the row cannot hold: the tab is never saved.
    def session_only? : Bool
      @grpc_mode || decode_mode? || field_list_mode?
    end

    # What an exit warning calls a tab no row holds, so the operator can find it on the strip.
    def unsaved_kind : String
      return "field list" if field_list_mode?
      case @decode_kind
      when :saml    then "SAML"
      when :graphql then "GraphQL"
      else
        return "gRPC" if @grpc_mode
        return "WebSocket" if ws_content?
        @held_id ? "held request" : "not saved"
      end
    end

    property name : String? # custom sub-tab chip label (nil = derive from the request); set beside restore() and on every reconcile
    # The request side as it was SENT — {target, request text, http2, auto-CL, SNI, http3} — for
    # the passive Probe scan of the answer. Nothing locks the editor while a send is in flight,
    # so the view's live fields can name another host by the time the result lands.
    getter sent_request : {String, String, Bool, Bool, String?, Bool}? = nil
    # Were the `§` in that text markers? Taken with it, because the text alone cannot say: an undo
    # or another mark while the send is out changes the answer for the editor, not for the send.
    @sent_markers : Bool = false

    def sent_request=(sent : {String, String, Bool, Bool, String?, Bool}?) : Nil
      @sent_request = sent
      @sent_markers = @markers_declared
    end

    # How many FROZEN copies exist of this tab's exchange (#1038) — the RESPONSE border's
    # marker. It says a copy exists, never that the tab is locked: the request stays
    # editable and the next send still replaces the response, which is exactly why the
    # copy was taken. Set by the controller (open, tab switch, reconcile, after a freeze).
    property frozen_count : Int32 = 0
    # Flat multi-label tags (V31) for organizing/filtering the sub-tab strip. Like @name, set
    # beside restore() and re-read from the row on every reconcile (#1807).
    property tags : Array(String) = [] of String

    # PROVENANCE: this tab's request came from a CAPTURED flow (^R off History, the Sitemap,
    # an Issue, a reopened flow-seeded session), not from `^N` or a hand-typed draft. Feeds
    # `Repeater::PlanOptions#evidence?` and gates the editor's own `$KEY` expansion — see
    # `expanded_text_to_bytes`.
    #
    # The Fuzzer/Miner/Sequencer tabs got this in round 4's first half and the Repeater, the
    # tab a capture lands in FIRST, did not: `repeater_plan` passed `expand_request: false`
    # while the view had already run `Env.expand_wire` over the same bytes, so a project that
    # happens to define `filter`/`top` sent `GET /api?PWNED=name&99=10` from a pane still
    # reading `GET /api?$filter=name&$top=10`, for a flow `gori run repeater 1` replayed
    # byte-exact in the same project. An operator edit does NOT clear it, the same call
    # `FuzzerView#evidence_template` documents: provenance is about where the bytes came
    # from, and dropping it on the first keystroke puts the substitution straight back on
    # the commonest workflow there is.
    getter? evidence : Bool

    # The Intercept hold this tab was seeded from while it was still held (`load_held`), else
    # nil. While the tab is open the operator is working that message, so gori's own reaper
    # leaves it held (`Runner.reap_exempt?`). In memory only, like the tab itself; a duplicate
    # does not inherit it.
    getter held_id : Int64? = nil

    # The registry the border chips read their menu letters from (` FRAME `, the WS ` KEY ` chip,
    # the TLS chip), set by the controller that makes the view (#1295). Nil in a bare view, whose
    # chips then read `␣` alone (`Hotkeys.menu_chip`).
    property menu_registry : Verb::Registry? = nil

    private def send_hint : String
      Shortcut.badge(@menu_registry, "repeater.send", "^R")
    end

    # The compact menu path for `id` on a chip — `␣Pr` — spelled once for the draw and the
    # hit-test, which must agree cell for cell.
    private def menu_chip(id : String) : String
      Hotkeys.menu_chip(@menu_registry, id)
    end

    def initialize
      @name = nil
      @tags = [] of String
      @evidence = false
      @flow_id = nil.as(Int64?) # the captured flow this tab was opened from
      @target = ""
      @tcx = 0             # target (URL) cursor
      @sni = ""            # custom TLS SNI host ("" = present the target host)
      @scx = 0             # SNI cursor
      @target_field = :url # which field the TARGET pane edits: :url | :sni
      @editor = TextArea.new
      @editor.gutter = true # line numbers in the request body (pairs with ^G)
      # Soft wrap, Burp-style: a long header / URL / minified body spills onto continuation
      # rows instead of running off the right edge, and the line number stays on the first
      # of them. Replaces the old ⇧←/→ horizontal scroll outright — a request pane you have
      # to pan sideways to read is a request pane you misread.
      @editor.wrap = true
      @editor.env_complete = true # `$KEY` autocomplete against the registered env vars (expanded on send)
      @editor.chain_peek = true   # tooltip revealing the concealed ¦chain of the §…§ marker under the caret
      @search_hl = ""             # active ^F query → highlight in the response pane (request is via @editor)
      @reveal = false             # 'w' shows whitespace/CR/LF as glyphs (response from raw bytes, request via @editor)
      @reveal_lines = nil.as(Array(String)?)
      @original = nil.as(Repeater::MessageDiff::Baseline?) # the captured response, the first diff's baseline
      @result = nil.as(Repeater::Result?)
      @prev_result = nil.as(Repeater::Result?) # the previous send's result — the diff baseline
      # Per-result render caches (rebuilt only when @result/@prev_result change, not
      # every frame): the windowed response view (head styled + body kept RAW and
      # styled per visible line, so a multi-MiB replayed response doesn't freeze),
      # and the LCS diff lines.
      @resp_view_cache = nil.as(RespView?)
      @resp_view_rev = Theme.revision # the theme the cached (colour-baked) response head was built under
      # Per-visible-line styled BODY memo (keyed by absolute line index). RespView keeps the
      # body RAW and styles each visible line lazily so a multi-MiB response opens instantly —
      # but render() fires on EVERY input event (a keystroke in the request editor, a 1-line
      # scroll), re-styling the whole visible response window each time even when the response
      # didn't change. Memoize so an unchanged response pane re-renders for free. Bounded
      # (RESP_STYLED_CACHE_CAP) so scrolling a huge body can't materialise every line — the very
      # property RespView's laziness exists to protect. Dropped in lockstep with @resp_view_cache.
      @resp_styled_cache = {} of Int32 => Highlight::Line
      @diff_lines_cache = nil.as(Array(Repeater::DiffLine)?)
      @resp_hex = false                        # 'x' toggles a raw hex dump of the response bytes
      @resp_hex_bytes = nil.as(Bytes?)         # cached combined head+body of the last result (hex source)
      @pretty = Settings.pretty_bodies_default # 'p' pretty-prints the response body (display only); pushed from the runner
      @resp_pretty_applied = false             # whether Pretty actually reflowed the current response (drives the chip)
      @decode_unicode = false                  # 'u' decodes JSON \u escapes for display only
      @req_hex_edit = nil.as(HexEdit?)         # ^X: editable byte buffer for the REQUEST (authoritative while set)
      @scroll_req = 0                          # scroll offset for the hex request editor
      @focus = :request
      @resp_mode = :response # :response | :diff
      @scroll = 0
      # THE response-pane scroll anchor: the top drawn row is visual row @scroll_sub of
      # logical row @scroll. Replaces the horizontal offset this pane used to carry —
      # response, diff, reveal and transcript all soft-wrap now, so there is nothing off to
      # the side to scroll to. A (row, sub-row) pair rather than a flat visual index for the
      # reason spelled out in Wrap: a flat index can only be produced by wrapping the whole
      # response, and a response is routinely multiple MB.
      @scroll_sub = 0
      # …and the horizontal offset it replaced, back for the operator who turns wrap off
      # (Preferences ▸ Appearance ▸ Display). The two are each other's dead state — a wrapped
      # row has nothing off to the side, an unwrapped one has no continuation rows — so each
      # render branch zeroes the one it isn't using. Moved only by the caret
      # (ensure_resp_visible_x); the ⇧←/→ h-scroll binding this pane used to carry is gone for
      # good, since ⇧←/→ now extends the read selection.
      @resp_xscroll = 0
      @resp_wrap = {} of Int32 => Wrap::Layout # per-row wrap memo, keyed by the width below
      @resp_wrap_w = -1
      # One-entry memo for the PLAIN text of a response line — see `resp_line_text`.
      @resp_text_i = -1
      @resp_text = ""
      @resp_search_memo = Wrap::SearchMemo.new # ^F whole-line scans of the response pane
      # One-entry memo of the DIFF pane's decorated line — see `diff_decorated`.
      @diff_deco_text = nil.as(String?)
      @diff_deco_kind = Repeater::DiffKind::Same
      @diff_deco = ""
      # Gutter + content width from the LAST render of whichever response pane is active.
      # Hit-testing and the scroll walkers read these rather than re-deriving them, because
      # the per-mode line counts the gutter is sized from are not all the same
      # (`resp_line_count` has no group-transcript branch, for one) and the wrap memo is
      # KEYED on the content width — a click that recomputed a different width would not
      # merely land a column off, it would flush and rebuild the memo at a width the anchor
      # was never laid out against.
      @resp_last_gw = 0
      @resp_last_cw = 0
      # Which card of a split RESPONSE column is being read (WebSocket only — see resp_split?).
      # Starts on the transcript: that is what an operator opens a WS tab to read, and it keeps
      # a non-WS tab's behaviour literally unchanged.
      @resp_pane = :transcript
      # The INACTIVE response sub-pane's parked {scroll, scroll_sub, cy, cx}. The active pane's
      # copy lives in the live fields, so every existing consumer of `@scroll` / `@resp_cursor`
      # keeps reading them with no idea a second pane exists; `switch_resp_pane` swaps the two.
      # Parked rather than reset, mirroring the request column — each TextArea there keeps its
      # own caret and scroll, so crossing back lands where you left.
      @resp_alt = {0, 0, 0, 0}
      @loaded = false
      @http2 = false
      @http3 = false
      # WebSocket repeater CONTENT (a 101 flow): this tab holds a handshake plus an editable
      # outbound MESSAGES list. It says what the tab IS, not what `^R` does with it — read
      # `ws_mode?` for that, and see `@ws_http_only` for the difference.
      @ws_mode = false
      # …and the operator's override of it: send the handshake as an ordinary HTTP request
      # (h1 or h2, per `@http2`) and read the response as a response, instead of dialing
      # `WsEngine` and pumping frames. `^V` cycles WS → HTTP/1.1 → HTTP/2 → WS.
      #
      # A handshake IS an HTTP request, and "does this endpoint 101 for an unauthenticated
      # Origin?" is an HTTP question — one that could not be asked here, because auto-detection
      # gated the whole tab: diff, pretty-print, hex edit, minimize, group send, Match&Replace
      # and the h1/h2 toggle are all off in WS mode, and every one of them is a thing you want
      # while testing a handshake. The override switches those back on by making `ws_mode?`
      # false; `@ws_mode` stays true, so the frames are still here and still persisted.
      #
      # It changes NO BYTES. The `Upgrade:` header goes out exactly as authored — this is the
      # engine gori dials, not a rewrite of the request. (In this mode `@ws_keep_key` is moot:
      # `Engine` sends the head verbatim, so the key line in the editor is the key on the wire.)
      @ws_http_only = false
      @ws_upgrade = nil.as(Bytes?) # the captured upgrade-request bytes (handshake source)
      @ws_result = nil.as(Repeater::WsEngine::Result?)
      @ws_lines_cache = nil.as(Array({String, Color})?)
      @transcript_rev = Theme.revision # theme the colour-baked transcript cache was built under
      # …and the `.proto` schema revision the gRPC transcript was drawn through (#823).
      @transcript_schema_rev = Gori::Protobuf::Schemas.revision
      # The rpc path the CURRENT result was sent to — the gRPC transcript's `.proto` binding.
      @grpc_sent_target = ""
      # gRPC repeater mode (an application/grpc h2 flow): the editor holds the editable
      # request HEAD (metadata headers) and the framed message body is sent byte-exact
      # from @grpc_body; the response pane shows a deframed gRPC transcript + status.
      # Session-only like WS (db_id nil) — the binary body can't round-trip the text store.
      @grpc_mode = false
      @grpc_body = Bytes.empty # the pristine WIRE request body, sent verbatim
      @grpc_msg_count = 0      # deframed message count of the body (immutable → computed once)
      @grpc_req_residual = 0   # …and the tail that is NOT a complete frame
      # `application/grpc-web-text`: the frames are base64 ON THE WIRE. @grpc_body stays the
      # captured (encoded) bytes — deframing decodes first, and a reframed payload is
      # re-encoded on the way out, so the two never mix.
      @grpc_web_text = false
      # A SINGLE-message gRPC call (the unary common case) is reframable: its payload is
      # hex-editable (^X). A 0- or multi-message body isn't (boundaries are prefix-defined) —
      # it stays verbatim. This is a property of the CAPTURE, not a choice: it says whether
      # `^X` is offered and whether @grpc_reframe has anything to act on.
      @grpc_reframable = false
      # …and whether the 5-byte length prefix is RECOMPUTED over the payload on send, which is
      # a choice, and a separate one (they were the same flag until PR 13). ON by default here
      # and off on `gori run` / MCP, deliberately: this tab exists so a hex edit produces a
      # well-formed unary message, and a stale prefix after `^X` is the trap it already avoids.
      # Headless the operator may be sending a deliberately-wrong prefix, which is P7's default
      # and a standard gRPC parser test. See DESIGN.md §7.
      @grpc_reframe = true
      @grpc_compressed = false # the editable message's compressed flag (preserved on reframe)
      # The codec `@grpc_payload` is compressed with (the captured `grpc-encoding`, until a
      # FIELDS edit re-compresses it with the head's current one), and whether one has (#1629) —
      # the transcript says so, since the octets no longer match the captured deflate stream.
      # `@grpc_plain` caches the inflated payload until `invalidate_grpc_fields`.
      @grpc_encoding = nil.as(String?)
      @grpc_recompressed = false
      @grpc_plain = nil.as((Bytes | String)?)
      @grpc_payload = Bytes.empty # the current (possibly hex-edited) single-message payload
      @grpc_lines_cache = nil.as(Array({String, Color})?)
      # `␣Pf` FIELDS: the schema-typed form over that same payload (#828). Available only when
      # a descriptor set resolves the rpc being sent — with none loaded this whole slice is
      # inert and the tab is exactly what it was. See repeater_view/grpc_fields.cr.
      @grpc_fields = false
      @grpc_field_rows = [] of GrpcFieldRow
      # What the cached rows were built from — the payload revision, the loaded schema's
      # revision and the target rpc. Any of the three moving means different names on
      # different bytes, so they are one key rather than three flags.
      @grpc_field_key = nil.as(String?)
      @grpc_field_sel = 0
      @grpc_field_scroll = 0
      @grpc_field_input = nil.as(String?) # non-nil ⇔ a value is being typed
      # The row and the schema that value was OPENED against. `grpc_field_apply` encodes and
      # splices against these rather than re-resolving the selection, so a rows rebuild
      # mid-edit (a descriptor set loaded, the schema cleared) cannot land the typed value on
      # a different field. Retired together with the input by `close_grpc_field_input`.
      @grpc_field_row = nil.as(GrpcFieldRow?)
      @grpc_field_schema = nil.as(Gori::Protobuf::Schema?)
      @grpc_field_caret = 0
      @grpc_field_pre = "" # IME preedit for the value field
      @grpc_field_error = nil.as(String?)
      # Bumped every time @grpc_payload is REPLACED (a hex-edit commit, a field apply, a
      # fresh load). The rows cache keys on it because `Bytes` has no identity to compare.
      @grpc_payload_rev = 0
      # The JSON edit (#1632): the binding its text was projected through, the payload revision
      # it was projected from, and the text of a refused apply — reopened instead of a fresh
      # projection, so one typo does not cost the operator the rest of the edit.
      @grpc_json_binding = nil.as(Gori::Protobuf::Schemas::Binding?)
      @grpc_json_rev = -1
      @grpc_json_draft = nil.as(String?)
      # Split-decode repeater mode (a flow carrying an encoded payload — SAML or GraphQL):
      # the SPLIT REQUEST column shows the full request envelope (@editor — headers,
      # target, other params: all editable) on top and the DECODED payload (@decoded —
      # SAML XML / GraphQL query+variables) below. ^T toggles which sub-pane is active
      # (the active one is enlarged). On send the decoded payload, IF edited, is
      # re-encoded back into the envelope (SAML param / GraphQL JSON body) with
      # Content-Length resynced; otherwise the envelope is sent as captured. Sent as a
      # NORMAL request (ordinary response pane). Session-only (db_id nil) like WS/gRPC.
      @decode_kind = nil.as(Symbol?) # nil | :saml | :graphql
      @decoded = TextArea.new        # the payload editor (lower split)
      @decoded.gutter = true
      @decoded.wrap = true         # long decoded payload lines (SAML XML, GraphQL query) wrap, like the envelope
      @decoded.env_complete = true # env tokens re-encode into the request on send here too (WS messages, decoded payload)
      @req_pane = :envelope        # :envelope | :decoded — which split sub-pane is active
      @decoded_dirty = false       # the decoded payload was edited → re-encode on send
      # The WS session's outbound messages EXACTLY as they were loaded, opcodes and raw
      # bytes, plus whether the pane has been touched since. The pane is a text projection —
      # one message per line, LF-split — so it cannot represent a binary frame or a TEXT
      # frame carrying invalid UTF-8. Sending the projection back was how a captured binary
      # message became an opcode-1 text one on every save. So: untouched pane → the seed
      # goes out (and is persisted) verbatim; edited pane → what the operator typed, as
      # text. Same rule the WS relay keeps — gori's own framing only for what was changed.
      @ws_out_seed = [] of Store::WsOutMessage
      @ws_out_edited = false
      # Send the handshake's own `Sec-WebSocket-Key` instead of a fresh one. Off, which is
      # what this tab has always done — regenerating avoids a server's replay guard. On, the
      # operator's header block goes out exactly as typed, key line and position included,
      # which is the only way to ask what a server does with an absent, short, duplicated or
      # non-base64 key. See `WsEngine.build_handshake`.
      @ws_keep_key = false
      # The TLS fingerprint THIS TAB presents (#844), or nil for "whatever the destination's
      # outbound_tls policy says" — which is what every tab did before it existed. `␣Pt` cycles
      # it; the TARGET band carries a chip whenever it is set.
      #
      # PER TAB, which is the entire point: two tabs against one host with different values
      # dial two different SSL contexts, so "does this endpoint answer differently as chrome
      # than as curl?" is a question you ask by opening a second tab, not by editing a global
      # rule between two sends. Persisted (`repeaters.tls_preset`), so a reopened tab sends
      # the handshake it was saved with.
      @tls_preset = nil.as(String?)
      @saml_param = "SAMLResponse"
      @saml_binding = :post  # :post (base64) | :redirect (deflate+base64)
      @saml_location = :body # :body (form) | :query (request line)
      # {XML => the parameter value it was read from}, for a value gori's own encoder would write
      # differently. `saml_value` puts it back, so an undone edit sends the captured bytes.
      @saml_raw = {} of String => String
      # The SAML ATTACKS card (`repeater_view/saml_attacks.cr`): the document its variants are
      # built from while DECODED holds one, that document for each variant put there (by hash: a
      # variant is as large as the document), the last one picked, and the NameID last typed.
      @saml_base = nil.as(String?)
      @saml_placed = {} of UInt64 => String
      @saml_last_attack = nil.as(String?)
      @saml_name_id = ""
      @graphql_location = :body   # `Graphql.location` — which side the op lives on, in which grammar
      @inflight = false           # a repeater round-trip is outstanding — gates re-send (^R mashing)
      @diffable = false           # true only when loaded from a captured flow (has an original to diff)
      @auto_content_length = true # recompute Content-Length from the edited body on send
      # {stored row, editor text} right after a restore / peer sync reflected Content-Length
      # into the pane — see `request_side_matches?`.
      @row_reflection = nil.as({String, String}?)
      # {stored row bytes, editor revision} the last poll found this pane equal to — see the
      # `Bytes` overload of `request_side_matches?`.
      @matched_row = nil.as({Bytes, Int32}?)
      # `§…§` markers carry inline Decoder chains applied on send (mark a value, attach
      # base64-encode → it's encoded on the wire). On a DRAFT they are always active (like the
      # Fuzzer): a request that contains a marker region renders it on send, a marker-free
      # request is byte-identical to a plain send. Highlighting + the CHAIN pane surface
      # contextually — no mode. On an EVIDENCE tab they are inert until declared, see
      # `@markers_declared` / `markers_live?`.
      @markers_declared = false
      # The `$NAME` twin of the one above, and a SET rather than a latch because
      # `$` is the one draft syntax whose tokens carry their own identity: `$filter` in a
      # captured OData query and `$TOKEN` an operator types into the same buffer are
      # different tokens, so the question "did the operator author this?" is answerable per
      # NAME instead of per buffer. Baseline = the names the CAPTURE arrived with; empty on a
      # draft, where every `$` is the operator's by definition. See `operator_env_vars`.
      @evidence_env_names = Set(String).new
      # The same baseline for the SEND-time namespaces, keyed the way a token is looked up
      # there — `Env.literal_keys`, the editor's own literal set. See `evidence_send_literals`.
      @evidence_send_literals = Set(String).new
      # The bytes both sets were DERIVED from and the grammar revision they were derived under,
      # so a mid-session `env.syntax` flip re-derives them instead of answering the old
      # grammar's question (see `adopt_evidence_env_seed`).
      @evidence_env_seed = ""
      @evidence_env_rev = Env.highlight_rev
      @marker_bytes_rev = -1
      @marker_bytes = false
      @marker_regions_rev = -1
      @marker_regions_cache = [] of {Int32, Int32, Int32}
      # §…§ spans + the chain under the cursor, cached on the editor revision (marked_spans)
      # and on {revision, cursor} (chain_at) — both re-join the whole buffer, so an unchanged
      # request/CHAIN pane shouldn't recompute them every frame (mirrors marker_regions).
      @marker_spans_rev = -1
      @marker_spans_cache = [] of {Int32, Int32}
      @chain_rev = -1
      @chain_cursor = -1
      @chain_cache = nil.as(String?)
      # The CHAIN sub-pane: a visible editor for the chain of the §…§ marker under the
      # request cursor, split in only while the cursor is in a marker. @chain_focused =
      # editing it (split enlarges + keys route there); @chain_marker_cursor remembers which
      # marker to write back to on commit.
      @chain_pane = ChainPane.new
      @chain_focused = false
      @chain_marker_cursor = 0
      @dirty = false # set by every editor/target/flag mutator, cleared on save/restore
      @request_mode = InputMode::Read
      @target_mode = InputMode::Read
      @resp_cursor = ReadCursor.new
      @req_read = TextReadState.new
      @target_read = LineFieldRead.new
      @resp_last_h = 0 # viewport height from last response render (wheel clamp)
    end
  end
end
