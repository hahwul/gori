# DOM hooks on HTTP/2 (`Proxy::PageHook`) — reopens `Gori::Proxy::H2::StreamGate` (see
# `proxy/h2/stream_gate.cr` for the class, its state and the `*_locked` lock invariant every
# method here is bound by).
#
#   * **The page.** Its stream is owned, as for a Match&Replace body rule (`body_rule.cr`): the
#     head waits for the body, and both go out together with the script in. A page with no
#     declared length waits too, unlike a rule's, because the head has to change with the body.
#     `hold_wait_deadline` bounds that wait, since such a page may never end.
#   * **The record.** The assembler is fed the frames the client would have got without the
#     hook, so History keeps the origin's page. The raw frame log keeps what gori wrote.
#   * **The reports.** A stream of the client's that never opens upstream, answered 204 here. It
#     is left out of the projection and the frame log: it is gori's traffic and not the target's.
#   * **A connection from before the hooks were on** has none of this (`Relay#gates` asks once per
#     connection), and a browser keeps one open for minutes, so a reload would show nothing. The
#     page request is not forwarded there. The client gets a GOAWAY that names the last stream
#     gori took, which tells it the request was never processed and to send it again on a new
#     connection (RFC 9113 §6.8). Streams already open finish as they were.
class Gori::Proxy::H2::StreamGate
  # A page report still arriving.
  private record PageReport, stream_id : UInt32, target : String, host : String, port : Int32,
    body : IO::Memory = IO::Memory.new

  @reports = {} of UInt32 => PageReport
  # Stream credit owed to the client for a report's DATA. Kept here and not in `Flow#refunds`,
  # because a connection opened with no body path still takes reports.
  @report_credit = {} of UInt32 => Int32
  # Reports whose body is in, for `answer_reports` to take outside the lock.
  @filed = [] of PageReport
  # The last stream this connection took before it was retired, and whether the client was told.
  @retired_after : UInt32? = nil
  @retirement_sent = false

  # `HeadRewrite::Deferrer`.
  def pages? : Bool
    @ordered && !!@page_hook.try(&.active?)
  end

  # `HeadRewrite::Deferrer`. The hooks' hold on a request that is about to open a stream.
  def page(stream_id : UInt32, head : Bytes, authority : String?) : PageHook::Page?
    hook = @page_hook
    return nil unless hook && pages? && stream_id > @highest_opened
    host, port = Upstream.split_host_port(authority || @host, @port)
    page = hook.page(head, @scheme, host, port) || return nil
    if @flow
      return @assembler.note_page(stream_id, page) ? page : nil
    end
    # Only when the next connection would carry the path: asked on the host it is opened for.
    @retired_after ||= @highest_opened if hook.active_for_host?(@host)
    nil
  end

  # A stream opened after the connection was retired: the client will send it again.
  private def retired_locked(block : HeadRewrite::Block) : Bool
    after = @retired_after || return false
    return false unless @ordered && block.stream_id > after
    @heads.latch(block)
    @assembler.forget_stream(block.stream_id)
    remember_refused(block.stream_id)
    true
  end

  private def announce_retirement : Nil
    after = @retired_after
    return if after.nil? || @retirement_sent
    @retirement_sent = true
    ::Log.info { "h2 #{@host}: closing a connection opened before the DOM hooks were on, so the browser opens a new one" }
    @peer.try(&.write_goaway(after))
  end

  # Called by the OPPOSITE gate with its own lock released, like `write_cross_rst`.
  def write_goaway(last_stream_id : UInt32) : Nil
    @mutex.synchronize do
      next if @closed
      payload = Bytes.new(8) # the last stream, then NO_ERROR
      IO::ByteFormat::BigEndian.encode(last_stream_id, payload)
      # Not projected: the assembler reads a GOAWAY on this leg as the origin's.
      write(Frame::Header.new(Frame::Type::Goaway.value, 0_u8, 0_u32, payload), nil, project: false)
    end
  rescue
    # this leg is gone, and the client opens a new connection anyway
  end

  # The head of a page report, or its trailers. True when it was one.
  private def report_locked(block : HeadRewrite::Block) : Bool
    hook = @page_hook
    return false unless @ordered && hook && block.first.frame_type == Frame::Type::Headers
    id = block.stream_id
    report = @reports[id]?
    if report.nil?
      target = HeadCodec.pseudo_of(block.fields, ":path")
      return false unless target && hook.report?(target) && id > @highest_opened
      @highest_opened = id
      host, port = Upstream.split_host_port(HeadCodec.pseudo_of(block.fields, ":authority") || @host, @port)
      report = @reports[id] = PageReport.new(id, target, host, port)
      @assembler.forget_stream(id)
      note_stubbed(id)
    end
    @heads.latch(block)
    file_report_locked(report) if block.first.end_stream?
    true
  end

  # Any other frame on a report's stream. False when `f` is on none.
  private def report_frame_locked(f : Frame::Header) : Bool
    report = @reports[f.stream_id]? || return false
    case f.frame_type
    when Frame::Type::Data
      @swallowed += f.payload.size
      data = unpadded(f)
      report.body.write(data) if report.body.size + data.size <= PageHook::MAX_REPORT
      if f.end_stream?
        file_report_locked(report)
      elsif !f.payload.empty?
        @report_credit[f.stream_id] = f.payload.size + (@report_credit[f.stream_id]? || 0)
      end
    when Frame::Type::RstStream
      @reports.delete(f.stream_id)
    end
    true
  end

  private def file_report_locked(report : PageReport) : Nil
    @reports.delete(report.stream_id)
    @filed << report
  end

  # What `refund_swallowed` pays back on the streams of reports still arriving.
  private def take_report_credit_locked : Hash(UInt32, Int32)?
    return nil if @report_credit.empty?
    @report_credit.dup.tap { @report_credit.clear }
  end

  private def unpadded(f : Frame::Header) : Bytes
    return f.payload unless f.padded?
    size = f.payload.size - 1 - (f.payload[0]? || 0_u8)
    size > 0 ? f.payload[1, size] : Bytes.empty
  end

  private def answer_reports : Nil
    return if @filed.empty?
    filed = @mutex.synchronize { @filed.dup.tap { @filed.clear } }
    filed.each do |report|
      @peer.try(&.answer_report(report.stream_id))
      @page_hook.try(&.report(report.target, @scheme, report.host, report.port, report.body.to_slice))
    end
  end

  # Called by the OPPOSITE gate with its own lock released, like `answer_stub`.
  def answer_report(stream_id : UInt32) : Nil
    @mutex.synchronize do
      next if @closed
      fields = [HPACK::Field.new(":status", "204"), HPACK::Field.new("cache-control", "no-store")]
      @heads.authored(stream_id, fields, true).each { |f| put(lead_locked(f)) }
    end
  rescue
    # this leg is gone; the page is too
  end

  # The hooks' hold on the response under `head`, or nil when the page goes out as it is.
  private def response_page(block : HeadRewrite::Block, head : Bytes, held : Bool) : PageHook::Page?
    return nil if @ordered
    page = @assembler.page(block.stream_id) || return nil
    return nil unless page.takes?(head)
    len = declared_body_length(block.fields)
    why = if block.first.end_stream?
            "it has no body"
          elsif held
            "it was held at Intercept, and over HTTP/2 a held body cannot grow"
          elsif len.nil? && block.fields.any? { |f| f.name == "content-length" }
            "its Content-Length is malformed"
          elsif len && len > MAX_RULE_BODY
            "it is larger than #{MAX_RULE_BODY} bytes"
          elsif HeadCodec.h1_unfaithful_reason(block.fields, false)
            "its header fields have no HTTP/1.1 text form, which is what gori edits"
          end
    return page unless why
    page.give_up(why)
    nil
  end

  # `finish_owned_locked`'s last step for a page: what is queued becomes the record, and the
  # hooked page is queued in its place.
  private def hook_page_locked(fc : Flow, own : Owned, body : Bytes) : Nil
    page, slot = own.page, own.slot
    block = slot.try { |s| s.decided || s.pending }
    head = block.try(&.head)
    return unless page && slot && block && head
    hooked = page.response_body(head, body)
    return unless page.taken?
    fields = HeadCodec.parse_response(page.response_head(head), block.fields)
    decided = fields.try { |f| @heads.reencode(block, with_length(f, hooked.size)) }
    return page.give_up("gori could not edit its header fields") if decided.nil? || decided.unsendable
    slot.decided = decided
    last = block.frames.size - 1
    record = block.frames.map_with_index { |f, i| {f, i == last ? block.pre : nil} }
    own.sends.each { |(f, _)| record << {without_end_stream(f), nil} }
    ends = own.sends.last?.try(&.[0].end_stream?) || false
    own.record = record
    own.ends = ends
    own.sends.clear
    data_frames(own.stream_id, hooked, ends).each { |f| own.sends << {f, 0} }
    fc.buffered += hooked.size - body.size
  end

  private def hooked?(slot : Slot) : Bool
    !@flow.try(&.owned[slot.stream_id]?).try(&.record).nil?
  end

  # Feed the origin's page to the projection and the extract rules, once the hooked head is on
  # the wire. Its end waits for the hooked body's (`end_record_locked`), so a client that leaves
  # halfway is recorded as one that did.
  private def feed_record_locked(own : Owned) : Nil
    record = own.record || return
    record.each do |(f, pre)|
      @extract.try(&.observe(f, pre))
      @assembler.feed(@direction, f, pre)
    end
    record.clear # not nil: what is left to send is still gori's
  end

  private def end_record_locked(own : Owned) : Nil
    return unless own.record && own.ends?
    f = Frame::Header.new(Frame::Type::Data.value, Frame::END_STREAM, own.stream_id, Bytes.empty)
    @extract.try(&.observe(f, nil))
    @assembler.feed(@direction, f)
  end
end
