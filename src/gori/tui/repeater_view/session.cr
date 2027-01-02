# Session lifecycle: the accessors the Runner persists/reconciles a saved repeater by, and
# every way a tab is filled — `load` (a captured HTTP flow), `restore` (a saved row),
# `apply_peer_request` (cross-process sync), `load_blank` (^N) and `duplicate_from` (^D).
# Reopens Gori::Tui::RepeaterView (see tui/repeater_view.cr).
class Gori::Tui::RepeaterView
  # --- persistence accessors (the Runner saves these + reconciles by them) ---
  # What gets PERSISTED (and what reconcile compares against). Wire form, so a saved tab
  # restores to the bytes it was sending: persisting the LF projection would have re-lost
  # every body CR on the next restore, undoing the fix one session later.
  #
  # The hex buffer only once it has been EDITED (`hex_buffer_text`).
  def request_text : String
    hex_buffer_text || @editor.wire_text
  end

  # The `^X` buffer as text, or nil while it is a pure peek. An unedited hex buffer is the
  # editor's request in the form text mode sends (`hex_seed`), so for a typed draft it differs
  # from `wire_text` by the head's CRs alone. Reading it there made a peek look like an edit
  # to everything that compares this text to a saved copy: the drift digest called the next
  # response stale against a row nobody changed, and a minimize finishing under the peek
  # refused to install its result (#1427).
  #
  # Never in gRPC mode: there the buffer holds the deframed message payload, not the request,
  # and the head stays in the editor (`enter_request_hex`).
  private def hex_buffer_text : String?
    return nil if @grpc_mode
    (h = @req_hex_edit) && h.mutated? ? String.new(h.to_bytes) : nil
  end

  # The same request handed to a tab that reads `§…§` as TEMPLATE SYNTAX — `space ▸ F`
  # (Send to Fuzzer). Where this tab's markers are inert (a capture whose body legitimately
  # carries `§`; see `markers_live?`), the literal `§` are escaped to `§§` — the escape
  # `Fuzz::Template.parse` already defines — so the receiving template renders them back to
  # one `§` on the wire instead of turning the site's own text into an injection position
  # the operator never marked. Byte-identical to `request_text` in every other case, which
  # is every request without a `§` in it.
  #
  # Done over BYTES, not `String#gsub`: this request is a capture, so its body may hold
  # genuinely invalid UTF-8 (round 4's T1), and every String rebuild that walks chars
  # rewrites those bytes to U+FFFD — measured, on this very fixture, turning
  # `ff fe 01 02` into `ef bf bd ef bf bd 01 02` and inflating Content-Length with it.
  # The escape itself is `Fuzz::Template.escape_literal_markers`, not a second copy of the
  # loop: the OTHER road into a fuzz template — `FuzzerView#load`, ⇧I from History — escapes
  # at its own seam with that helper, and two spellings of one rule drift. Only the PROVENANCE question
  # (`markers_live?`) is ours; the byte rule belongs to the template.
  #
  # Each road escapes exactly once: `space ▸ F` goes runner/fuzzer.cr → here →
  # `FuzzerView#load_request`, which sets the text unescaped, so a captured `§` is never
  # doubled.
  # The `marker_bytes_in?` guard is LOAD-BEARING, not a redundant pre-check.
  # `escape_literal_markers` returns `raw` itself when there is no `§`, but `String.new(Bytes)`
  # always copies — so collapsing this to one line would copy the whole request buffer on
  # every marker-free `space ▸ F`, which is the overwhelmingly common seed and exactly the
  # allocation the helper's own comment says it avoids.
  def fuzz_seed_text : String
    text = request_text
    src = text.to_slice
    return text if markers_live? || !Fuzz::Template.marker_bytes_in?(src)
    String.new(Fuzz::Template.escape_literal_markers(src))
  end

  # The request for a tool that reads its seed as a DRAFT (Miner, Sequencer): the `$NAME`s this
  # tab holds as captured data are escaped, so that tool sends them as this one does.
  def draft_seed_text : String
    @evidence ? Env.escape_names(request_text, evidence_send_literals) : request_text
  end

  # The text whose `$NAME`s are the capture's, or nil on a draft (`FuzzerView#load_request`).
  def captured_seed : String?
    @evidence ? @evidence_env_seed : nil
  end

  # Whether a captured tab holds something the operator typed (`Store.typed_over?`).
  def typed_over_capture? : Bool
    captured_seed.try { |seed| Store.typed_over?(request_text, seed) } || false
  end

  # The buffer the external editor (^E) round-trips: the ACTIVE request sub-pane — the
  # envelope, or the decoded payload when it's the split's active pane (so you can edit
  # a big SAML XML / GraphQL query in $EDITOR). Non-decode tabs = the envelope, as before.
  #
  # `wire_text`, NOT `text` — the same distinction `request_text` above draws, and for the
  # same reason. Handing `$EDITOR` the LF projection meant a captured request came back
  # from a round trip with every CRLF in its BODY replaced by a bare LF, and auto-CL then
  # resynced `Content-Length` down to the shortened body, so nothing errored and the
  # smuggled `0\r\n\r\nGET /smuggled …` payload the operator was testing simply stopped
  # being a payload. `set_text` (in `replace_edit_buffer`) is the exact inverse, so a file
  # the editor left alone round-trips byte for byte.
  def edit_buffer_text : String
    hex_buffer_text || req_editor.wire_text
  end

  def replace_edit_buffer(text : String) : Nil
    req_editor.replace_from_outside(text)
    mark_req_edit
  end

  # A short, human label for this repeater — "METHOD /path" from the request line, cut in
  # the middle to `max` columns (`Chrome.clip_name`). Used by the sub-tab strip, the open
  # toast, and the close prompt: far more recognizable than the source flow's internal
  # numeric id, and it tracks live as the request is edited.
  def summary(max : Int32 = 28) : String
    line = field_list_summary || (@field_list_mode ? "field list" : (@editor.first_nonblank_line || "").strip)
    parts = line.split(' ')
    s = "#{parts[0]?} #{parts[1]?}".strip # METHOD + request-target (drop the HTTP/x.y)
    s = line if s.empty?
    return "new" if s.empty?
    Chrome.clip_name(s, max)
  end

  # The sub-tab chip label: the custom name if set (non-blank), else the
  # request-derived summary. Truncated to `max` either way.
  def label(max : Int32 = 18) : String
    if (n = @name) && !(t = n.strip).empty?
      t.size > max ? "#{t[0, max - 1]}…" : t
    else
      summary(max)
    end
  end

  # A compact ` #tag #tag` suffix for the sub-tab chip, fit within `budget` columns
  # (leading space included, trailing `…` when it overflows). Empty when untagged.
  def tags_label(budget : Int32 = 12) : String
    return "" if @tags.empty? || budget <= 2
    s = @tags.map { |t| "##{t}" }.join(' ')
    s = "#{s[0, budget - 2]}…" if s.size > budget - 1
    " #{s}"
  end

  # The leading METHOD token of the request line (for the sub-tab filter's `method:`).
  def request_method : String
    if @field_list_mode
      list = field_list
      return list.is_a?(String) ? "" : list.method || ""
    end
    (@editor.first_nonblank_line || "").strip.split(' ').first? || ""
  end

  # The last send's outcome as the sub-tab filter's `status:` token — the LIVE one, off
  # `@result`, which is the response this session is showing. Read through
  # `SubtabFilter::Subject.status_token` so this and the stored-row projection
  # (`Subject.from_row`, used headlessly by MCP) cannot spell the same session differently.
  def status_token : String
    res = @result
    return "unsent" unless res
    # `res.head`, NOT `res.response.try(&.status)`: `restore` rebuilds the Result with
    # `response: nil` (the parsed RawResponse is not persisted), so reading the parsed object
    # answered "unsent" for a reopened tab that was plainly showing a 403.
    Repeater::SubtabFilter::Subject.status_token(res.error, res.head)
  end

  # The last send's response (nil = unsent), for a duplicate's row to carry — not `shown_result`, which is the live stream's.
  def sent_result : Repeater::Result?
    @result
  end

  # Replace the request body (e.g. from the external editor); marks dirty so the
  # tab persists + the cross-session reconcile won't clobber it.
  def replace_request(text : String) : Nil
    @editor.set_text(text)
    @dirty = true
    reflect_content_length_in_editor
  end

  # The source History flow id for a ^R-opened tab (nil for a hand-authored ^N).
  def source_flow_id : Int64?
    @flow_id
  end

  def clear_dirty : Nil
    @dirty = false
    @decoded_dirty = false
  end

  # One past send of this tab (#1808): the request side as the editor held it (`$KEY` tokens
  # unexpanded, which is why it is not read back from the History flow) and what came back.
  # `markers`: were the `§` in `request` markers (`@markers_declared`)?
  # Session-only, oldest first; a restore-then-send appends, it never truncates.
  record SendEntry, target : String, request : String, http2 : Bool, auto_cl : Bool, sni : String?,
    tls_preset : String?, result : Repeater::Result, at : Time, stopped : Bool = false, http3 : Bool = false,
    wire : Bytes? = nil, markers : Bool = false do
    def bytesize : Int64
      request.bytesize.to_i64 + (wire.try(&.size) || 0) + result.head.size + (result.body.try(&.size) || 0)
    end

    # ` · Cookie, body changed`: what this send tried that the one before it did not.
    def changed_since(before : SendEntry) : String
      parts = [] of String
      parts << "target" if target != before.target
      parts << "protocol" if {http2, http3} != {before.http2, before.http3}
      parts << "SNI" if sni.presence != before.sni.presence
      parts << "TLS" if tls_preset != before.tls_preset
      # A malformed line is its own name, and may be any length.
      parts.concat(Repeater::ChangedParts.of(before.request, request).map { |name| Screen.fit(name, 20) })
      # The text holds `$KEY` tokens as typed, so one text can put different bytes on the wire.
      return same_text_note(before) if parts.empty?
      more = parts.size > 3 ? " +#{parts.size - 3}" : ""
      " · #{parts.first(3).join(", ")}#{more} changed"
    end

    # A send that kept no wire bytes (one of a group) holds its text in `wire`, which tells
    # nothing about what went out.
    private def same_text_note(before : SendEntry) : String
      return " · same request" if wire == before.wire
      kept = {self, before}.none? { |e| e.wire == e.request.to_slice }
      kept ? " · same text, sent bytes changed" : " · same text"
    end
  end

  # The newest sends kept: this many, and no more than this many bytes of requests and responses.
  # One response may be 8 MiB, so a count alone let a tab resent against a large answer hold
  # hundreds of megabytes. The last send is kept whatever its size: the pane is showing it.
  SEND_HISTORY_CAP   = 50
  SEND_HISTORY_BYTES = 64 * 1024 * 1024
  getter send_history = [] of SendEntry

  # The tab kinds whose request side `restore_send` can put back: a WebSocket tab (even one
  # sent as plain HTTP with `^V`, which still holds its frames), a gRPC or a decoded tab keeps
  # state the request text does not carry.
  def send_history_kind? : Bool
    !ws_content? && !@grpc_mode && !decode_mode?
  end

  private def remember_send(result : Repeater::Result) : Nil
    return unless send_history_kind? && (sent = @sent_request)
    target, text, http2, auto_cl, sni, http3 = sent
    @send_history << SendEntry.new(target, text, http2, auto_cl, sni, @tls_preset, result, Time.local, @result_stopped,
      http3, @answered.try(&.request), @sent_markers)
    @send_history.shift if @send_history.size > SEND_HISTORY_CAP
    held = @send_history.sum(0_i64, &.bytesize)
    while held > SEND_HISTORY_BYTES && @send_history.size > 1
      held -= @send_history.shift.bytesize
    end
  end

  # Put past send `entry` back: its request side in the editor and its response in the pane, the
  # one shown until now becoming the diff baseline as a fresh send's would. The tab goes dirty
  # so the restored request is what it saves. Returns why it could not, or nil.
  #
  # The request goes in through `replace_all` (one undoable edit, wire-exact like `set_text`)
  # rather than `apply_request_fields`, which would reset the undo stack and re-seed the draft
  # baselines from this text — on a captured tab that adopts an operator-typed `$ENV.X`
  # as the capture's own, and the next send puts it on the wire literally.
  def restore_send(entry : SendEntry) : String?
    return "a send is in flight" if inflight?
    return "hex mode active — leave it first" if request_hex?
    return "not on a WebSocket, gRPC or decoded tab" unless send_history_kind?
    before = retarget_state
    @target = entry.target
    @redirect_slot_off = nil # a restored send ends a followed chain's slot note
    @tcx = @target.size
    @sni = entry.sni || ""
    @scx = @sni.size
    @target_field = :url
    @http2 = entry.http2
    @http3 = entry.http3
    @auto_content_length = entry.auto_cl
    @tls_preset = Settings.tls_preset_normalize(entry.tls_preset)
    replace_with_sent(entry.request, entry.markers)
    # One undoable edit that also moved TARGET: undoing it takes TARGET back (`retarget_undone`),
    # and the records of the hops before it stay reachable for the undos after that one.
    record_retarget(before)
    @dirty = true
    self.sent_request = {entry.target, entry.request, entry.http2, entry.auto_cl, entry.sni, entry.http3}
    retire_result
    @result = entry.result
    text = entry.request.to_slice
    wire = entry.wire
    @answered = Answered.new(entry.target, wire || text, !wire.nil? && wire != text)
    @result_stopped = entry.stopped
    @result_times = nil
    @follows_peer = false
    reset_result_caches
    @resp_mode = :response unless @resp_mode == :diff && entry.result.ok? && diff_baseline?
    @scroll = 0
    resp_wrap_reset
    nil
  end

  # The starting scaffold for a hand-authored request (Repeater `^N`): a minimal
  # but immediately sendable HTTP/1.1 message the user edits in place.
  BLANK_TARGET    = "https://example.com"
  BLANK_HOST_LINE = "Host: example.com"
  BLANK_REQUEST   = "GET / HTTP/1.1\n#{BLANK_HOST_LINE}\nUser-Agent: gori\nAccept: */*\n\n"

  # The response/scroll/hex reset every fresh load or restore ends with: no result yet,
  # the pane caches dropped (`reset_result_caches` also resets the wrap memo), a clean tab.
  private def fresh_panes(focus : Symbol, diffable : Bool) : Nil
    @result = nil
    @answered = nil
    @result_times = nil
    @prev_result = nil
    @follows_peer = false
    reset_result_caches
    @focus = focus
    @resp_mode = :response
    @scroll = 0
    @diffable = diffable
    @loaded = true
    @dirty = false
    @req_hex_edit = nil # a fresh load/restore replaces the request → drop any hex buffer
    @scroll_req = 0
    forget_marker_steps
    forget_redirect_chain # and ends any followed redirect chain
  end

  # The target field seeded from a captured flow: its origin, caret at the end, and the
  # captured SNI when it differs from the host (`FlowRequest.seed_sni`) — dropping it sent a
  # saved session to whatever vhost the bare host answers for.
  private def seed_target(detail : Store::FlowDetail) : Nil
    @target = build_target(detail.row.scheme, detail.row.host, detail.row.port)
    @tcx = @target.size
    @sni = Repeater::FlowRequest.seed_sni(detail) || ""
    @scx = 0
    @target_field = :url
  end

  def load(detail : Store::FlowDetail) : Nil
    @flow_id = detail.row.id
    @evidence = true          # a CAPTURED request — see `evidence?`
    @markers_declared = false # a fresh capture: any § in it is the origin's (see markers_live?)
    @http2 = detail.http_version == "HTTP/2"
    @http3 = detail.http_version == "HTTP/3"
    seed_target(detail)
    @editor.set_text(origin_form_text(detail))
    adopt_evidence_env_seed
    @original = Repeater::MessageDiff::Baseline.new(detail.response_head, detail.response_body)

    fresh_panes(:request, diffable: true)
    reflect_content_length_in_editor if @auto_content_length
  end

  # Re-open a persisted tab (from the `repeaters` table) without a live FlowDetail.
  # Seeds the editable request + target + flags, and (V11) the LAST send response
  # when one was persisted — so a reopened tab shows it instead of "— not sent —".
  # Non-diffable on its own; a ^R-from-History tab regains its captured-original
  # diff baseline via a follow-up seed_original (the Runner re-fetches it from the
  # persisted flow_id). Clears @dirty so a synced/restored tab is never re-saved by
  # us — that would echo back to the peer.
  #
  # Project-open / brand-new-tab only. Live cross-session request sync must use
  # `apply_peer_request` — full restore resets focus to :request and drops the
  # in-memory response (response BLOBs are intentionally not on the reconcile poll).
  def restore(target : String, request : String, http2 : Bool, auto_cl : Bool,
              response_head : Bytes? = nil, response_body : Bytes? = nil,
              response_error : String? = nil, response_duration_us : Int64? = nil,
              sni : String = "",
              ws_messages : Array(Store::WsOutMessage)? = nil,
              ws_keep_key : Bool = false,
              ws_http_only : Bool = false,
              tls_preset : String? = nil,
              evidence : Bool = false,
              http3 : Bool = false, response_incomplete : Bool? = nil) : Nil
    @flow_id = nil
    # `@flow_id` is deliberately cleared on a restore (the row keeps the link, not the view), so
    # provenance has to arrive from the caller: the store row's `captured?`, which is the
    # same carrier `FuzzerView`/`MinerView` restore from. Without it a reopened capture
    # silently reverted to a draft on the next gori start.
    @evidence = evidence
    # …and provenance is all that arrives: the row holds the request TEXT and the flow id,
    # nothing that says which `§` in it the operator typed. Undeclared is the answer gori
    # can defend — see `markers_live?`. (A marked-up capture reopens with its markers inert
    # and the border chip saying so; ^T re-declares.)
    @markers_declared = false
    apply_request_fields(target, request, http2, auto_cl, sni, ws_messages, ws_keep_key, ws_http_only,
      tls_preset, http3)

    @original = nil
    # The pane a saved request is read and edited in. Only `load_blank` starts on TARGET: its
    # URL is a placeholder.
    fresh_panes(:request, diffable: false)
    @result = stored_result(response_head, response_body, response_error, response_duration_us, response_incomplete)
    @answered = Answered.new(target, request.to_slice, false)
    reflect_row_content_length(request)
  end

  # Request `number` of an old `%%%` tab, in a tab of its own: that tab's target, transport and
  # provenance (`Repeater::LegacyGroup`). A name it had is numbered, so the split ones stay told
  # apart; without one the request line already does that.
  def restore_split(src : RepeaterView, request : String, number : Int32) : Nil
    restore(src.target, request, src.http2?, src.auto_content_length?, sni: src.sni_override || "",
      tls_preset: src.tls_preset, evidence: src.evidence?, http3: src.http3?)
    adopt_evidence_env_seed(src.@evidence_env_seed)
    src.name.try(&.strip).presence.try { |n| @name = "#{n} (#{number})" }
  end

  # The persisted result: a head (success) or an error (failed send) marks a real stored
  # response; both nil → never sent → empty pane.
  private def stored_result(head : Bytes?, body : Bytes?, error : String?, duration_us : Int64?, incomplete : Bool?) : Repeater::Result?
    return nil unless head || error
    Repeater::Result.new(head || Bytes.empty, body, nil, duration_us || 0_i64, error, incomplete: !!incomplete)
  end

  # Has this tab shown any answer, or sent anything, since it was loaded?
  def answered? : Bool
    !@result.nil? || !@live_result.nil? || !@sent_request.nil?
  end

  # Did a peer put another request or target in this tab since the last send from here? Its
  # answers are then the ones that belong beside that request.
  getter? follows_peer : Bool = false

  # The row's answer as the reconcile poll last saw it: request digest, duration, size and completeness.
  # Enough to tell a new answer from the old one without reading the body.
  property stored_answer : {String?, Int64?, Int64?, Bool?}? = nil

  # The answer another process stored for this session: into a pane that never held one, or in
  # place of the answer to a request this tab no longer holds (`follows_peer?`). The replaced one
  # becomes the diff baseline, as a send's does.
  def adopt_response(head : Bytes?, body : Bytes?, error : String?, duration_us : Int64?, incomplete : Bool?) : Nil
    return if inflight? || (answered? && !follows_peer?)
    return unless result = stored_result(head, body, error, duration_us, incomplete)
    retire_result
    @result = result
    @result_times = nil
    @result_stopped = false
    @sent_request = nil # what this tab sent got another answer; Follow redirect reads the pair
    @answered = Answered.new(@target, request_text.to_slice, false)
    reset_result_caches
    @resp_mode = :response unless @resp_mode == :diff && result.ok? && diff_baseline?
    @scroll = 0
    resp_wrap_reset
  end

  # A request still HELD at Intercept (Send flow to… → Repeater). The held bytes are a client's,
  # so the tab is EVIDENCE exactly as a capture off History is, but its literal baseline is
  # `held` (what the client sent) rather than `request` (what the editor holds now): a `$NAME`
  # the client sent stays literal, and one the operator typed into the held message before
  # sending it here is a reference — the Intercept editor's own per-name rule (#1416), carried
  # across. There is no flow yet, so the caller keeps the tab session-only: a restored row
  # reads its provenance off `flow_id` and would reopen this as a draft.
  def load_held(target : String, request : String, held : String, http2 : Bool, auto_cl : Bool,
                held_id : Int64? = nil, http3 : Bool = false) : Nil
    load_captured(target, request, held, http2, auto_cl, http3: http3)
    @held_id = held_id
    focus_pane(:request)
  end

  # A request somebody else's bytes are in, with no flow row to read them back from: a frozen
  # evidence copy, a Fuzzer or Miner result, a path a page's JavaScript names. `captured` is the
  # text whose `$NAME`s are not the operator's; a `§` anywhere in the request is data.
  def load_captured(target : String, request : String, captured : String, http2 : Bool, auto_cl : Bool,
                    sni : String = "", tls_preset : String? = nil, http3 : Bool = false) : Nil
    restore(target, request, http2, auto_cl, sni: sni, tls_preset: tls_preset, evidence: true, http3: http3)
    adopt_evidence_env_seed(captured)
    # Measured again under the held baseline: `restore`'s pass ran with the edited text as the
    # baseline, which reads a typed `$NAME` as literal.
    reflect_content_length_in_editor if @auto_content_length
  end

  # Live request-side sync (reconcile poll). Updates target/request/flags from the
  # shared row WITHOUT wiping the session-local response, focus, scroll, or resp
  # mode. Full restore() was wrong here: it always reset the focus and cleared
  # @result (reconcile never carries response BLOBs), so a post-send data_version
  # bump or a peer request edit looked like "send reset the response to Target".
  def apply_peer_request(target : String, request : String, http2 : Bool, auto_cl : Bool,
                         sni : String = "",
                         ws_messages : Array(Store::WsOutMessage)? = nil,
                         ws_keep_key : Bool = false,
                         ws_http_only : Bool = false,
                         tls_preset : String? = nil,
                         evidence : Bool = false,
                         http3 : Bool = false,
                         *, reseeds : Bool = evidence) : Nil
    # A captured tab whose row names no flow (`load_captured`) keeps what it was opened with: the
    # row's text holds what the operator typed since, beside the captured names. With a flow the
    # caller reads them back from it (`reseeds`).
    seed = @evidence_env_seed if @evidence && !reseeds
    @follows_peer ||= @target != target || !request_text_matches?(request)
    @evidence = evidence || !seed.nil?
    # A peer's row carries the same two facts a restore does, so the same answer: see restore.
    @markers_declared = false unless seed
    apply_request_fields(target, request, http2, auto_cl, sni, ws_messages, ws_keep_key, ws_http_only,
      tls_preset, http3, seed)
    @req_hex_edit = nil
    # Leave @result / @prev_result / @focus / @scroll / @resp_mode / @original alone. The answer
    # stays beside the new request as it does after a local edit, until the peer sends it too
    # (`adopt_response`).
    reflect_row_content_length(request)
  end

  # True when the live view's request-side fields match a store row (reconcile skip).
  # Normalizes empty SNI: view.sni_override is nil when blank, but older/peer rows
  # may store "" — those must compare equal or every poll re-applies needlessly.
  # The request compare is now EXACT (`request_text` is wire form, `set_text`'s exact
  # inverse), so a store row holding wire CRLF — MCP create_repeater / import / a peer —
  # matches without normalizing anything away. That normalization existed because the
  # TextArea could only hold LF, which made the compare LF-vs-CRLF false on EVERY poll and
  # slammed the request caret back to the top of the pane on every capture tick. It also
  # made the compare blind to a pure line-ending difference, which is a real edit now.
  # (FuzzerView#session_side_matches? still normalizes — its template is a document, not
  # a captured message, and it is persisted from `#text`.)
  #
  # `ws_http_only` is compared for the same reason `ws_keep_key` is: it is a stored,
  # cross-session request-side field, so a peer's `^V` has to converge here. Leaving it out
  # meant the poll saw the row as unchanged and the override never crossed sessions.
  #
  # `tls_preset` is compared for the same reason, and NORMALISED on both sides. `@tls_preset`
  # was already put through `tls_preset_normalize` by `apply_request_fields`, so comparing it
  # against a raw row value is comparing two different spellings of one policy: a row holding
  # `"Chrome "` (a hand edit, another writer, a future version) could never equal the view's
  # `"chrome"`, `reconcile` would see it as changed on EVERY poll, and `apply_peer_request`
  # would slam the caret forever — the exact failure this comparison exists to prevent. `""`
  # and nil fold together for the same reason they do for SNI.
  #
  # The one sanctioned inexact match is `@row_reflection`: a pane that still holds exactly
  # what auto Content-Length made of THIS row on open is that row (see
  # `reflect_row_content_length`).
  def request_side_matches?(target : String, request : String, http2 : Bool, auto_cl : Bool,
                            sni : String?, ws_keep_key : Bool = false,
                            ws_http_only : Bool = false, tls_preset : String? = nil,
                            http3 : Bool = false) : Bool
    request_fields_match?(target, http2, auto_cl, sni, ws_keep_key, ws_http_only, tls_preset, http3) &&
      request_text_matches?(request)
  end

  # The same answer for the row's stored bytes, which the reconcile poll asks of every tab on
  # every commit. Serialising the whole pane to compare it with a row that did not move was
  # O(all repeater bytes) per tick (15 MB of repeaters: ~36 ms of every poll), so a row equal
  # byte for byte to the one this pane last matched, at the same editor revision, is answered
  # with a memcmp. Any edit moves `TextArea#edits` and any re-seed goes through `set_text`,
  # which moves it too.
  def request_side_matches?(target : String, request : Bytes, http2 : Bool, auto_cl : Bool,
                            sni : String?, ws_keep_key : Bool = false,
                            ws_http_only : Bool = false, tls_preset : String? = nil,
                            http3 : Bool = false) : Bool
    return false unless request_fields_match?(target, http2, auto_cl, sni, ws_keep_key, ws_http_only, tls_preset, http3)
    rev = @editor.edits
    if (m = @matched_row) && m[1] == rev && m[0] == request && hex_buffer_text.nil?
      return true
    end
    return false unless request_text_matches?(String.new(request))
    @matched_row = hex_buffer_text.nil? ? {request, rev} : nil
    true
  end

  private def request_fields_match?(target : String, http2 : Bool, auto_cl : Bool, sni : String?,
                                    ws_keep_key : Bool, ws_http_only : Bool, tls_preset : String?,
                                    http3 : Bool) : Bool
    # `http2` folded as `apply_request_fields` folds it, or a row naming both would never match.
    @target == target && @http2 == (http2 && !http3) && @http3 == http3 && @auto_content_length == auto_cl &&
      @ws_keep_key == ws_keep_key && @ws_http_only == ws_http_only &&
      @tls_preset == Settings.tls_preset_normalize(tls_preset) &&
      (sni_override || "") == (sni || "")
  end

  private def request_text_matches?(request : String) : Bool
    text = request_text
    text == request || @row_reflection == {request, text}
  end

  # Auto Content-Length on a stored row whose header disagrees with its body: the pane shows
  # the reflected length and the tab stays clean, because the row is the operator's bytes and
  # opening it must not rewrite them (P7). That left pane != row, so the reconcile poll read
  # the row as a peer change on EVERY tick and `apply_peer_request` reset the caret, scroll,
  # undo and selection forever. The pair lets `request_side_matches?` see the pane is still
  # this row, reflected — and stops matching the moment the operator edits.
  private def reflect_row_content_length(request : String) : Nil
    reflect_content_length_in_editor if @auto_content_length
    text = request_text
    @row_reflection = text == request ? nil : {request, text} # equal needs no exception, and no copy kept
  end

  # Shared request/target/flag write used by restore (full) and apply_peer_request (soft).
  private def apply_request_fields(target : String, request : String, http2 : Bool, auto_cl : Bool,
                                   sni : String,
                                   ws_messages : Array(Store::WsOutMessage)?,
                                   ws_keep_key : Bool = false,
                                   ws_http_only : Bool = false,
                                   tls_preset : String? = nil,
                                   http3 : Bool = false,
                                   seed : String? = nil) : Nil
    @ws_keep_key = ws_keep_key
    # "" is nil here (a row written as empty means "no override"), and the name is folded to
    # the spelling the dial and the cache key see — so a hand-edited `"Chrome "` and a cycled
    # `"chrome"` are one policy rather than two SSL contexts.
    @tls_preset = Settings.tls_preset_normalize(tls_preset)
    @http2 = http2 && !http3 # one transport: a row that names both is on HTTP/3, which wins
    @http3 = http3
    @target = target
    # A request put in from elsewhere ends a followed chain's slot note. The retarget records
    # stay: when the text is unchanged the editor keeps its undo stack, and a record is only
    # ever consulted against the text and TARGET it was written for.
    @redirect_slot_off = nil
    @tcx = @target.size
    @sni = sni
    @scx = @sni.size
    @target_field = :url

    # `replayable?`, so a stored RFC 8441 handshake restores as the WebSocket tab it is (#733).
    is_ws = !ws_messages.nil? || Repeater::WsEngine.replayable?(request)
    # The stored override only means anything on a tab that HOLDS a handshake; a row that
    # carries it without one (a request edited out of upgrade shape by a peer) reads as the
    # plain HTTP tab it now is, rather than a tab claiming to override a mode it isn't in.
    @ws_http_only = is_ws && ws_http_only
    if is_ws
      @ws_mode = true
      @ws_upgrade = request.to_slice
      # Only rewrite the editor when the text ACTUALLY changed: set_text resets the caret
      # + scroll and clears the undo stack, so a soft reconcile poll (apply_peer_request)
      # that only touched a non-text field must not disturb the pane. `wire_text` is
      # set_text's exact inverse, so this is the precise "would set_text be a no-op?" test —
      # no normalization, and a line-ending-only difference is honoured as the edit it is.
      # (Normalizing here would compare unequal on EVERY poll once the store round-trips
      # wire form exactly, and slam the caret.)
      @editor.set_text(request) if @editor.wire_text != request
      seed_ws_out(ws_messages || [] of Store::WsOutMessage)
      # The MESSAGES card is the one the operator wants on a WS tab — but it is not DRAWN
      # under the override (`req_split?` is false there), so parking the active sub-pane on
      # it would leave the request column focused on a card that does not exist.
      @req_pane = ws_mode? ? :decoded : :envelope
    else
      @ws_mode = false
      @editor.set_text(request) if @editor.wire_text != request
    end

    @auto_content_length = auto_cl
    adopt_evidence_env_seed(seed || @editor.wire_text)
    @loaded = true
    @dirty = false
  end

  # Re-seed the captured-original diff baseline for a ^R-from-History tab that was
  # reopened/synced via restore() (which is non-diffable on its own). The source
  # flow's response lives in `flows`; the Runner re-fetches it by the persisted
  # flow_id and hands the bytes here, mirroring what load() sets. No-op when the
  # source flow captured no response (nothing to diff against).
  def seed_original(head : Bytes?, body : Bytes?) : Nil
    return unless head
    @original = Repeater::MessageDiff::Baseline.new(head, body)
    @diffable = true
    @diff_lines_cache = nil # the baseline changed → drop any memoized diff
  end

  # Open a hand-authored request not tied to any captured flow (Repeater `^N`).
  # Seeds the editable scaffold so the user can immediately tweak and send;
  # there is no original response, so the result stays in plain response mode
  # rather than diffing against nothing. Focus starts on the target field — the
  # scaffold URL is a placeholder you almost always change first.
  def load_blank : Nil
    @flow_id = nil
    @evidence = false         # ^N: a draft the operator is about to type
    @markers_declared = false # moot on a draft (markers_live? is true either way) — kept in lockstep
    @http2 = false
    @http3 = false
    @target = BLANK_TARGET
    @link_host_to_target = true # first target edit mirrors into the Host header (see the field)
    @tcx = @target.size
    @sni = ""
    @scx = 0
    @target_field = :url
    @editor.set_text(BLANK_REQUEST)
    @original = nil
    fresh_panes(:target, diffable: false)
  end

  # Content-only clone for the sub-tab strip "Duplicate" action. Copies the editable
  # request (all modes: HTTP / WS / gRPC / SAML / GraphQL), flags, last response, and
  # chip name (+ " copy"). Drops source flow linkage, inflight state, and scroll/cursor.
  def duplicate_from(src : RepeaterView) : Nil
    @flow_id = nil
    @evidence = src.evidence?                 # the same bytes carry the same provenance
    @markers_declared = src.@markers_declared # …and the same reading of their §
    @own_chains = src.@own_chains.dup
    # …and of their `$NAME`, carried as the SEED BYTES so the clone re-derives its baseline on a
    # grammar flip exactly as its source does — and so the clone's own EDITOR learns the literal
    # set, which a copy of the derived name set never gave it.
    adopt_evidence_env_seed(src.@evidence_env_seed)
    @http2 = src.@http2
    @http3 = src.@http3
    @target = src.@target
    @tcx = @target.size
    @sni = src.@sni
    @scx = @sni.size
    @target_field = :url
    @auto_content_length = src.@auto_content_length
    @ws_keep_key = src.@ws_keep_key
    @ws_deflate = src.ws_deflate?
    @ws_heartbeat = src.@ws_heartbeat # a connect knob, so the clone opens the session its source would
    # A clone never inherits the live socket: one session per tab (#1630). `@ws_session`
    # stays at its `nil` default here, so a duplicate (or re-send) opens a fresh one.
    @tls_preset = src.@tls_preset # a send knob, so the clone sends the handshake its source would
    @name = SubtabClone.copy_name(src.@name)

    @ws_mode = src.@ws_mode
    @ws_http_only = src.@ws_http_only # a duplicate opens on the transport its source is on
    @ws_upgrade = src.@ws_upgrade.try(&.dup)
    @ws_result = nil
    @ws_lines_cache = nil

    @grpc_mode = src.@grpc_mode
    @grpc_body = src.@grpc_body.dup
    @grpc_msg_count = src.@grpc_msg_count
    @grpc_reframable = src.@grpc_reframable
    @grpc_reframe = src.@grpc_reframe # a send knob, so the clone sends what the source would
    @grpc_compressed = src.@grpc_compressed
    @grpc_encoding = src.@grpc_encoding
    @grpc_recompressed = src.@grpc_recompressed
    @grpc_plain = nil # re-inflated from the copied payload on first ask
    # Carry any hex-edited payload into the clone, including one still in an open ^X buffer.
    @grpc_payload = (src.@grpc_mode && (h = src.@req_hex_edit)) ? h.to_bytes.dup : src.@grpc_payload.dup
    # `@grpc_web_text` and the residual decide HOW the body is framed on the wire
    # (`grpc_send_body`): grpc-web-text base64-encodes the 5-byte-prefixed frame, plain gRPC
    # does not. Omitting them left the clone at the `false` default, so a duplicated
    # `application/grpc-web-text` tab sent raw binary framing (and, with reframe off,
    # `grpc_stale_frame` read the first five BASE64 characters as the length prefix) — a
    # request the source would never send.
    @grpc_web_text = src.@grpc_web_text
    @grpc_req_residual = src.@grpc_req_residual
    @grpc_lines_cache = nil

    @decode_kind = src.@decode_kind
    @saml_param = src.@saml_param
    @saml_binding = src.@saml_binding
    @saml_location = src.@saml_location
    @saml_raw = src.@saml_raw.dup
    @saml_base = src.@saml_base # so the clone's next variant starts where its source's would
    @saml_placed = src.@saml_placed.dup
    @saml_last_attack = src.@saml_last_attack
    @saml_name_id = src.@saml_name_id
    @graphql_location = src.@graphql_location
    @req_pane = src.@req_pane
    @decoded.set_text(src.@decoded.wire_text)
    @decoded_dirty = src.@decoded_dirty
    @ws_out_seed = src.@ws_out_seed
    @ws_out_edited = src.@ws_out_edited

    # Hex-mode buffer is authoritative while set — snapshot it into the text editor
    # so the clone is plain text (no shared hex cursor state).
    enter_field_list_mode if src.field_list_mode?
    @editor.set_text(src.request_text)
    @req_hex_edit = nil
    @scroll_req = 0

    if res = src.@result
      @result = Repeater::Result.new(
        res.head.dup, res.body.try(&.dup), res.response,
        res.duration_us, res.error, res.incomplete?)
    else
      @result = nil
    end
    @answered = src.@answered
    @result_stopped = src.@result_stopped
    @result_times = src.@result_times.try(&.dup)
    @prev_result = nil
    @original = nil
    @diffable = false
    reset_result_caches

    @focus = :request
    @resp_mode = :response
    @scroll = 0
    resp_wrap_reset
    @loaded = true
    # To be saved, for a kind that can be. One that cannot is as edited as its source.
    @dirty = src.dirty? || !session_only?
    @inflight = false
    @chain_focused = false
    @chain_marker_cursor = 0
    @request_mode = InputMode::Read
    @target_mode = InputMode::Read
  end

  # What Reopen closed tab brings back of `src`: the content a duplicate takes, under the tab's
  # own name and tags. The links, the send history and a WebSocket transcript went with the tab.
  def reopen_from(src : RepeaterView) : Nil
    duplicate_from(src)
    @name = src.@name
    @tags = src.tags.dup
  end

  # The bytes a closed tab keeps in memory.
  def held_bytes : Int64
    res = @result
    ClosedSubtabs.size_of(request_text, @decoded.wire_text, @target, @grpc_payload, res.try(&.head), res.try(&.body)) +
      ws_out_messages_raw.sum(0_i64, &.payload.size.to_i64)
  end
end
