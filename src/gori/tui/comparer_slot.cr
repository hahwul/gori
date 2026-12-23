require "../url"
require "./theme"
require "../store/models"
require "../repeater/message_diff"
require "../repeater/exchange_meta"

module Gori::Tui
  # ONE side of a Comparer comparison.
  #
  # A slot used to BE a `Store::FlowDetail`, which is why the tab could only ever diff two
  # CAPTURED flows: the flow picker and History's handoff are the only two things in the tree
  # that hand one over. A Repeater send, a Fuzz result and a Sitemap endpoint all hold the
  # same two messages and no flow row to wrap them in, so none of them could reach the
  # Comparer at all — the operator had to find the capture the send happened to leave behind
  # (and a Repeater/WS/gRPC tab leaves none: those are session-only, `db_id` nil).
  #
  # So a slot is the BYTES plus whatever labelling the source can supply, and `from_flow` is
  # one constructor among several. The meta readout (status · size · time) rides here too:
  # it is per-side data, and every source that can name its bytes can name those as well.
  class ComparerSlot
    getter label : String  # short chip text: "GET /path", or what the source called these bytes
    getter method : String # sub-tab filter subject (`method:`)
    getter target : String # full URL when known — the sub-tab filter's `host:` subject
    getter host : String   # authority alone, for the header summary
    getter path : String   # origin-form path, for the header summary
    # Where these bytes came from, when it is not the capture history: "repeater", "fuzz", …
    # Shown as a header prefix so an A/B pair of a captured flow against a live re-send says
    # which side is which — the two otherwise render identically.
    getter source : String?
    # status · size · time — the shared value every surface states (see `Repeater::ExchangeMeta`).
    getter meta : Repeater::ExchangeMeta
    getter flow_id : Int64? # the capture this came from, when it came from one
    # The SOURCE named these bytes itself, rather than `label` being the method + path
    # rebuilt. It matters to `summary`: a source whose rows share one target — a fuzz run,
    # where every row is "GET /api" — cannot be told apart by the derived name, so the name
    # it DID supply has to ride the A/B header too and not just the sub-tab chip.
    getter named : Bool

    def initialize(@label, @method, @target, @host, @path, @meta, *,
                   @source = nil, @flow_id = nil, @named = false,
                   @request_head : Bytes? = nil, @request_body : Bytes? = nil,
                   @response_head : Bytes? = nil, @response_body : Bytes? = nil,
                   @error : String? = nil, @text : Array(String)? = nil,
                   @request_cut : Bool = false, @response_cut : Bool = false)
      @req_lines = nil.as(Array(String)?)
      @resp_lines = nil.as(Array(String)?)
    end

    # A captured flow — the original (and still the most common) slot source.
    #
    # `source` names where the capture came from when that is not "this project's history":
    # the retest diff (`DiffController`) fills both slots from two DIFFERENT projects, and
    # the two sides render identically without it — same method, same host, same path, which
    # is precisely why they are being compared.
    def self.from_flow(d : Store::FlowDetail, *, source : String? = nil) : ComparerSlot
      row = d.row
      new(
        "#{row.method} #{Url.origin_path(row.target)}",
        row.method, row.url, Gori::Url.authority(row.scheme, row.host, row.port), Url.origin_path(row.target),
        Repeater::ExchangeMeta.of(row), source: source, flow_id: row.id,
        request_head: d.request_head, request_body: d.request_body,
        response_head: d.response_head, response_body: d.response_body, error: d.error,
        request_cut: d.request_body_truncated?, response_cut: d.response_body_truncated?)
    end

    # A live exchange that was never captured as a flow: a Repeater send, a Fuzz result.
    # `status`/`duration_us` come from the sender, which measured them; the size is the
    # response it actually holds, head + wire body — `FlowRow#response_size`'s measure, so a
    # live send diffed against its own captured flow reads a size delta of 0 and not the
    # head's length.
    def self.from_exchange(source : String, method : String, url : String,
                           request_head : Bytes?, request_body : Bytes?,
                           response_head : Bytes?, response_body : Bytes?, *,
                           status : Int32? = nil, duration_us : Int64? = nil,
                           error : String? = nil, flow_id : Int64? = nil,
                           size : Int64? = nil, label : String? = nil,
                           request_cut : Bool = false, response_cut : Bool = false) : ComparerSlot
      host, path = split_url(url)
      # A sender may hand over its origin alone; the request line says what was asked for.
      path = target_of(request_head) || path
      # `label` overrides the method+path chip for a source whose rows are not told apart by
      # their target — every row of a fuzz run shares one, and the payload is what names it.
      # `size` likewise overrides the held body's length: a sender that measured the response
      # knows how long it was even when it kept no bytes (a fuzz run without `keep bodies`),
      # and 0 B would be a claim about the origin that nothing observed.
      if response_head || response_body
        size ||= (response_head.try(&.size) || 0).to_i64 + (response_body.try(&.size) || 0).to_i64
      end
      meta = Repeater::ExchangeMeta.of(status, size, duration_us, error)
      new(label || "#{method} #{path}", method, url, host, path, meta,
        source: source, flow_id: flow_id, named: !label.nil?,
        request_head: request_head, request_body: request_body,
        response_head: response_head, response_body: response_body, error: error,
        request_cut: request_cut, response_cut: response_cut)
    end

    # An immutable Evidence snapshot. Unlike a live source, every byte needed by the diff
    # survives independently of History pruning or Repeater deletion.
    def self.from_evidence(ev : Store::IssueEvidence) : ComparerSlot
      m = ev.meta
      from_exchange("evidence", m.method, m.url,
        ev.request_head, ev.request_body, ev.response_head, ev.response_body,
        status: m.status, duration_us: m.duration_us, error: m.error,
        label: "##{m.id}",
        request_cut: m.request_truncated?, response_cut: m.response_truncated?)
    end

    # The display lines of the requested half. Memoized per half: a rebuild (rows +
    # syntax overlay) and a theme reshade must not re-decode/-scrub/-split the same body.
    def lines(pane : Symbol) : Array(String)
      if t = @text
        return t
      end
      if pane == :request
        @req_lines ||= Repeater::MessageLines.of(@request_head, @request_body, decode: false)
      else
        @resp_lines ||= Repeater::MessageLines.of(@response_head, @response_body, decode: true, error: @error)
      end
    end

    # The requested half as the diff engine takes it: the response's body already decoded, the
    # request's as it is on the wire. nil for a slot that holds only text.
    def side(pane : Symbol) : Repeater::MessageDiff::Side?
      return nil if @text
      if pane == :request
        Repeater::MessageDiff::Side.new(@request_head, @request_body)
      else
        Repeater::MessageDiff::Side.decoded(@response_head, @response_body, @error)
      end
    end

    # Whether the capture cap cut this half's stored body — then its lines are a PREFIX, and a
    # diff that finds no change in them has not shown the two bodies match (the rule MCP
    # `compare_flows` and `gori run compare` report as `source_truncated`).
    def cut?(pane : Symbol) : Bool
      pane == :request ? @request_cut : @response_cut
    end

    # Live, so a theme switch reshades a slot that was built under the old one.
    def status_color : Color
      return Theme.red if @meta.errored?
      Theme.status_color(@meta.status)
    end

    # Header line, left of the meta readout. The source prefix only appears when the bytes
    # did NOT come from the capture history.
    #
    # A source-supplied name leads, because it is the half that TELLS THE TWO SIDES APART and
    # the half a narrow column truncates away last: two rows of one fuzz run rendered as the
    # same "[fuzz] GET api.test/search" on both sides of a diff whose whole point was which
    # payload produced which response.
    def summary(host : String = @host) : String
      base = "#{@method} #{host}#{@path}".strip
      base = @label if base.empty?
      base = "#{@label} · #{base}" if @named && @label != base
      (s = @source) ? "[#{s}] #{base}" : base
    end

    # The summary in a column `w` wide, beside `other`'s. A pair is mostly one endpoint with one
    # part changed, and a cut at the end hid exactly that part. A line too long for the column
    # drops the host both share, and then starts its path late enough to show where they differ.
    def header(w : Int32, other : ComparerSlot?) : String
      whole = summary
      return whole if other.nil? || Screen.display_width(whole) <= w
      host = other.host == @host ? "" : @host
      line = summary(host)
      tail = "#{host}#{@path}"
      other_tail = "#{host.empty? ? "" : other.host}#{other.path}"
      room = w - (Screen.display_width(line) - Screen.display_width(tail))
      return line if Screen.display_width(line) <= w || tail == other_tail || room < 6 || !line.ends_with?(tail)
      same = tail.each_char.zip(other_tail.each_char).take_while { |a, b| a == b }.size
      # The end whole when the difference reaches no further back, else from shortly before it.
      from = tail.size - same < room ? tail.size - room + 1 : same - {8, room // 3}.min
      return line if from <= 0
      "#{line.rchop(tail)}…#{tail[Screen.cluster_start(tail, from)..]}"
    end

    # The origin-form path a raw request asks for, or nil when its first line names none.
    def self.target_of(request : Bytes?) : String?
      return nil unless request
      line = String.new(request[0, {request.size, 4096}.min]).scrub.each_line.first? || return nil
      # All of it: a raw space in the target is the operator's own.
      path = Url.origin_path(line.partition(' ')[2].sub(/ HTTP\/\S*\z/, ""))
      path if path.starts_with?('/')
    end

    # The method of a raw request: the first token of its request line, "?" when there is
    # nothing that looks like one. Byte-level and bounded — the bytes are whatever an
    # operator or a fuzz payload put on the wire, so they need not be valid UTF-8 and need
    # not contain a newline at all.
    def self.method_of(request : Bytes?) : String
      return "?" if request.nil? || request.empty?
      n = {request.size, 64}.min
      i = 0
      while i < n
        b = request[i]
        break if b == 0x20u8 || b == 0x0du8 || b == 0x0au8
        i += 1
      end
      return "?" if i == 0 || i == n
      String.new(request[0, i]).scrub
    end

    # Authority + origin-form path of a URL, for the header summary. Falls back to the
    # whole string when it does not parse — an operator-supplied target need not be a URI,
    # and refusing to label it would be worse than labelling it verbatim.
    private def self.split_url(url : String) : {String, String}
      uri = URI.parse(url)
      h = uri.host
      return {"", url} if h.nil? || h.empty?
      auth = uri.port ? "#{h}:#{uri.port}" : h
      p = uri.path.empty? ? "/" : uri.path
      p = "#{p}?#{uri.query}" if uri.query
      {auth, p}
    rescue
      {"", url}
    end

    # The A→B delta line — see `Repeater::ExchangeMeta.delta`. Here as a two-slot shorthand
    # so the view does not have to reach through both slots to reach their meta.
    def self.delta(a : ComparerSlot, b : ComparerSlot) : String?
      Repeater::ExchangeMeta.delta(a.meta, b.meta)
    end
  end
end
