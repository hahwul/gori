require "socket"
require "../../ascii_bytes"
require "../../time_slice"
require "./message"

# Pure, byte-exact HTTP/1.1 head codec (sans-IO).
#
# `parse_*_head` take the already-delimited head bytes (request-line/status-line
# + headers + CRLFCRLF) and return a message whose `raw_head` *is* the input,
# plus best-effort parsed projections. We never reject malformed input (P7);
# we flag `malformed?` and keep the original octets.
#
# `read_head` is the one IO boundary: it consumes an IO up to and including
# CRLFCRLF and not one octet further — no "over-read" to thread through
# keep-alive loops or the CONNECT->TLS handoff. It takes what the transport's
# read buffer is already holding (`IO#peek`) and consumes exactly the prefix
# that belongs to the head, falling back to a byte at a time for an IO with no
# `peek`; see `head_span` for why the bulk form is worth the scan.
module Gori::Proxy::Codec::Http1
  CRLF           = "\r\n"
  MAX_HEAD_BYTES = 1024 * 256

  # A head read that ran out of time, carrying HOW MANY head bytes had arrived when it did.
  #
  # The count is the whole reason this type exists. `ClientConn` has to tell apart two timeouts
  # that are otherwise the same exception: a client that connected and sent NOTHING — the
  # server-speaks-first shape, where SMTP/IMAP/POP3/MySQL have the SERVER greet first so the
  # client's first write never comes (#755) — from one that sent a partial head and then
  # stalled, which is a slow or slowloris HTTP client and must stay silent (a flow per
  # connection would amplify the very attack `deadline` is the defense against). Both surface
  # as the socket's own `IO::TimeoutError`, because after the first byte the deadline is
  # enforced by SHRINKING `read_timeout` rather than by a clock of its own — so the raise site
  # cannot be read as the answer either.
  #
  # Subclasses IO::TimeoutError so legacy read_head callers keep their exception behavior.
  # Detailed response readers retain this exception with the received bytes in HeadReadResult.
  class HeadTimeout < IO::TimeoutError
    # Head bytes buffered when the clock ran out. 0 means the peer sent nothing at all.
    getter received : Int32
    getter bytes : Bytes

    def initialize(message : String, @received : Int32, @bytes : Bytes = Bytes.new(0))
      super(message)
    end
  end

  # The wire outcome of reading one head. read_head keeps its historical projection for its
  # callers; response readers that must distinguish EOF from a rejected/unfinished head use
  # this result so bytes do not disappear into the same nil as an empty socket.
  struct HeadReadResult
    enum State
      Complete
      Incomplete
      Empty
      TooLarge
      TimedOut
      Failed
    end

    getter state : State
    getter bytes : Bytes
    getter error : Exception?

    def initialize(@state : State, @bytes : Bytes, @error : Exception? = nil)
    end

    # Only a CRLFCRLF-complete head is usable by detailed response readers. `Incomplete` keeps
    # its bytes here but is a read failure; `to_legacy_head` retains read_head's older EOF shape.
    def head? : Bytes?
      @state == State::Complete ? @bytes : nil
    end

    def timed_out? : Bool
      @state == State::TimedOut
    end

    def received? : Bool
      !@bytes.empty?
    end

    # A reused connection can be redialed only when the read found EOF/reset before receiving
    # any response bytes. Timeouts and rejected heads are not evidence of an idle stale socket.
    def retryable_empty_read? : Bool
      return true if @state == State::Empty
      return false unless @state == State::Failed && @bytes.empty?
      ex = @error
      # Windows reports the reset as a Winsock code, and a write into a socket its peer already
      # closed aborts the connection locally (WSAECONNABORTED) before the read sees it.
      ex.is_a?(IO::Error) && ex.os_error.in?(Errno::ECONNRESET, WinError::WSAECONNRESET, WinError::WSAECONNABORTED)
    end

    # Restore read_head's established public behavior for callers that do not need the richer
    # outcome. EOF with a partial head still returns those bytes; oversize still returns nil.
    def to_legacy_head : Bytes?
      case @state
      when State::Complete, State::Incomplete
        @bytes
      when State::Empty, State::TooLarge
        nil
      when State::TimedOut, State::Failed
        raise(@error || IO::Error.new("missing error for #{@state} head read"))
      end
    end

    # A concise diagnosis for an upstream response head that could not be formed. Keep the
    # received octets alongside it so History can show the actual origin bytes (P7).
    def failure_message(label : String, max_bytes : Int32 = MAX_HEAD_BYTES,
                        deadline : Time::Span = 30.seconds) : String
      case @state
      when State::TooLarge
        "#{label} exceeded #{max_bytes // 1024} KiB (#{@bytes.size} bytes received)"
      when State::Incomplete
        "#{label} ended before CRLFCRLF (#{@bytes.size} bytes received)"
      when State::TimedOut
        if @bytes.empty?
          "#{label} read timed out before any bytes arrived"
        else
          # "Before the read timed out", not "within <deadline>": the idle timeout can end a
          # stalled head sooner (`arm_remaining`), and the deadline is only the upper bound.
          "#{label} not CRLFCRLF-terminated before the read timed out (#{@bytes.size} bytes received, " \
          "head deadline #{deadline.total_seconds.to_i} s)"
        end
      when State::Failed
        message = @error.try(&.message).presence || "upstream read failed"
        if @bytes.empty?
          "#{label} read failed before any bytes arrived: #{message}"
        else
          "#{label} read failed after #{@bytes.size} bytes: #{message}"
        end
      else
        "#{label} could not be read"
      end
    end
  end

  # Reads one message head from `io`, returning the exact bytes including the
  # terminating CRLFCRLF. Returns nil on clean EOF before any byte arrives, OR
  # when the head exceeds `max_bytes` without ever reaching CRLFCRLF. Returning a
  # size-capped, un-terminated buffer as if it were a complete head would misframe
  # the body — the rest of the header block (and the real CRLFCRLF) would still be
  # in the socket and get consumed as the body, desyncing keep-alive — so we treat
  # an oversized head as an unusable connection (caller drops it). A head cut short
  # by EOF still returns its bytes (the connection is closing; P7 keeps the octets).
  # `deadline` + `timeout_sock` (both required to arm it) bound the total time to assemble a
  # head AFTER its first byte — the drip-feed slowloris defense a per-read timeout can't provide
  # (a byte-at-a-time trickle keeps resetting a per-read timer). The socket's read_timeout is
  # shrunk toward the deadline before each read and RESTORED on exit, so the body read that
  # follows sees the caller's baseline, not the leftover head budget. The proxy's client-request
  # and upstream-response readers pass both deadline arguments; ordinary reads keep the original
  # per-read timeout behavior.
  def self.read_head(io : IO, max_bytes : Int32 = MAX_HEAD_BYTES, *,
                     deadline : Time::Span? = nil, timeout_sock : ::Socket? = nil,
                     detect_non_http : Bool = false) : Bytes?
    read_head_result(io, max_bytes, deadline: deadline, timeout_sock: timeout_sock,
      detect_non_http: detect_non_http).to_legacy_head
  end

  # As read_head, but preserves received octets and the reason a usable head was not returned.
  #
  # `lf_terminator` also ends the head at a BARE-LF blank line (see `read_response_head_result`,
  # the one caller that sets it). Off by default: a REQUEST head stays CRLFCRLF-only.
  def self.read_head_result(io : IO, max_bytes : Int32 = MAX_HEAD_BYTES, *,
                            deadline : Time::Span? = nil, timeout_sock : ::Socket? = nil,
                            detect_non_http : Bool = false,
                            lf_terminator : Bool = false) : HeadReadResult
    # The deadline is armed only when BOTH are provided (proxy client-request and
    # upstream-response readers); every other caller reads on its own baseline timeout, and
    # ignores `detect_non_http`, which only the deadline path's callers set.
    clock = HeadDeadline.new(timeout_sock, deadline)
    bytes = Bytes.empty
    buf = nil.as(IO::Memory?)
    # Non-HTTP detection (#729): a binary-preface protocol (MQTT/AMQP/TLS-in-TLS) never sends
    # CRLFCRLF, so waiting for one blocks to the deadline with nothing recorded. The decision is
    # made on the FIRST non-blank byte and never revisited — see `looks_like_http_request?` for
    # why it is only that byte — so it costs one scan for that byte until it fires, and nothing
    # after. Gated on `detect_non_http` because the deadline path also reads RESPONSE heads
    # (`safe_read_head`), where the first byte is the caller's business and not a request line.
    settled = !clock.enabled? || !detect_non_http
    begin
      content = false
      fills = 0
      while bytes.size < max_bytes
        fills += 1
        TimeSlice.tick(fills)
        before = bytes.size
        clock.arm
        if chunk = io.peek
          break if chunk.empty?
          take, stop, settled = head_span(bytes, chunk, max_bytes, settled, lf_terminator, content)
          bytes, buf = append_window(buf, chunk[0, take], stop)
          io.skip(take)
        else
          buf ||= IO::Memory.new(512)
          taken = consume_byte(io, buf, settled, lf_terminator, content)
          break unless taken
          bytes = buf.to_slice
          stop, settled = taken
        end
        break if stop || bytes.size == max_bytes
        # A complete first window never needs a second blocking read.
        clock.start
        content ||= !first_verdict_byte(bytes[before..]).nil? if lf_terminator
      end
    rescue ex : IO::TimeoutError
      # `read_head` raises `HeadTimeout` and nothing else, armed or not. That uniformity is what
      # lets `ClientConn#read_client_head` rescue the narrow type without depending on an
      # unstated invariant about which path it took — and `SocketTuning.underlying_socket`
      # returning nil for a future client-leg wrapper would otherwise silently disable the #755
      # record.
      #
      # With a deadline it is the one conversion point for BOTH clocks that can fire in here,
      # because the caller cannot tell them apart from the exception alone (#755): with zero
      # bytes in hand the wait was the caller's own baseline `read_timeout`
      # (`SocketTuning::CLIENT_IO_TIMEOUT`, armed by `ClientConn#run`) and the peer said nothing
      # at all; after the first byte it was the shrunk remainder of `deadline`, i.e. a partial
      # head that stalled. `received` is that distinction. Rebuilding the exception costs one
      # allocation on a path that has just spent 30 s waiting.
      timeout = HeadTimeout.new(ex.message || "head read timed out", bytes.size, bytes)
      return HeadReadResult.new(HeadReadResult::State::TimedOut, bytes, timeout)
    rescue ex
      return HeadReadResult.new(HeadReadResult::State::Failed, bytes, ex)
    ensure
      clock.restore
    end
    finalize_head(bytes, max_bytes, lf_terminator)
  end

  # THE reader for a RESPONSE head off an upstream socket — the proxy's, the Repeater engine's
  # (which every active tool sends through) and the WebSocket handshake's. One home so the
  # three cannot drift on what ends a head.
  #
  # It differs from a request read in one way: a head ending in a BARE-LF blank line (`\n\n`,
  # or the mixed `\r\n\n` / `\n\r\n`) is complete. RFC 9112 §2.2 lets a recipient accept a
  # lone LF as a line terminator and every browser does, so an embedded device or a legacy CGI
  # that writes `HTTP/1.1 200 OK\nContent-Type: text/plain\n\nbody` renders fine direct — and
  # through gori used to render NOTHING: the CRLFCRLF-only scan never saw an end, so a
  # close-delimited origin's reply came back "ended before CRLFCRLF" and a keep-alive one hung
  # to the head deadline. The bytes are returned exactly as they arrived (P7); nothing here
  # rewrites an LF. What such a head costs its connection is the caller's to apply
  # (`lf_terminated_head?`): it is framed off the lenient view, so it is never reused.
  #
  # The REQUEST side stays CRLFCRLF-only on purpose. A request's peer is the operator's own
  # client, which never emits a bare-LF head; widening it is the "symmetrize" AGENTS.md warns
  # off (see `framing_ambiguous?`).
  def self.read_response_head_result(io : IO, max_bytes : Int32 = MAX_HEAD_BYTES, *,
                                     deadline : Time::Span? = nil,
                                     timeout_sock : ::Socket? = nil) : HeadReadResult
    read_head_result(io, max_bytes, deadline: deadline, timeout_sock: timeout_sock, lf_terminator: true)
  end

  # A head that fits in one window needs only an owned copy before skip
  # invalidates the view. Only fragmented reads need growable storage.
  private def self.append_window(buf : IO::Memory?, part : Bytes, stop : Bool) : {Bytes, IO::Memory?}
    return {part.dup, nil} if stop && !buf
    buf ||= IO::Memory.new(Math.max(512, part.size))
    buf.write(part)
    {buf.to_slice, buf}
  end

  # How much of this window belongs to the head. Returns the byte
  # count, whether to stop and whether the protocol check is settled.
  #
  # ## Why a chunk at all
  #
  # Both loops used to run one `io.read_byte` per octet. That is correct and it is what keeps
  # the reader from over-reading past the body boundary — but on the DEADLINE path (which is
  # the one every proxied request and response head actually takes, see `ClientConn`) it also
  # re-read the clock once per octet to re-arm the drip-feed bound. At ~17 ns a `Time.instant`
  # that is ~8 µs for a 471-byte request head, i.e. most of the codec's per-request cost, spent
  # asking how long bytes that had ALREADY ARRIVED took to arrive. `IO#peek` hands back what
  # the socket's buffer is already holding, so the clock is read once per FILL instead: the
  # deadline is still checked before every read that can block, which is the only place a
  # drip-feed can hide. `bench/head_read_bench.cr` measures both paths.
  #
  # Consumption stays exact. `io.skip` advances only over the bytes copied here, so a head
  # that ends mid-chunk leaves the body's first octet unread, exactly as the byte-at-a-time
  # loop did. An `IO` with no `peek` (`PrefixIO`, a test double) returns nil and keeps the
  # original loop — so the legs that wrap one, chiefly `ClientConn#read_head_within`'s
  # 100-continue response head, still read a byte at a time. `Bytes.empty` back from `peek`
  # is EOF and nothing else: `IO::Buffered#peek` blocks to fill first (Crystal 1.21).
  #
  # It does so, note, WITHOUT consulting `read_buffering?`, which `#read_byte` honours — so on
  # a socket with read buffering turned off this would fill the user-space buffer where the
  # old loop did not. Nothing in gori turns it off, and leftovers stay readable through the
  # same wrapper either way, but the contract above now leans on that.
  private def self.head_span(taken : Bytes, chunk : Bytes, max_bytes : Int32,
                             settled : Bool, lf_terminator : Bool, content : Bool) : {Int32, Bool, Bool}
    avail = Math.min(chunk.size, max_bytes - taken.size)
    chunk = chunk[0, avail]
    stop = false
    take = avail
    unless settled
      # A leading CR/LF is a permitted empty line (RFC 7230 §3.5), not a verdict. The verdict
      # byte is the first that is neither, and the byte-at-a-time loop stopped ON it when the
      # answer was "not HTTP" — `record_non_http` files the bytes read, so taking the rest of
      # the chunk would change what gets recorded.
      if v = first_verdict_byte(chunk)
        settled = true
        unless looks_like_http_request?(chunk[v, 1])
          take = v + 1
          stop = true
        end
      end
    end
    # Ordered, not either/or, because the byte loop asked both questions per octet and the
    # terminator won whenever it came first: a head of nothing but blank lines ("\r\n\r\n")
    # COMPLETES on its fourth byte, so the octet after it — the one the verdict scan above
    # reaches — was never read, let alone judged. `head_end <= take` keeps that order.
    if (head_end = scan_head_end(taken, chunk, lf_terminator, content)) && head_end <= take
      head_end = strict_reading_end(taken, chunk, head_end) if lf_terminator
      take = head_end
      stop = true
    end
    {take, stop, settled}
  end

  # The no-`peek` fallback, one byte at a time: the same two questions `head_span` asks of
  # a whole buffer, so the two paths answer identically. nil is EOF. `PrefixIO` and the spec
  # doubles are the IOs that land here.
  private def self.consume_byte(io : IO, buf : IO::Memory, settled : Bool = true,
                                lf_terminator : Bool = false, content : Bool = false) : {Bool, Bool}?
    byte = io.read_byte
    return nil if byte.nil?
    buf.write_byte(byte)
    unless settled
      # A leading CR/LF is a permitted empty line (RFC 7230 §3.5), not a verdict: keep
      # reading until a real first byte arrives, then decide once.
      unless byte == 0x0a_u8 || byte == 0x0d_u8
        settled = true
        return {true, settled} unless looks_like_http_request?(buf.to_slice)
      end
    end
    {head_complete?(buf, byte, lf_terminator, content), settled}
  end

  # Index in `chunk` of the first byte that is neither CR nor LF — the octet
  # `looks_like_http_request?` decides on — or nil while the chunk is all blank-line bytes.
  private def self.first_verdict_byte(chunk : Bytes) : Int32?
    i = 0
    while i < chunk.size
      b = chunk.unsafe_fetch(i)
      return i unless b == 0x0a_u8 || b == 0x0d_u8
      i += 1
    end
    nil
  end

  # How many bytes of `chunk` end the head, counting the CRLFCRLF — or nil when the head does
  # not finish inside it. `buf` holds what has already been taken, so the terminator is found
  # even when it STRADDLES the boundary between a previous read and this one. Only a LF can
  # complete it, so the scan is a memchr per candidate rather than a walk.
  #
  # `lf_terminator` (responses only) also takes a blank line made with a bare LF: an LF whose
  # line is empty, i.e. preceded by LF or by CR-after-LF — `\n\n`, `\r\n\n` or `\n\r\n`.
  # The EARLIEST blank line of any of the four shapes wins, as it does for a lenient recipient.
  # Such a blank line ends a head only once a start-line has arrived: `content` says whether
  # `taken` holds a byte that is not CR/LF, and `first` is where `chunk` has its own. A stray
  # `\n\n` in front of the next response on a reused socket is not a head, and reading on is
  # what the CRLF-only reader did there. CRLFCRLF keeps its old meaning in both modes.
  private def self.scan_head_end(taken : Bytes, chunk : Bytes, lf_terminator : Bool = false,
                                 content : Bool = false) : Int32?
    pos = 0
    first = lf_terminator && !content ? first_verdict_byte(chunk) || chunk.size : -1
    while rel = chunk.index(0x0a_u8, pos)
      if head_byte(taken, chunk, rel - 1) == 0x0d_u8 && head_byte(taken, chunk, rel - 2) == 0x0a_u8 &&
         head_byte(taken, chunk, rel - 3) == 0x0d_u8
        return rel + 1
      elsif lf_terminator && first < rel && empty_line?(taken, chunk, rel)
        return rel + 1
      end
      pos = rel + 1
    end
    nil
  end

  # Whether the line the LF at `chunk` index `lf` ends is empty, however the line before it ended.
  private def self.empty_line?(taken : Bytes, chunk : Bytes, lf : Int32) : Bool
    prev = head_byte(taken, chunk, lf - 1)
    prev == 0x0a_u8 || (prev == 0x0d_u8 && head_byte(taken, chunk, lf - 2) == 0x0a_u8)
  end

  # Where a RESPONSE head ends when its earliest blank line is a bare-LF one (`head_end`) but a
  # CRLF-only reader, which does not stop there, would read on to a CRLFCRLF that is ALREADY
  # BUFFERED in `chunk`. Two recipients then disagree about where the head ends, and the one
  # question is whether that moves the body boundary: the strict reading of the longer head is
  # compared against the lenient one by `framing_ambiguous?`, which also counts a body that
  # both declare alike but would start at different bytes (see there). When they
  # disagree the strict head is returned, so the caller reads exactly the head a CRLF-only
  # reader did and `Body.response_framing` refuses it exactly as it always has. Otherwise
  # `head_end` stands. A strict reading that is not buffered yet cannot be seen from here; the
  # connection that head arrived on is never reused, which bounds what that can cost.
  private def self.strict_reading_end(taken : Bytes, chunk : Bytes, head_end : Int32) : Int32
    return head_end if head_byte(taken, chunk, head_end - 2) == 0x0d_u8 &&
                       head_byte(taken, chunk, head_end - 3) == 0x0a_u8 &&
                       head_byte(taken, chunk, head_end - 4) == 0x0d_u8 # already CRLFCRLF
    return head_end unless strict = crlf_crlf_end(taken, chunk, head_end)
    candidate = IO::Memory.new(taken.size + strict)
    candidate.write(taken)
    candidate.write(chunk[0, strict])
    raw = candidate.to_slice
    framing_ambiguous?(raw, parse_headers(raw, index_crlf(raw, 0).try(&.+(2)))) ? strict : head_end
  end

  # `chunk` index one past the first CRLFCRLF that ENDS at or after `from` — it may begin inside
  # the bare-LF terminator before it (`\n\r\n\r\n`) — or nil.
  private def self.crlf_crlf_end(taken : Bytes, chunk : Bytes, from : Int32) : Int32?
    pos = from
    while nl = chunk.index(0x0a_u8, pos)
      return nl + 1 if head_byte(taken, chunk, nl - 1) == 0x0d_u8 &&
                       head_byte(taken, chunk, nl - 2) == 0x0a_u8 &&
                       head_byte(taken, chunk, nl - 3) == 0x0d_u8
      pos = nl + 1
    end
    nil
  end

  # Where the head of a complete RESPONSE message ends (one past its blank line), by the same
  # rule `read_response_head_result` reads with: the earliest blank line, bare-LF or CRLF. For a
  # message gori already holds whole — a held response the operator forwards — so that the
  # head it records is the head the client reads. nil when there is none.
  def self.response_head_end(raw : Bytes) : Int32?
    scan_head_end(Bytes.empty, raw, true)
  end

  # The head byte at `chunk` index `i`, reaching back into the already-taken `buf` for a
  # negative index; 0 (never a terminator byte) before the head's first octet.
  private def self.head_byte(taken : Bytes, chunk : Bytes, i : Int32) : UInt8
    return chunk.unsafe_fetch(i) if i >= 0
    back = taken.size + i
    back >= 0 ? taken.unsafe_fetch(back) : 0_u8
  end

  # Start the assembly deadline after the first non-final fill. A complete
  # first window never changes the socket timeout or reads the clock.
  private struct HeadDeadline
    @sock : ::Socket?
    @idle : Time::Span?
    @started : Time::Instant?

    def initialize(sock : ::Socket?, deadline : Time::Span?)
      @sock = sock if deadline
      @deadline = deadline || Time::Span.zero
      @idle = @sock.try(&.read_timeout)
    end

    def enabled? : Bool
      !@sock.nil?
    end

    def start : Nil
      @started ||= Time.instant if @sock
    end

    # Never raise the caller's own idle bound to the remaining deadline.
    def arm : Nil
      return unless (sock = @sock) && (started = @started)
      remaining = @deadline - (Time.instant - started)
      raise IO::TimeoutError.new("request head incomplete before deadline") if remaining <= Time::Span.zero
      idle = @idle
      sock.read_timeout = idle && idle < remaining ? idle : remaining
    end

    def restore : Nil
      if (sock = @sock) && @started
        sock.read_timeout = @idle
      end
    end
  end

  # An exact-cap head with a terminator is complete. A partial head
  # that reached the cap cannot safely frame a body.
  private def self.finalize_head(bytes : Bytes, max_bytes : Int32,
                                 lf_terminator : Bool = false) : HeadReadResult
    return HeadReadResult.new(HeadReadResult::State::Empty, bytes) if bytes.empty?
    unless ends_with_crlf_crlf?(bytes) || (lf_terminator && lf_terminated_head?(bytes))
      if bytes.size >= max_bytes
        return HeadReadResult.new(HeadReadResult::State::TooLarge, bytes)
      end
      return HeadReadResult.new(HeadReadResult::State::Incomplete, bytes)
    end
    HeadReadResult.new(HeadReadResult::State::Complete, bytes)
  end

  # Did the byte just written to `buf` complete the head? CRLFCRLF ends in LF, so only a
  # just-written LF can complete the terminator — which is what makes the 4-byte tail compare
  # skippable on every other byte. One home for the test both read loops run per byte.
  # `content` is `scan_head_end`'s: without it a bare-LF blank line ends nothing.
  private def self.head_complete?(buf : IO::Memory, byte : UInt8, lf_terminator : Bool = false,
                                  content : Bool = false) : Bool
    return false unless byte == 0x0a_u8
    return true if lf_terminator && content && bare_lf_blank_line?(buf.to_slice)
    buf.bytesize >= 4 && ends_with_crlf_crlf?(buf)
  end

  private def self.ends_with_crlf_crlf?(buf : IO::Memory) : Bool
    ends_with_crlf_crlf?(buf.to_slice)
  end

  private def self.ends_with_crlf_crlf?(s : Bytes) : Bool
    n = s.size
    return false if n < 4
    s[n - 4] == 0x0d_u8 && s[n - 3] == 0x0a_u8 && s[n - 2] == 0x0d_u8 && s[n - 1] == 0x0a_u8
  end

  # True when `raw` is a head ended by a blank line a CRLF-only reader does not recognise —
  # `\n\n`, `\r\n\n` or `\n\r\n` — and false for CRLFCRLF (and for anything that does not
  # end in a blank line at all). Only `read_response_head_result` produces such a head.
  #
  # This is the one question every consequence of accepting one asks: `parse_response_head`
  # reads its lines on LF, the proxy and the keep-alive pools never reuse the connection that
  # produced it (`ConnPool.reusable_response?`, `ClientConn#origin_keep_alive?`) — gori framed
  # it off the lenient view, so a misframe stays bounded to this one response instead of
  # becoming the NEXT request's — and Probe's `bare_lf_response` rule flags the flow.
  def self.lf_terminated_head?(raw : Bytes) : Bool
    return false unless bare_lf_blank_line?(raw)
    # Nothing but blank lines is not a head (see `scan_head_end`).
    !first_verdict_byte(raw).nil?
  end

  # Whether `raw` ends in one of `lf_terminated_head?`'s three blank lines, whatever precedes it.
  private def self.bare_lf_blank_line?(raw : Bytes) : Bool
    n = raw.size
    return false if n < 2 || raw.unsafe_fetch(n - 1) != 0x0a_u8
    prev = raw.unsafe_fetch(n - 2)
    return true if prev == 0x0a_u8 # "\n\n", and the "\r\n\n" that ends in it
    # "\n\r\n" — but not "\r\n\r\n", which is the ordinary CRLF terminator.
    prev == 0x0d_u8 && n >= 3 && raw.unsafe_fetch(n - 3) == 0x0a_u8 &&
      !(n >= 4 && raw.unsafe_fetch(n - 4) == 0x0d_u8)
  end

  # Whether a RESPONSE head ends any of its lines on a bare LF (an LF with no CR before it),
  # terminator included. The Probe marker's test: a CRLFCRLF-terminated head carrying one
  # inside is accepted too, and read the same way by a CRLF-only parse (the line after it
  # folds into the field above), so both shapes are the same parser-differential precondition.
  def self.bare_lf?(raw : Bytes) : Bool
    pos = 0
    while nl = raw.index(0x0a_u8, pos)
      return true if nl == 0 || raw.unsafe_fetch(nl - 1) != 0x0d_u8
      pos = nl + 1
    end
    false
  end

  # The RFC 7540 §3.4 HTTP/2 client connection preface's request-line. When ALPN doesn't
  # negotiate h2 — e.g. Gori::Interceptor/Tunnel#intercept's deliberate h2→h1 ALPN downgrade
  # while Intercept/Sandbox/Match&Replace is active — an h2/gRPC client's preface bytes land on
  # this HTTP/1.1 parser instead of a real HTTP/2 stack. Its request-line happens to be
  # well-formed HTTP/1.1 SHAPE (exactly 3 space-separated tokens), so without this check it
  # parses cleanly as an ordinary (if odd-looking) request — method "PRI", target "*" — and
  # sails straight through: forwarded to an origin, or (Intercept catch mode) HELD forever with
  # nothing indicating it's actually an h2 client, not an HTTP/1.1 one. This exact literal is
  # what every RFC 7540-conformant client sends first, unambiguously — treat it as malformed so
  # callers can reject the connection cleanly instead of accepting a fake request.
  H2_PREFACE_LINE = "PRI * HTTP/2.0"

  # The method/target/version projection reads the first NON-BLANK line, as `request_target_line`
  # does for the gate: RFC 9112 §2.2 lets a server ignore blank lines before the request-line,
  # so an origin reads `\r\nHEAD / HTTP/1.1` as a HEAD, and a method of `""` framed its
  # response by Content-Length. Such a head stays `malformed?` (an origin may not skip them) and
  # `raw_head` keeps the blank lines (P7).
  def self.parse_request_head(raw : Bytes) : RawRequest
    from = request_line_start(raw)
    first_crlf = index_crlf(raw, from)
    line = raw[from, (first_crlf || raw.size) - from]
    method, target, version, malformed = request_fields(line)
    RawRequest.new(
      raw_head: raw,
      method: method_string(method),
      target: String.new(target),
      version: version_string(version),
      headers: parse_headers(raw, first_crlf.try(&.+(2))),
      malformed: from > 0 || malformed,
    )
  end

  # {method, target, version} of a HAND-AUTHORED head, tolerating a BARE-LF terminator.
  #
  # Deliberately NOT folded into `parse_request_head`: that parser's strict-CRLF scan is
  # load-bearing security machinery, not an oversight. `Body.framing_ambiguous?` detects a
  # response desync precisely by comparing this strict parse against what a LENIENT recipient
  # would read, and Fuzz's redirect guard refuses a `Location` whose bare LF splices a second
  # request. Both collapse the moment the shared parser learns to accept a bare LF — making
  # it lenient turned three of those specs red, which is how this split earned its keep.
  #
  # The record/replay side has the opposite need. A bare LF there is the OPERATOR'S payload
  # (`verbatim`), and the strict scan then finds either a CRLF inside the body or none at
  # all, so History filed `http_version` as `"HTTP/1.1\nHost:"` for a request whose bytes it
  # was holding byte-exact. This is an evidence projection only — nothing framed off it. The
  # tokens are RAW: a recorder wants `authored_projection`, which refuses an unframable line.
  def self.authored_start_line(raw : Bytes) : {String, String, String}
    method, target, version, _ = request_fields(authored_line(raw))
    {method_string(method), String.new(target), version_string(version)}
  end

  # The {method, target, version} a gori-originated RECORDER stores for a hand-authored head
  # (Repeater, `gori run send`, the Fuzzer, MCP `send_request`, a frozen Repeater snapshot).
  #
  # `authored_start_line` hands back the raw tokens, and on a line `split(' ')` cannot frame
  # those are garbage: `GET  /echo?x=1   HTTP/1.1` filed `target = ""` and
  # `http_version = "/echo?x=1"`, `POST /a b HTTP/1.1` filed a plausible `/a` and a version of
  # `b`. The proxy refuses to store exactly that (`FlowMapper.request`): the verbatim line
  # becomes the target, honestly broken and greppable, and the version is blank. This applies
  # the same rule, so a CRLF-framed line makes the same row whichever surface sent it (#1423).
  # Recorders reach it through `FlowMapper.authored_request`, which handles an h2 send.
  #
  # The verdict is `request_fields`, judged on the LF-tolerant line: the strict CRLF
  # scan would call a bare-LF `verbatim` head malformed, which is the misreading
  # `authored_start_line` exists to avoid. The flip side is deliberate: a bare LF INSIDE a
  # CRLF line ends it here, where the proxy reads on to the CRLF. The wire bytes are
  # untouched either way (P7). Blank lines in front of the request-line are skipped and make
  # the line malformed, as in the proxy's parse.
  def self.authored_projection(raw : Bytes) : {String, String, String}
    from = request_line_start(raw)
    line = authored_line(raw, from)
    method, target, version, malformed = request_fields(line)
    return {method_string(method), String.new(line), ""} if from > 0 || malformed
    {method_string(method), String.new(target), version_string(version)}
  end

  # The line of a hand-authored head that starts at `from`, ended by a bare LF or a CRLF (a
  # lone CR is kept).
  private def self.authored_line(raw : Bytes, from : Int32 = 0) : Bytes
    i = from
    n = raw.size
    eol = n
    while i < n
      b = raw.unsafe_fetch(i)
      if b == 0x0a_u8 || (b == 0x0d_u8 && i + 1 < n && raw.unsafe_fetch(i + 1) == 0x0a_u8)
        eol = i
        break
      end
      i += 1
    end
    raw[from, eol - from]
  end

  # Reuse immutable literals only on an exact byte match. Never normalize
  # an extension method or keep a table of peer-supplied strings.
  private def self.method_string(method : Bytes) : String
    return "GET" if method == "GET".to_slice
    return "POST" if method == "POST".to_slice
    String.new(method)
  end

  private def self.version_string(version : Bytes) : String
    return "HTTP/1.1" if version == "HTTP/1.1".to_slice
    return "HTTP/1.0" if version == "HTTP/1.0".to_slice
    String.new(version)
  end

  # Keep the first three split(' ') fields, including empties. A third space
  # already proves the line malformed, so even a long tail of extra words
  # costs no more searches or allocations. Only materialize fields in callers.
  private def self.request_fields(line : Bytes) : {Bytes, Bytes, Bytes, Bool}
    first = line.index(0x20_u8)
    return {line, Bytes.empty, Bytes.empty, true} unless first
    method = line[0, first]
    second = line.index(0x20_u8, first + 1)
    return {method, line[first + 1..], Bytes.empty, true} unless second
    third = line.index(0x20_u8, second + 1)
    target = line[first + 1...second]
    version = line[second + 1...(third || line.size)]
    {method, target, version, !third.nil? || line == H2_PREFACE_LINE.to_slice}
  end

  # True when `req`'s start-line is EXACTLY the HTTP/2 client preface (H2_PREFACE_LINE) — the
  # well-known, unambiguous signal that this connection is an h2/gRPC client, not HTTP/1.1, so a
  # caller (ClientConn) can reject it outright instead of treating it as a real request.
  def self.h2_preface?(req : RawRequest) : Bool
    req.method == "PRI" && req.target == "*" && req.version == "HTTP/2.0"
  end

  # Whether these bytes could begin an HTTP/1.x request — the gate that tells a real (possibly
  # still-arriving, possibly MALFORMED) HTTP request from a non-HTTP protocol that would
  # otherwise block the client head read to its deadline with no flow, no log, and nothing
  # naming `network.tls_passthrough` (#729).
  #
  # ONE negative, and deliberately only one: the first byte of the request line is a C0 control
  # or DEL. That catches the binary prefaces this exists for — MQTT `0x10`, AMQP `0x00`, a TLS
  # ClientHello `0x16`, a binary RPC — on byte one, with no wait and nothing to misread.
  #
  # SP and HTAB are CARVED OUT of that, and the carve-out is load-bearing. This used to apply
  # `request_token_safe?`'s rule (`b <= 0x20 || b == 0x7f`), which rejects SP and HTAB along
  # with the controls — so ` GET /admin HTTP/1.1` (whitespace before the request-line: a
  # standard smuggling / WAF parser-differential probe, and one an origin may well accept) was
  # killed at the connection and the flow blamed `network.tls_passthrough` for the operator's
  # own payload. That is precisely the false-positive class the paragraph below swears off, and
  # it sat one row above the `\r\n`-prefixed case the spec already protected. `request_token_safe?`
  # is the right rule for a line gori SYNTHESIZES; it is the wrong one for a line gori RECEIVES.
  # No binary preface begins with SP or HTAB, so nothing this exists to catch gets through.
  #
  # EVERYTHING ELSE IS HTTP AS FAR AS THIS PREDICATE IS CONCERNED, and that is the point (P7).
  # An earlier version also rejected a completed first line whose last token was not a literal
  # `HTTP/<d>.<d>`, to catch SSH/SMTP banners. That is a false-positive machine on exactly the
  # input this codebase exists to carry: `HTTP/1.10`, a lowercase `http/1.1`, an HTTP/0.9
  # two-token line and a bare `GET` are all version-fuzzing / parser-differential payloads an
  # operator sends ON PURPOSE, and `parse_request_head` keeps every one of them (`malformed?`
  # plus the verbatim octets) precisely so they reach the origin unaltered. Refusing them here
  # would have closed the connection and blamed a TLS-passthrough setting for the operator's own
  # test. A text banner is indistinguishable from such a payload on the first line, so gori does
  # not guess: SSH/SMTP-through-the-HTTP-port still waits out the head deadline, exactly as
  # before this change. That is a known gap, not an oversight — see #729.
  #
  # UNDECIDED (returns true) while nothing but blank lines has arrived: RFC 7230 §3.5 lets a
  # request line be preceded by an empty line, so a leading CR/LF is not a non-HTTP signal.
  def self.looks_like_http_request?(raw : Bytes) : Bool
    start = 0
    while start < raw.size && (raw.unsafe_fetch(start) == 0x0d_u8 || raw.unsafe_fetch(start) == 0x0a_u8)
      start += 1
    end
    return true if start >= raw.size # only blank line(s) so far — undecided, keep reading
    b = raw.unsafe_fetch(start)
    return true if b == 0x20_u8 || b == 0x09_u8 # whitespace before the request-line: a payload
    !(b < 0x20_u8 || b == 0x7f_u8)
  end

  # The request start-line's {method, target, malformed} WITHOUT parsing/allocating the header
  # block. Mirrors parse_request_head's start-line parse EXACTLY (same blank-line skip +
  # index_crlf + String.new over the request-line + split(' ') + malformed rule), so a caller
  # that only needs method+target (the active-probe dedup_key gate) keys byte-identically to a
  # full parse. The dedup_key ⇔ plan equivalence spec guards against any
  # drift from parse_request_head.
  def self.parse_request_line(raw : Bytes) : {String, String, Bool}
    from = request_line_start(raw)
    first_crlf = index_crlf(raw, from)
    method, target, _, malformed = request_fields(raw[from, (first_crlf || raw.size) - from])
    {method_string(method), String.new(target), from > 0 || malformed}
  end

  # Where the request-line starts: past any blank lines (CRLF, or a bare LF) in front of it,
  # when the line after them is shaped like a request-line. 0 for every ordinary head, and 0
  # when that line is a header field (`header_field_line?`): `\r\nHost: h` is an EMPTY
  # request-line followed by its headers, a shape a tester sends on purpose, and reading
  # `Host: h` as the request-line would take the Host the forward proxy routes it by.
  def self.request_line_start(raw : Bytes) : Int32
    i = 0
    n = raw.size
    loop do
      if i < n && raw.unsafe_fetch(i) == 0x0a_u8
        i += 1
      elsif i + 1 < n && raw.unsafe_fetch(i) == 0x0d_u8 && raw.unsafe_fetch(i + 1) == 0x0a_u8
        i += 2
      else
        return header_field_line?(raw, i) ? 0 : i
      end
    end
  end

  # Whether the line at `from` is shaped like a header field rather than a request-line,
  # decided lexically: a field is `token ":"` with the colon before any SP/HTAB, while a
  # request-line has SP after its method before any colon (an absolute-form target's colon
  # comes after that SP). The one home for that test, so the request projections cannot read
  # a line behind a blank line differently. The gate's `request_target_line` does not ask it:
  # it judges the line's own target either way.
  private def self.header_field_line?(raw : Bytes, from : Int32) : Bool
    i = from
    while i < raw.size
      case raw.unsafe_fetch(i)
      when 0x3a_u8                            then return i > from
      when 0x20_u8, 0x09_u8, 0x0d_u8, 0x0a_u8 then return false
      end
      i += 1
    end
    false
  end

  # The request-target the SCOPE GATE reads — NOT what goes on the wire.
  #
  # `parse_request_head`'s strict `split(' ')` is right for the forwarding path and must stay:
  # it feeds `resolve_forward`/`rewrite_request_line`, whose `version` is `parts[2]`, so making
  # the parse lenient would rebuild a doubled-space `GET  http://x/y HTTP/1.1` as
  # `GET /y http://x/y` — gori corrupting the operator's bytes (P7). But the same strictness
  # hands the GATE a target of `""` (doubled space / leading blank line) or of `"HTTP/1.1"`
  # (a tab between method and target), and an origin that collapses whitespace still reads the
  # real path. That gap is a Sandbox/scope BYPASS: with `include host:acme.test` +
  # `exclude string:/admin` and Sandbox on, `GET  /admin HTTP/1.1` evaluated as
  # `http://acme.test` misses the exclude and reaches the origin, while `GET /admin HTTP/1.1`
  # is 403'd. Verified end-to-end against 0.2.0.
  #
  # `Outbound` fixed exactly this on the gori-originated side (#491); this is the same
  # predicate's ONE home, which `Outbound.request_target` now delegates to rather than
  # re-deriving next to its own caller (the shape AGENTS.md flags as thrice-recurring).
  # The bytes still reach the wire byte-exact — only what the gate READS changes.
  #
  # Recovery is skipped on the common path: a well-formed line's `target` is returned as-is,
  # so the gate stays allocation-free (P6).
  def self.gate_target(req : RawRequest) : String
    return req.target unless req.malformed? || req.target.empty?
    request_target_line(String.new(req.raw_head))
  end

  # The head a proxy forwards for `req`: the client's own bytes, with an absolute-form
  # request-target (any scheme case, `Url.absolute_form?`) cut to origin form (RFC 9112
  # §3.2.2). Raises `URI::Error`/`OverflowError` on a malformed absolute target. The live
  # forward path and the Rewriter preview both read it, so a rule is previewed against the head
  # the proxy really matches it on.
  def self.origin_form_head(req : RawRequest) : Bytes
    return req.raw_head unless Gori::Url.absolute_form?(req.target)
    rewrite_request_line(req, URI.parse(req.target))
  end

  def self.origin_form(uri : URI) : String
    path = uri.path
    path = "/" if path.empty?
    uri.query ? "#{path}?#{uri.query}" : path
  end

  # Keep the URI parser's spelling of the path and query, including a
  # present but empty query. Copy both directly into the outgoing head.
  def self.rewrite_request_line(req : RawRequest, uri : URI) : Bytes
    rewrite_request_line(req, uri.path.empty? ? "/" : uri.path, uri.query)
  end

  # Splices `origin_target` over the request-target's own bytes and copies everything else
  # verbatim (P7): the method, the version, and whatever the client put after them. Rebuilding
  # the line as `method SP target SP version CRLF` kept only the first three space-separated
  # tokens, so `GET http://h/p?a b HTTP/1.1` went upstream as `GET /p?a b` — the space-in-URL
  # payload lost its version — and `… HTTP/1.1 INJECTED` lost the trailing token, while History
  # kept the client's bytes and no longer matched what was sent.
  def self.rewrite_request_line(req : RawRequest, origin_target : String, query : String? = nil) : Bytes
    raw = req.raw_head
    start = req.method.bytesize + 1
    target = req.target.to_slice
    # `parse_request_head` split the line on single spaces, so the target sits right after
    # the method and its separator. Anything else is a head this was not parsed from.
    return raw unless raw.size >= start + target.size && raw[start, target.size] == target
    tail = raw[(start + target.size)..]
    pos = start + origin_target.bytesize
    head = Bytes.new(pos + (query ? query.bytesize + 1 : 0) + tail.size)
    head[0, start].copy_from(raw[0, start])
    head[start, origin_target.bytesize].copy_from(origin_target.to_slice)
    if query
      head[pos] = 0x3f_u8 # ?
      head[pos + 1, query.bytesize].copy_from(query.to_slice)
      pos += 1 + query.bytesize
    end
    head[pos..].copy_from(tail)
    head
  end

  # Read the request-TARGET off the request line — but from the first NON-BLANK line, not
  # blindly the first line. A raw request may arrive with LEADING BLANK LINE(S) (an operator's
  # authored bytes, or a peer that emits an empty line before the request-line, which RFC 9112
  # §2.2 tells a recipient to ignore); reading the first line blindly then gates the innocuous
  # "/" while the REAL target sits on a later line and goes on the wire.
  #
  # The no-arg `split` collapses whitespace RUNS and drops empty parts, so a doubled space or a
  # tab recovers the real target; a line with no target (or an all-blank input) degrades to "/".
  # Bytes is the real implementation and String delegates, because the callers on the active
  # send path hold `Bytes` — and `String.new(bytes)` there copied the WHOLE message (head and
  # body both) on every send, for a 50 KB POST a 50 KB copy per request, to read one line.
  # `String#to_slice` is an O(1) view of the string's own bytes, so the delegation is free.
  #
  # Only the CANDIDATE LINE becomes a String, never the message. That is deliberate rather
  # than a byte-level re-implementation of the tokenizer: `strip` and the no-arg `split` are
  # Unicode-aware (U+00A0 and friends count as whitespace), so an ASCII-only byte scan would
  # answer differently for a request line carrying one — and this feeds the SCOPE GATE, where
  # a divergence is a bypass, not a rounding error. Building one line per blank prefix costs
  # nothing: real input has zero or one. `spec/outbound_spec.cr` pins the two overloads
  # against each other over a hostile corpus for exactly this reason.
  def self.request_target_line(raw : Bytes) : String
    pos = 0
    size = raw.size
    while pos < size
      nl = raw.index(0x0a_u8, pos)
      stop = nl || size
      # The line excludes the LF and keeps a trailing CR. `String#each_line` chomps `\r\n`,
      # so the two differ there — harmlessly, because both `strip` (the blank test) and the
      # no-arg `split` (the tokenizer) treat that CR as whitespace either way. The corpus in
      # spec/outbound_spec.cr covers the CR-bearing shapes for exactly this reason.
      line = String.new(raw[pos, stop - pos])
      unless line.strip.empty?
        # The line's own second token, whatever the line is shaped like. The PARSE reads a
        # header-shaped line behind blank lines as a header under an empty request-line
        # (`request_line_start`); the gate does not follow it there, because an origin that
        # skips the blank lines reads `X:y /admin HTTP/1.1` as a request for `/admin`, and no
        # origin reads the `/` an empty request-line would stand for.
        return line.split[1]? || "/"
      end
      break unless nl
      pos = nl + 1
    end
    "/"
  end

  def self.request_target_line(text : String) : String
    request_target_line(text.to_slice)
  end

  # A head `read_response_head_result` ended on a bare-LF blank line (`lf_terminated_head?`) is
  # read on LF: RFC 9112 §2.2's lenient recipient, a CR before the LF dropped with it. Every
  # other head keeps the strict CRLF-only scan, byte-for-byte as before — including a CRLFCRLF
  # head with a bare LF INSIDE it, whose strict reading `framing_ambiguous?` is built to
  # compare (see `authored_start_line` for what making this parser lenient across the board
  # broke). So the switch is the terminator, not a byte anywhere in the head. A CRLF-only
  # reader does not stop at that blank line; it reads on to a later CRLFCRLF if the message
  # has one. Where that longer reading would frame the body differently and it was already
  # buffered, the reader returned the longer head instead (`strict_reading_end`), which is
  # CRLF-terminated, reads strictly here and is refused by the framing check; so a head that
  # reaches this branch is one whose LF reading gori frames by. It is also what a stored
  # head's status and headers come back as for every caller (Probe, export, evidence,
  # bindings, MCP) — nothing is rewritten, the raw bytes stay the record (P7).
  def self.parse_response_head(raw : Bytes) : RawResponse
    v = response_lines(raw)
    build_response(raw, v.start_end, parse_headers(raw, v.headers_at, lf: v.lf), from: v.from)
  end

  # How `parse_response_head` reads a response head's lines: the status line is
  # `raw[from, start_end - from]`, the header lines start at `headers_at` (nil when the head
  # has no line after the status line) and end per `index_eol(raw, pos, lf)`. The ONE home of
  # that choice (see `parse_response_head`), so a read-only byte scan over a stored head —
  # `CacheStatus.classify` — walks the same lines the parse does without re-deriving the switch.
  record ResponseLines, from : Int32, start_end : Int32, headers_at : Int32?, lf : Bool

  def self.response_lines(raw : Bytes) : ResponseLines
    if lf_terminated_head?(raw)
      # Blank lines in front of the status line are skipped, as the reader skipped them before
      # it would let a bare-LF blank line end the head (`scan_head_end`) — so both agree on which
      # line is the status line.
      first = 0
      while first < raw.size && (raw.unsafe_fetch(first) == 0x0a_u8 || raw.unsafe_fetch(first) == 0x0d_u8)
        first += 1
      end
      nl = raw.index(0x0a_u8, first) || raw.size - 1 # an LF-terminated head always has one
      start_end = nl > first && raw.unsafe_fetch(nl - 1) == 0x0d_u8 ? nl - 1 : nl
      return ResponseLines.new(first, start_end, nl + 1, true)
    end
    first_crlf = index_crlf(raw, 0)
    ResponseLines.new(0, first_crlf || raw.size, first_crlf.try(&.+(2)), false)
  end

  # The status-line projection over `raw[from, start_end - from]`, shared by both line readings.
  private def self.build_response(raw : Bytes, start_end : Int32, headers : HeaderList,
                                  *, from : Int32 = 0) : RawResponse
    line = raw[from, start_end - from]
    first = line.index(0x20_u8)
    version = first ? version_string(line[0, first]) : ""
    rest = first ? line[first + 1..] : Bytes.empty
    second = rest.index(0x20_u8)
    status = status_code(rest[0, second || rest.size])
    reason = second ? String.new(rest[second + 1..]) : ""
    # The version token has to BE a version, not merely be present. A status line is the one
    # place junk can hide in plain sight: `split(' ')` finds "200" in the second field of
    # `<leftover bytes>HTTP/1.1 200 OK` just as happily as in a real status line, so a
    # response head that is actually the tail of the PREVIOUS body glued to the next
    # response — what an origin whose body over-ran its Content-Length leaves on a reused
    # connection — parsed as a clean 200 and reached History as one. `HTTP/` and not a
    # `HTTP/\d\.\d` match: this parser is also handed STORED heads back, and the head gori
    # synthesizes for an h2 flow spells its version `HTTP/2`, with no minor.
    malformed = !version.starts_with?("HTTP/") || status == 0
    RawResponse.new(
      raw_head: raw,
      version: version,
      status: status,
      reason: reason,
      headers: headers,
      malformed: malformed,
    )
  end

  # Strict status is exactly three ASCII digits. Work on the wire slice so
  # neither the complete line nor a separate status string has to be copied.
  private def self.status_code(token : Bytes) : Int32
    return 0 unless token.size == 3
    code = 0
    token.each do |byte|
      return 0 unless 0x30 <= byte <= 0x39
      code = code * 10 + (byte - 0x30)
    end
    code
  end

  # The status code a LENIENT client reads off a response head's status line, or nil when it
  # finds none. `build_response` above is strict on purpose and stays the record; this is the
  # other reading, the one `Body.response_framing` compares against it.
  #
  # Measured against headless Chrome (a reused socket means it read a bodyless 204): it took
  # `HTTP/1.1  204`, `http/1.1 204`, `HTTP/1.1 204\tNo Content`, `HTTP/1.1 0204`,
  # `HTTP/1.1 204x`, a leading CRLF, a leading SP or HTAB, `X HTTP/1.1 204` and
  # `XXXXHTTP/1.1 204` as a 204. It did not for five junk bytes before `HTTP`, `HTTP 204`,
  # `HTTPS/1.1 204` or `HTTP/1.1 2x04`. So it looks for `http`, any case, within a small slop
  # of the start of the line. This reading is at least that lenient and errs toward refusing:
  # past leading CR/LF it finds `http` starting within the first `LENIENT_STATUS_SLOP` bytes
  # of the line, does not require the `/`, takes the version token up to the first SP or
  # HTAB, skips the separator run, and reads the leading run of digits as the code, leading
  # zeros included. Allocation-free: it walks the bytes and never builds the line.
  def self.lenient_status(raw : Bytes) : Int32?
    line = skip_bytes(raw, 0) { |b| b == 0x0d_u8 || b == 0x0a_u8 }
    return nil unless at = lenient_http_at(raw, line)
    return nil unless sep = lenient_version_end(raw, at + 4)
    lenient_code(raw, skip_bytes(raw, sep) { |b| status_separator?(b) })
  end

  # How far into the status line `lenient_status` looks for `http` (Chrome allows four bytes).
  LENIENT_STATUS_SLOP = 8

  # Where `http` (any case) starts within the slop of the line at `line`, or nil.
  private def self.lenient_http_at(raw : Bytes, line : Int32) : Int32?
    (line...line + LENIENT_STATUS_SLOP).each do |at|
      return nil if at + 4 > raw.size
      b = raw.unsafe_fetch(at)
      return nil if b == 0x0d_u8 || b == 0x0a_u8 # the line ended first
      return at if lenient_http_prefix?(raw, at)
    end
    nil
  end

  # The index of the separator that ends the version token, or nil when the line (or the head)
  # ends inside it.
  private def self.lenient_version_end(raw : Bytes, from : Int32) : Int32?
    i = skip_bytes(raw, from) { |b| !status_separator?(b) && b != 0x0d_u8 && b != 0x0a_u8 }
    i < raw.size && status_separator?(raw.unsafe_fetch(i)) ? i : nil
  end

  # The leading run of digits at `from` as a code, or nil when there is none. Past three digits
  # the value stops growing: it is no bodyless code either way, and it cannot overflow.
  private def self.lenient_code(raw : Bytes, from : Int32) : Int32?
    stop = skip_bytes(raw, from) { |b| b >= 0x30_u8 && b <= 0x39_u8 }
    return nil if stop == from
    code = 0
    (from...stop).each { |j| code = code * 10 + (raw.unsafe_fetch(j) - 0x30_u8) if code < 1000 }
    code
  end

  # The first index at or after `from` whose byte the block rejects, or `raw.size`.
  private def self.skip_bytes(raw : Bytes, from : Int32, & : UInt8 -> Bool) : Int32
    i = from
    while i < raw.size && yield raw.unsafe_fetch(i)
      i += 1
    end
    i
  end

  private def self.lenient_http_prefix?(raw : Bytes, at : Int32) : Bool
    raw.unsafe_fetch(at) | 0x20_u8 == 'h'.ord && raw.unsafe_fetch(at + 1) | 0x20_u8 == 't'.ord &&
      raw.unsafe_fetch(at + 2) | 0x20_u8 == 't'.ord && raw.unsafe_fetch(at + 3) | 0x20_u8 == 'p'.ord
  end

  private def self.status_separator?(b : UInt8) : Bool
    b == 0x20_u8 || b == 0x09_u8
  end

  # Forwarding/serialization is byte-exact: emit the captured head as-is (P7).
  def self.serialize_head(req : RawRequest) : Bytes
    req.raw_head
  end

  def self.serialize_head(resp : RawResponse) : Bytes
    resp.raw_head
  end

  # `head` with every header FIELD named `lower_name` the block ACCEPTS removed, and every
  # other byte copied verbatim (P7) — start-line, field order, each line's own terminator, the
  # blank line and everything after it included. The block is handed the field-VALUE bytes
  # (OWS trimmed) and returns whether that field goes.
  #
  # Returns the INPUT slice when nothing was dropped, so a caller can tell by identity that it
  # still holds the peer's bytes and keep the byte-exact path rather than forwarding a copy —
  # and allocates nothing at all in that case (see the buffer below).
  #
  # The one home for "drop a header field without rewriting the head". Two callers have wanted
  # it for opposite reasons — `WS::Handshake.strip_extensions` removes a field by NAME alone
  # (an offer gori will not relay), `AltSvc.strip_h3` removes it only for the values that
  # advertise a transport gori cannot see — and a second hand-rolled line-walk is how the two
  # would drift on the parts that must not vary.
  #
  # ## The line view is `parse_headers`'s, and the VALUE view is a lenient client's
  #
  # Lines are framed on CRLF and the block ends at the blank line, which is exactly what
  # `parse_headers` reads. That is not a detail: an earlier version split on LF alone, so a
  # bare LF smuggled INSIDE a field value made this scan see a header the parser never did,
  # and dropping it cut the interior out of a field nobody asked about — turning a delivered
  # 200 into a framing refusal, but only while the switch that gated it was on. A head with no
  # CRLF at all has no header block by this view and is returned untouched.
  #
  # The one exception is the parser's own: a head ENDED on a bare-LF blank line
  # (`lf_terminated_head?`) is what `parse_response_head` reads on LF, so this walks it on LF
  # too (a CR before the LF belongs to the terminator) — the same view, still, just the other
  # one. Each line keeps its own terminator either way.
  #
  # An obs-fold continuation (RFC 7230 §3.2.4 — a line beginning with SP/HTAB) is part of the
  # field above it, so it is dropped WITH that field: leaving it behind orphans a continuation
  # onto the line before it, which is gori manufacturing a malformed head out of a well-formed
  # one. For the same reason the block is handed the JOINED value, which is more than the
  # parser's projection records (`parse_headers` keeps only the first line and ignores the
  # continuation entirely). Deliberate, and in the safe direction: this decides what LEAVES the
  # machine, so the question is what a lenient recipient will act on, not what gori filed.
  #
  # Still not matched, and it cannot be from here: a field-name with whitespace before the
  # colon (`Alt-Svc : x`). `parse_headers` records that name with the space still on it, so no
  # caller's own gate recognises the field either — the whole path agrees, and a conforming
  # recipient rejects the field too (RFC 9112 §5.1).
  def self.strip_header_lines(head : Bytes, lower_name : String, & : Bytes -> Bool) : Bytes
    lf = lf_terminated_head?(head)
    start_eol = index_eol(head, 0, lf)
    return head if start_eol.nil? # no CRLF → no header block, exactly as `parse_headers` reads it
    io = nil.as(IO::Memory?)
    pos = after_eol(head, start_eol)
    while pos < head.size
      eol = index_eol(head, pos, lf)
      line_end = eol || head.size
      break if line_end == pos # the blank line ends the header block
      value = header_line_value(head[pos, line_end - pos], lower_name)
      field_end, folded = fold_field(head, eol ? after_eol(head, eol) : head.size, value, lf)
      drop = value ? yield(folded || value) : false
      if drop
        # The buffer is allocated HERE, on the first field that goes, and seeded with
        # everything walked past so far. A head that keeps every field therefore allocates
        # nothing at all — which is the case that matters, because the caller asking this
        # question asks it of every message once the switch it gates is on.
        io ||= IO::Memory.new(head.size).tap(&.write(head[0, pos]))
      elsif io
        io.write(head[pos, field_end - pos])
      end
      pos = field_end
    end
    return head unless io
    io.write(head[pos, head.size - pos]) # the blank line and whatever follows it, verbatim
    io.to_slice
  end

  # Walk the obs-fold continuation lines (RFC 7230 §3.2.4 — a line beginning with SP/HTAB)
  # under a field that starts at `after`, and return where the whole field ends plus its JOINED
  # value. The join is built only when the caller has a `value` to join onto, so a field nobody
  # asked about costs the walk and nothing else.
  private def self.fold_field(head : Bytes, after : Int32, value : Bytes?,
                              lf : Bool = false) : {Int32, Bytes?}
    folded = nil.as(IO::Memory?)
    while after < head.size &&
          (head.unsafe_fetch(after) == 0x20_u8 || head.unsafe_fetch(after) == 0x09_u8)
      cont_eol = index_eol(head, after, lf)
      cont_end = cont_eol || head.size
      if value
        f = (folded ||= IO::Memory.new.tap(&.write(value)))
        f << ' ' # §3.2.4: a fold unfolds to SP
        f.write(trim_ows(head[after, cont_end - after]))
      end
      after = cont_eol ? after_eol(head, cont_eol) : head.size
    end
    {after, folded.try(&.to_slice)}
  end

  # Where the line starting at `from` ends: its CRLF (`lf` false, `parse_headers`' view), or
  # for a head read on LF its LF — or the CR right before that LF. nil when the line runs on.
  # Public with `after_eol` for the read-only scans that walk `response_lines`' lines.
  def self.index_eol(head : Bytes, from : Int32, lf : Bool) : Int32?
    return index_crlf(head, from) unless lf
    return nil unless nl = head.index(0x0a_u8, from)
    nl > from && head.unsafe_fetch(nl - 1) == 0x0d_u8 ? nl - 1 : nl
  end

  # The first byte after the terminator that starts at `eol` (CRLF or a lone LF).
  def self.after_eol(head : Bytes, eol : Int32) : Int32
    head.unsafe_fetch(eol) == 0x0d_u8 ? eol + 2 : eol + 1
  end

  # The field-VALUE bytes of `line` when its field-name is exactly `lower_name` (ASCII
  # case-insensitive), nil otherwise. A colon-less line — the blank line that ends the head,
  # or a garbage line — never matches.
  #
  # The value is trimmed of the line terminator and of OWS on both sides (RFC 9110 §5.5), and
  # is a VIEW into `head`: no copy, and no String round-trip that a non-UTF-8 value would not
  # survive.
  def self.header_line_value(line : Bytes, lower_name : String) : Bytes?
    colon = line.index(0x3a_u8) # ':'
    return nil unless colon
    return nil unless AsciiBytes.range_eq_ci?(line, 0, colon, lower_name.to_slice)
    trim_ows(line[colon + 1, line.size - colon - 1])
  end

  # `line` with OWS (and any line terminator) trimmed off both ends, as a VIEW.
  private def self.trim_ows(line : Bytes) : Bytes
    start = 0
    stop = line.size
    while stop > start && ows?(line.unsafe_fetch(stop - 1))
      stop -= 1
    end
    while start < stop && ows?(line.unsafe_fetch(start))
      start += 1
    end
    line[start, stop - start]
  end

  # SP / HTAB / CR / LF — the terminator and the optional whitespace around a field-value.
  private def self.ows?(b : UInt8) : Bool
    b == 0x20_u8 || b == 0x09_u8 || b == 0x0d_u8 || b == 0x0a_u8
  end

  # Whether `s` may be written onto a request line as ONE space-delimited token — the
  # method, the request target, or an authority. False for any octet at or below SP
  # (0x20, which covers SP, HTAB, CR, LF and NUL) and for DEL (0x7F).
  #
  # A request line is `METHOD SP target SP version`, so a single SP inside any of the three
  # forges it: `GET /a b HTTP/1.1` reads to a lenient origin as target `/a` and version `b`,
  # and gori then records a request it did not send. CR or LF is the worse half of the same
  # class — it terminates the line and splices a second, fully attacker-chosen request onto
  # the connection.
  #
  # This is the one home for that rule. gori has now hit the same shape in three subsystems
  # (#390 a crawled `<a href>` in Discover, #394 a raw space in the same, #397 a redirect
  # `Location` in the fuzzer), each time because the rule was written next to one caller and
  # the next subsystem did not know it existed. It lives with the HTTP/1 framing predicates
  # because that is what it is, and because every engine and every surface already depends on
  # this codec — `Fuzz::Engine`'s redirect follower and the MCP request builder's
  # `reject_token_breakers` both call it, and `Discover::Headers.safe_url?` (CR/LF only today)
  # is the third caller once #394 settles whether Discover encodes or refuses.
  #
  # It does NOT apply to bytes an operator handed gori to replay: those go out verbatim,
  # malformed or not (P7). It applies where gori SYNTHESIZES a request line out of text that
  # a remote chose.
  def self.request_token_safe?(s : String) : Bool
    # Bytes, not chars: the multi-byte UTF-8 continuation octets are all >= 0x80, so this is
    # identical to the char-wise test on valid input and correct on invalid input too.
    s.each_byte { |b| return false if b <= 0x20_u8 || b == 0x7f_u8 }
    true
  end

  # Whether `name` is an RFC 7230 §3.2 field-name token. The request-token predicate owns the
  # framing half (whitespace, controls, and DEL); this adds the tchar alphabet, including the
  # printable separators that are legal in a request target but not a field name. Header names
  # are ASCII by definition, so non-ASCII UTF-8 and invalid bytes are rejected here.
  def self.header_name_safe?(name : String) : Bool
    return false if name.empty? || !request_token_safe?(name)
    name.each_byte do |b|
      next if b.unsafe_chr.ascii_alphanumeric? || TCHAR_PUNCT.includes?(b)
      return false
    end
    true
  end

  # The non-alphanumeric tchars (RFC 9110 §5.6.2).
  private TCHAR_PUNCT = "!#$%&'*+-.^_`|~".to_slice

  # Whether rewriting a Content-Length line to a canonical count preserves its meaning. The
  # whole line is replaced by the rewrite, so an indented obs-fold or non-decimal value is an
  # operator-authored probe and must stay untouched. Shared by Repeater and structured import.
  # Whitespace before the colon (`Content-Length : 5`) is the same kind of probe as the
  # obs-fold: the rewrite would drop it.
  def self.rewritable_length_header?(line : String) : Bool
    return false if line.starts_with?(' ') || line.starts_with?('\t')
    name, colon, value = line.partition(':')
    return false if colon.empty? || name.ends_with?(' ') || name.ends_with?('\t')
    digits = value.strip
    !digits.empty? && digits.each_char.all?(&.ascii_number?)
  end

  # Whether head `line` is the `lower_name` header, the way a whitespace-lenient origin reads
  # it: the text before the first `:` with surrounding whitespace trimmed, compared ASCII
  # case-insensitively. So `Transfer-Encoding : chunked` and an obs-folded ` Content-Length: 5`
  # both count — the DETECTION half of the auto-CL guards, which must see an obfuscated
  # framing header to leave it alone (`Fuzz::ContentLength.cl_line?` is the byte-level twin).
  def self.header_line_named?(line : String, lower_name : String) : Bool
    colon = line.byte_index(':'.ord)
    !colon.nil? && line.byte_slice(0, colon).strip.compare(lower_name, case_insensitive: true) == 0
  end

  # Index of the CRLF at or after `from`, or nil if none. Scans the raw bytes so
  # the parser never materializes the whole head as a String (P7: raw is truth).
  private def self.index_crlf(raw : Bytes, from : Int32) : Int32?
    # Slice#index uses memchr. A bare LF does not end a strict line.
    while cr = raw.index(0x0d_u8, from)
      from = cr + 1
      return cr if from < raw.size && raw[from] == 0x0a_u8
    end
    nil
  end

  # RFC 7230 §3.2.4: a field-name must be followed IMMEDIATELY by ':' with NO
  # whitespace, and obs-fold (a header line beginning with SP/HTAB) is obsolete and
  # forbidden in a request. Either form hides a header from parse_headers (whose name
  # match is exact) while a whitespace-lenient backend still reads it — so `Transfer-
  # Encoding : chunked` or an obs-folded TE slips past gori's CL/TE framing checks and
  # smuggles a request past the proxy. Return true when the header block contains
  # whitespace before a colon or an obs-fold continuation line, so the caller can reject
  # the message (record + close) exactly like the other ambiguous-framing vectors.
  #
  # A bare LF (0x0a not immediately preceded by 0x0d) used as an in-head line terminator
  # is the same class of vector: the CRLF-only index_crlf/parse_headers scan misses the
  # header after it (folding it into the previous value), yet an LF-lenient backend
  # (RFC 7230 §3.5) still reads it — a hidden Transfer-Encoding/Content-Length. read_head
  # only ever returns a head ending in CRLFCRLF, so a well-formed head has every LF
  # CR-preceded; reject any that doesn't.
  #
  # A bare CR (0x0d NOT immediately followed by 0x0a) is the mirror image and is rejected
  # for the same reason: index_crlf/parse_headers only ever break a line on the 2-byte
  # CRLF, so a lone CR is just another byte inside the current field-value and everything
  # after it — up to the next real CRLF — is swallowed into that value. A recipient that
  # treats a lone CR as end-of-line (they exist; CR is not a legal field-vchar, so parsers
  # differ on what to do with one) reads the smuggled `Transfer-Encoding: chunked` sitting
  # after it. CR is never valid inside a field-value (RFC 7230 §3.2.6 field-vchar is
  # VCHAR/obs-text), so this can't false-positive on conformant traffic. A CR as the very
  # last byte counts as bare: a genuine head always ends CRLFCRLF, never a dangling CR.
  def self.obfuscated_header?(raw : Bytes) : Bool
    pos = 0
    fields = true
    while pos < raw.size
      lf = raw.index(0x0a_u8, pos)
      if lf
        return true if lf == pos || raw[lf - 1] != 0x0d_u8
        line_end = lf - 1
      else
        line_end = raw.size
      end
      # Any CR before the terminator is unpaired. Check the whole
      # input, even past a blank line, as the separate byte pass did.
      return true if raw[pos...line_end].includes?(0x0d_u8)
      if fields && pos > 0
        if line_end == pos
          fields = false
        else
          return true if obfuscated_field?(raw, pos, line_end)
        end
      end
      break unless lf
      pos = lf + 1
    end
    false
  end

  # A continuation line or whitespace between field-name and colon:
  # the byte just before the first ':' is SP/HTAB (`Transfer-Encoding : chunked`), which the
  # exact-match framing lookups cannot see but a lenient backend still reads.
  private def self.obfuscated_field?(raw : Bytes, pos : Int32, line_end : Int32) : Bool
    first = raw[pos]
    return true if first == 0x20_u8 || first == 0x09_u8
    colon = raw[pos...line_end].index(0x3a_u8)
    return false unless colon && colon > 0
    prev = raw[pos + colon - 1]
    prev == 0x20_u8 || prev == 0x09_u8
  end

  # The only header names body framing ever reads (see Body.request_framing /
  # Body.response_framing). Obfuscation that cannot change one of these cannot move the
  # body boundary, so it cannot desync anyone. Lowercase, for the stripped-name compare.
  FRAMING_NAMES = {"content-length", "transfer-encoding"}

  # True when a LENIENT recipient would read DIFFERENT body-framing headers out of `raw`
  # than gori's strict CRLF-only parse did (`headers`, i.e. what parse_headers produced).
  #
  # For a bare-LF-TERMINATED response head the "strict" side is `parse_response_head`'s LF
  # reading instead (RFC 9112 §2.2), and the comparison is between two LF-lenient readers:
  # they still split on a lone CR, an obs-fold or `Content-Length : 5`, and any of those on a
  # framing header is refused here exactly as it is in a CRLF head. A CRLF-only reader is a
  # third party, and it is NOT absent: it reads on past that blank line to the next CRLFCRLF.
  # The response reader answers for it when that CRLFCRLF is buffered (`strict_reading_end`
  # hands back the longer head, which this then judges the old way); when it is not, the
  # connection is retired and leftover bytes are flagged on the flow.
  #
  # This is the RESPONSE-side counterpart to obfuscated_header?, and it is deliberately
  # narrower. request_framing rejects on ANY obfuscation because a request's peer is the
  # operator's own browser, which never emits one — so a blunt rule costs nothing. A
  # RESPONSE's peer is the whole internet, and the sloppy-but-harmless origins that emit a
  # bare LF or an obs-fold on some unrelated header (embedded devices, legacy CGI) are
  # exactly the systems a pentester points gori at. Refusing those outright would break the
  # target's pages and read as "gori is broken". So: reject only when the ambiguity actually
  # lands on Content-Length / Transfer-Encoding, and let everything else through byte-exact.
  #
  # obfuscated_header? is the cheap gate — a clean CRLF head can hide nothing, so the common
  # path is one byte scan and no allocation at all; only a head that already looks odd pays
  # for the two views.
  #
  # The views can agree and the message still be read two ways: `Content-Length: 5\n\r\nX: y\r\n
  # \r\nhello` gives both `content-length:5`, but a lenient recipient ENDS THE HEAD at the
  # `\n\r\n` and takes `X: y\r` as the body, where this parse takes `hello`. So a head a lenient
  # recipient ends early (`lenient_head_end`) is ambiguous too once it declares a body — a
  # Content-Length other than 0 or any Transfer-Encoding. Without one, only the head/body split
  # inside this one message differs, never where the next message starts: a close-delimited
  # body ends at the close for every reader, and a length-0 one ends at gori's head, with the
  # rest left on a connection gori retires and flags (the bare-LF rules in `ClientConn`).
  def self.framing_ambiguous?(raw : Bytes, headers : HeaderList) : Bool
    return false unless obfuscated_header?(raw)
    lenient = lenient_framing_view(raw)
    return true if strict_framing_view(headers) != lenient
    lenient_head_end(raw) < raw.size && declares_body?(lenient)
  end

  # Whether a framing view declares a body: a Content-Length other than 0, or any
  # Transfer-Encoding (whose framing, chunked or close-delimited, is the coding's to decide).
  private def self.declares_body?(view : Array(String)) : Bool
    view.any? { |entry| entry.starts_with?("transfer-encoding:") || entry != "content-length:0" }
  end

  # Where a LENIENT recipient ends the head — past the first empty line by `lenient_framing_view`'s
  # own line model (a line ends at CR, LF or CRLF) — or raw.size when it runs to the end.
  private def self.lenient_head_end(raw : Bytes) : Int32
    pos = lenient_after_start_line(raw)
    while pos < raw.size
      stop = lenient_line_end(raw, pos)
      return lenient_next_line(raw, stop) if stop == pos # the empty line ends the head
      pos = lenient_next_line(raw, stop)
    end
    raw.size
  end

  # The framing headers as gori's STRICT parse sees them, "name:value" in wire order.
  # parse_headers keeps the field-name UNSTRIPPED, so `Transfer-Encoding : chunked` arrives
  # here named "transfer-encoding " and correctly fails to match FRAMING_NAMES — that
  # blindness is precisely what this view is measuring.
  private def self.strict_framing_view(headers : HeaderList) : Array(String)
    view = [] of String
    headers.each do |h|
      name = h.name.downcase
      view << "#{name}:#{h.value}" if FRAMING_NAMES.includes?(name)
    end
    view
  end

  # The framing headers as a LENIENT recipient would see them, in the same "name:value"
  # shape so the two views compare directly: a line ends at CR, LF *or* CRLF (not only
  # CRLF); a line starting with SP/HTAB is an obs-fold continuation appended to the
  # previous field-value; and the field-name is stripped before it is matched.
  private def self.lenient_framing_view(raw : Bytes) : Array(String)
    view = [] of String
    pos = lenient_after_start_line(raw)
    folds_into = -1 # index in `view` an obs-fold continuation would extend, or -1
    # The value being extended, built once: a head of nothing but folds would otherwise copy the
    # whole value again for every line.
    folded = nil.as(String::Builder?)
    while pos < raw.size
      stop = lenient_line_end(raw, pos)
      break if stop == pos # empty line → end of headers
      line = raw[pos, stop - pos]
      first = line.unsafe_fetch(0)
      if first == 0x20_u8 || first == 0x09_u8 # obs-fold: continues the previous field-value
        if folds_into >= 0
          folded ||= String::Builder.new.tap(&.<<(view[folds_into]))
          folded << ' ' << String.new(line).strip
        end
        pos = lenient_next_line(raw, stop)
        next
      end
      if folded
        view[folds_into] = folded.to_s
        folded = nil
      end
      if (kv = lenient_header(line)) && FRAMING_NAMES.includes?(kv[0])
        view << "#{kv[0]}:#{kv[1]}"
        folds_into = view.size - 1
      else
        folds_into = -1
      end
      pos = lenient_next_line(raw, stop)
    end
    view[folds_into] = folded.to_s if folded
    view
  end

  # Where the header lines start for a lenient recipient: past any blank lines in front of the
  # start-line (the response reader skips the same ones, see `scan_head_end`) and the start-line.
  private def self.lenient_after_start_line(raw : Bytes) : Int32
    first = 0
    while first < raw.size && (raw.unsafe_fetch(first) == 0x0a_u8 || raw.unsafe_fetch(first) == 0x0d_u8)
      first += 1
    end
    lenient_next_line(raw, lenient_line_end(raw, first))
  end

  # Index of the first CR or LF at/after `pos` (i.e. where a lenient recipient ends the
  # line), or raw.size when the line runs to the end of the buffer.
  private def self.lenient_line_end(raw : Bytes, pos : Int32) : Int32
    i = pos
    while i < raw.size
      b = raw.unsafe_fetch(i)
      break if b == 0x0d_u8 || b == 0x0a_u8
      i += 1
    end
    i
  end

  # Start of the next line, stepping over the terminator at `stop`. CRLF counts as ONE
  # terminator; a lone CR and a lone LF each end a line on their own.
  private def self.lenient_next_line(raw : Bytes, stop : Int32) : Int32
    return stop if stop >= raw.size
    crlf = raw.unsafe_fetch(stop) == 0x0d_u8 && stop + 1 < raw.size && raw.unsafe_fetch(stop + 1) == 0x0a_u8
    stop + (crlf ? 2 : 1)
  end

  # {stripped+downcased field-name, stripped field-value} of one header line, or nil when
  # the line carries no colon (a lenient recipient has no header to read out of it either).
  private def self.lenient_header(line : Bytes) : {String, String}?
    colon = line.index(0x3a_u8) # ':'
    return nil unless colon
    {String.new(line[0, colon]).strip.downcase,
     String.new(line[colon + 1, line.size - colon - 1]).strip}
  end

  # The header lines from `pos` (the first byte after the start line; nil when the head has no
  # start-line terminator, so no header block) up to the blank line that ends them. A line
  # ends at its CRLF; with `lf` (`parse_response_head` on an `lf_terminated_head?`) it ends at
  # LF, and a CR right before that LF is part of the terminator. A lone CR anywhere else stays
  # a byte of its line, exactly as a lone LF does in the CRLF reading — which is what lets
  # `framing_ambiguous?` still catch a CR-hidden Content-Length on an LF head.
  #
  # It scans the raw bytes in place: only the header name/value Strings are allocated — no
  # whole-head String and no per-line String array (see codec_bench). Byte-for-byte
  # equivalent to the old `String.new(raw).split(CRLF)` projection: name is bytes-before-colon
  # (unstripped), value is bytes-after-colon stripped; an empty line ends headers; a
  # colon-less line is skipped (raw_head still keeps it).
  private def self.parse_headers(raw : Bytes, pos : Int32?, lf : Bool = false) : HeaderList
    list = HeaderList.new
    return list if pos.nil?
    while pos < raw.size
      eol = lf ? index_eol(raw, pos, true) : index_crlf(raw, pos)
      line_end = eol || raw.size
      break if line_end == pos # empty line → end of headers
      add_header(list, raw[pos, line_end - pos])
      break if eol.nil? # last line, no terminator
      pos = lf ? after_eol(raw, eol) : eol + 2
    end
    list
  end

  # A small fixed set avoids a per-message name allocation. Match
  # exact octets only, since HeaderList exposes the original spelling.
  private def self.header_name(name : Bytes) : String
    case name
    when "Host".to_slice              then "Host"
    when "Content-Length".to_slice    then "Content-Length"
    when "Content-Type".to_slice      then "Content-Type"
    when "Connection".to_slice        then "Connection"
    when "Accept".to_slice            then "Accept"
    when "User-Agent".to_slice        then "User-Agent"
    when "Accept-Encoding".to_slice   then "Accept-Encoding"
    when "Transfer-Encoding".to_slice then "Transfer-Encoding"
    else                                   String.new(name)
    end
  end

  # A line without a colon is skipped.
  private def self.add_header(list : HeaderList, line : Bytes) : Nil
    return unless colon = line.index(0x3a_u8) # ':'
    name = header_name(line[0, colon])
    # AsciiBytes.trim covers the same ASCII whitespace as String#strip
    # (including VT and FF). Only a non-ASCII edge can still need Unicode
    # trimming. These values also feed framing lookups.
    bytes = AsciiBytes.trim(line[colon + 1..])
    value = String.new(bytes)
    value = value.strip unless bytes.empty? || (bytes.first < 0x80 && bytes.last < 0x80)
    list << Header.new(name, value)
  end
end
