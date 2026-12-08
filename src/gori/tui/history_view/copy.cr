# Copy-as menus for the History list and the open detail.
# Reopens Gori::Tui::HistoryView (see tui/history_view.cr).
class Gori::Tui::HistoryView
  # The "copy as X" menu for the open detail pane: {picker title, options}. REQUEST
  # offers url/headers/body/cookies/curl/raw (parsed from the captured bytes + the
  # flow's target URL); RESPONSE offers status+headers/body/raw. Decoded panes
  # (SAML/JWT/…) and the hex dump have no format variants — an empty list there lets
  # the runner fall back to the plain selection copy.
  # Max flows a BYTE-CARRYING copy format (curl/raw) will span. ⇧T over a filtered list can
  # mark up to PAGE rows, and concatenating a thousand full head+body pairs into one
  # clipboard string is not a copy anyone asked for — above this those rows simply aren't
  # offered (CopyMenu already drops formats that don't apply). URLs/hosts stay uncapped:
  # they're a line each, and "the URLs of everything I marked" is the whole point.
  COPY_BYTES_CAP = 20

  # "Copy as…" for the LIST (#442) — the detail's twin above works per pane; this one works
  # per TARGET SET. One flow gets exactly the familiar single-message format list (so a
  # single-target copy-as behaves identically to the drill-in's REQUEST pane); N flows get
  # the set-shaped formats, since "copy the URLs" is what marking 12 rows is for.
  def list_copy_as_menu(store : Store, ids : Array(Int64)) : {String, Array(CopyMenu::Option)}
    return {"COPY AS", [] of CopyMenu::Option} if ids.empty?
    # Resolved ONCE per copy action, here, where the store is already in hand. A copy is a
    # keystroke, so this is one indexed read of the project's settings row plus a profile
    # compile — and resolving it here keeps the view free of the policy, which is what lets
    # the whole menu below stay written against an ordinary `FlowDetail`.
    redactor = Redact::Policy.ambient(store)
    if ids.size == 1
      # Resolved through the store, not @rows: a mark can outlive the visible window.
      d = store.get_flow(ids.first)
      return {"COPY AS", [] of CopyMenu::Option} unless d
      d, redacted_count = redacted(d, redactor)
      req = request_wire(d)
      opts = CopyMenu.request_options(req, copy_target(d), code_wire: code_wire(d))
      # …plus the response, on the same 's' key the multi-flow set uses. Without it, marking a
      # SECOND flow would be the only way to reach the raw response, and the guide advertises
      # the format unconditionally. 's' rather than response_options' own keys because those
      # collide with the request list's 'h'/'b'/'r', and CopyPicker dispatches on unique keys.
      if bytes = combine_bytes(d.response_head, d.response_body)
        opts << CopyMenu::Option.new("Raw response", 's', String.new(bytes))
      end
      if pair = pair_option(d, req)
        opts << pair
      end
      llm_option(d).try { |o| opts << o }
      title = CopyMenu.sanitized_title("COPY REQUEST AS", redactor && redacted_count)
      return {CopyMenu.truncated_title(title, d.request_body_truncated?), opts}
    end
    # URLs and the host list need only the ROW, so read flow_row here — get_flow pulls the
    # full request+response bodies (2 MiB each), and ⇧T can hand this a full PAGE of marks.
    # Loading a thousand bodies to print a thousand URLs would freeze the render loop for the
    # duration of the keypress. The byte-carrying formats below load bodies only INSIDE the cap.
    rows = ids.compact_map { |id| store.flow_row(id) }
    return {"COPY AS", [] of CopyMenu::Option} if rows.empty?
    opts = [] of CopyMenu::Option
    urls = rows.map(&.url).reject(&.empty?)
    opts << CopyMenu::Option.new("URLs", 'u', urls.join('\n')) unless urls.empty?
    hosts = rows.map(&.host).reject(&.empty?).uniq!
    opts << CopyMenu::Option.new("Host list", 'h', hosts.join('\n')) unless hosts.empty?
    # Only the byte-carrying rows can carry a body, so only they can be sanitized — and when
    # the set is over the cap there are none, which is why the heading is marked off `bytes`
    # and not off `redactor`: a URL list that says SANITIZED would be claiming a profile ran
    # over something it never saw.
    bytes = rows.size <= COPY_BYTES_CAP ? byte_copy_options(store, ids, redactor) : nil
    bytes.try { |(rows_opts, _, _)| opts.concat(rows_opts) }
    title = CopyMenu.sanitized_title("COPY #{rows.size} FLOWS AS", redactor && bytes.try(&.[1]))
    {CopyMenu.truncated_title(title, bytes.try(&.[2])), opts}
  end

  # The detail a COPY works from: the captured one, or the sanitized derivative when this
  # project redacts by default (#1035), plus how many values went. Sanitizing the DETAIL and
  # not each option is what keeps every row below honest at once — url/headers/body/cookies,
  # the five client-code snippets, the raw message and the req+res pair are all derived from
  # these bytes, so there is no row that can be forgotten.
  private def redacted(d : Store::FlowDetail,
                       redactor : Redact::Matcher?) : {Store::FlowDetail, Int32}
    m = redactor || return {d, 0}
    clean, report = Redact::Wire.flow(d, m)
    {clean, report.count}
  end

  # curl / raw-request / raw-response across the set, the redaction count, and whether any
  # request body in it was cut at the capture cap. Only called within COPY_BYTES_CAP, so
  # this is the one place that loads N full details.
  private def byte_copy_options(store : Store, ids : Array(Int64),
                                redactor : Redact::Matcher?) : {Array(CopyMenu::Option), Int32, Bool}
    redacted_count = 0
    details = ids.compact_map do |id|
      d = store.get_flow(id) || next nil
      clean, n = redacted(d, redactor)
      redacted_count += n
      clean
    end
    opts = [] of CopyMenu::Option
    # cURL comes from the SAME serialiser the single-flow path uses, via the narrow entry point
    # — request_options would allocate the headers/body/raw variants per flow too, several extra
    # copies of a multi-MiB body, for one line we keep.
    curls = details.compact_map { |d| CopyMenu.curl_text(code_wire(d), copy_target(d)) }
    opts << CopyMenu::Option.new("cURL", 'l', curls.join("\n\n")) unless curls.empty?
    # A raw HTTP message contains blank lines, so joining on one would be ambiguous about
    # where a message ends — each gets a labelled separator line instead. The message bytes
    # themselves are untouched (P7).
    {"Raw requests" => 'r', "Raw responses" => 's'}.each do |label, key|
      parts = details.compact_map do |d|
        bytes = key == 'r' ? combine_bytes(d.request_head, d.request_body) : combine_bytes(d.response_head, d.response_body)
        bytes ? "#{copy_separator(d.row)}\n#{String.new(bytes)}" : nil
      end
      opts << CopyMenu::Option.new(label, key, parts.join("\n\n")) unless parts.empty?
    end
    # The per-flow exchange (single-flow 'p'): request then response under one separator,
    # so a marked set pastes as N complete transactions rather than two disjoint lists.
    # A flow still in flight has no response — it contributes its request alone.
    pairs = details.compact_map do |d|
      next nil unless req = combine_bytes(d.request_head, d.request_body)
      res = combine_bytes(d.response_head, d.response_body)
      body = res ? "#{String.new(req)}\n\n#{String.new(res)}" : String.new(req)
      "#{copy_separator(d.row)}\n#{body}"
    end
    opts << CopyMenu::Option.new("Req + Res pairs", 'p', pairs.join("\n\n")) unless pairs.empty?
    {opts, redacted_count, details.any?(&.request_body_truncated?)}
  end

  # The whole exchange — request, one blank line, response — both messages verbatim (P7).
  # Neither raw variant carries it, and it is what actually goes into a ticket or a note.
  # Offered wherever a SINGLE flow is in hand: the list menu and BOTH detail panes. The
  # detail's pane-local format list describes what that pane SHOWS; it is not a rule that
  # the exchange has to be reassembled by hand, and a flow you are staring at is exactly
  # when you want it whole. `req` is passed in where the caller already built it.
  private def pair_option(d : Store::FlowDetail, req : String? = nil) : CopyMenu::Option?
    request = req || request_wire(d)
    return nil if request.empty?
    res = combine_bytes(d.response_head, d.response_body)
    return nil unless res
    CopyMenu::Option.new("Req + Res pair", 'p', "#{request}\n\n#{String.new(res)}")
  end

  # An LLM API call as a Markdown transcript (#1912), offered wherever `pair_option` is and on
  # the LLM pane itself. `gori run show --format transcript` prints the same text.
  private def llm_option(d : Store::FlowDetail) : CopyMenu::Option?
    LlmCall.transcript(d.request_head, d.request_body, d.response_head, d.response_body).try do |text|
      CopyMenu::Option.new("LLM transcript", 't', text)
    end
  end

  private def request_wire(d : Store::FlowDetail) : String
    String.new(combine_bytes(d.request_head, d.request_body) || Bytes.empty)
  end

  # What the cURL / code rows serialize — see `CopyMenu.request_options`'s `code_wire`.
  private def code_wire(d : Store::FlowDetail) : String
    String.new(combine_bytes(Repeater::FlowRequest.export_head(d), d.request_body) || Bytes.empty)
  end

  private def copy_target(d : Store::FlowDetail) : String
    Repeater::FlowRequest.build_target(d.row.scheme, d.row.host, d.row.port)
  end

  private def copy_separator(row : Store::FlowRow) : String
    "===== flow ##{row.id} #{row.method} #{row.url} ====="
  end

  def detail_copy_as_menu(redactor : Redact::Matcher? = nil) : {String, Array(CopyMenu::Option)}
    detail = @detail
    return {"COPY AS", [] of CopyMenu::Option} unless detail
    detail, count = redacted(detail, redactor)
    # nil when no profile ran, which is what the heading needs to tell them apart.
    marked = redactor ? count : nil
    case @detail_pane
    when :request
      wire = String.new(combine_bytes(detail.request_head, detail.request_body) || Bytes.empty)
      row = detail.row
      target = Repeater::FlowRequest.build_target(row.scheme, row.host, row.port)
      opts = CopyMenu.request_options(wire, target, code_wire: code_wire(detail))
      if pair = pair_option(detail, wire)
        opts << pair
      end
      llm_option(detail).try { |o| opts << o }
      {CopyMenu.truncated_title(CopyMenu.sanitized_title("COPY REQUEST AS", marked),
        detail.request_body_truncated?), opts}
    when :response
      head = detail.response_head
      opts = if head
               body = detail.response_body
               CopyMenu.response_options(String.new(head), body ? String.new(body) : "")
             else
               [] of CopyMenu::Option
             end
      # …and the exchange, on the same 'p' as everywhere else — the response pane is where
      # you decide a flow is worth reporting, and the request half is one pane away.
      if pair = pair_option(detail)
        opts << pair
      end
      llm_option(detail).try { |o| opts << o }
      {CopyMenu.sanitized_title("COPY RESPONSE AS", marked), opts}
    when :llm
      {CopyMenu.sanitized_title("COPY AS", marked), [llm_option(detail)].compact}
    else
      {"COPY AS", [] of CopyMenu::Option}
    end
  end
end
