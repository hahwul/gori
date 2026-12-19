require "./ws_proto/frame"
require "./ws_proto/socketio"
require "./ws_proto/signalr"
require "./ws_proto/stomp"
require "./ws_proto/sockjs"
require "./ws_proto/action_cable"
require "./store/models"
require "./plural"

module Gori
  module WsProto
    extend self

    # Detection order. Only matters where two decoders could both claim a payload, which the
    # envelopes are chosen to prevent — a `0x1e` terminator, a NUL terminator, a leading digit,
    # a leading frame letter and a JSON object are disjoint — so this is the tie-break of last
    # resort, most-specific first.
    DECODERS = [
      {SignalR::NAME, SignalR::LABEL, ->SignalR.decode(Bytes), ->SignalR.hinted?(String)},
      {Stomp::NAME, Stomp::LABEL, ->Stomp.decode(Bytes), ->Stomp.hinted?(String)},
      {SocketIo::NAME, SocketIo::LABEL, ->SocketIo.decode(Bytes), ->SocketIo.hinted?(String)},
      {SockJs::NAME, SockJs::LABEL, ->SockJs.decode(Bytes), ->SockJs.hinted?(String)},
      {ActionCable::NAME, ActionCable::LABEL, ->ActionCable.decode(Bytes), ->ActionCable.hinted?(String)},
    ]
    PROTOCOLS = DECODERS.map(&.[0])
    private alias Readers = Array({String, Proc(Bytes, Array(Decoded)?)})

    # The decoded records a transcript carries, in transcript order. Empty ⇒ no pane.
    #
    # `subprotocols` is the handshake's negotiated `Sec-WebSocket-Protocol`, and it is a HINT
    # ONLY — the `GraphqlWs` lesson, one protocol family over. It can switch a decoder on for a
    # transcript whose every frame is weak (a STOMP session that only ever heartbeats), and it
    # can never make a frame decode as something its bytes do not say: the payload is always
    # the authority. A server that echoes `actioncable-v1-json` over a socket carrying
    # something else therefore costs a failed parse, not a wrong pane.
    def from_messages(msgs : Array(Store::WsMessage),
                      subprotocols : Array(String)? = nil) : Array(Frame)
      enabled = enabled_readers(msgs, subprotocols)
      return [] of Frame if enabled.empty?
      frames = [] of Frame
      msgs.each_with_index do |m, i|
        next unless decodable?(m)
        records = decode_frame(m.payload, enabled) || next
        records.each do |(protocol, d, via)|
          # Only an actual extra record proves overflow. The tail may be entirely
          # binary messages, notices or text that none of the readers recognizes.
          if frames.size >= MAX_FRAMES
            cap_marker(frames)
            return frames
          end
          frames << Frame.new(i + 1, m.direction, protocol, d.kind, d.name, d.id, d.note,
            d.payload, via)
        end
      end
      frames
    end

    # The cap is a fact about the RESULT, and it is reported the way `MAX_RECORDS` is reported
    # inside a single frame: as a row. A list that simply stops at 500 reads as "the socket said
    # nothing more" — and on a LIVE socket it is worse, because the pane then sits on the oldest
    # decoded frames while MESSAGES keeps growing, with nothing on screen saying which it is.
    #
    # The marker borrows the last real frame's coordinates so `primary` and `protocols` — which
    # answer "what does this socket speak" — are not perturbed by a row that speaks nothing.
    private def cap_marker(frames : Array(Frame)) : Nil
      last = frames.last? || return
      frames << Frame.new(last.index, last.direction, last.protocol, TRUNCATION_KIND, nil, nil,
        "#{MAX_FRAMES}-frame cap reached; later frames are not decoded — MESSAGES has them all",
        nil, nil)
    end

    # Which decoders this transcript has EARNED. A protocol is enabled by one unmistakable
    # frame (see `Decoded#strong`) or by the handshake naming it — never by a frame that is
    # merely consistent with it. Without this pass a one-character `h` heartbeat would light
    # up the SockJS pane on any socket that sends the letter h, and a chat protocol sending
    # `2` as a text frame would be reported as Socket.IO.
    private def enabled_readers(msgs : Array(Store::WsMessage),
                                subprotocols : Array(String)?) : Readers
      strong = Set(String).new
      examined = 0
      msgs.each do |m|
        break if examined >= MAX_EXAMINE || strong.size == PROTOCOLS.size
        next unless decodable?(m)
        examined += 1
        sniff(m.payload, strong, unwrap: true)
      end
      # Version affects the displayed headers only. Sniffing needs just the command
      # and frame boundaries. Bind the reader once for both bare and wrapped records.
      DECODERS.compact_map do |(name, _, read, hint)|
        next unless strong.includes?(name) || subprotocols.try(&.any? { |s| hint.call(s) })
        if name == Stomp::NAME && Stomp.v10?(subprotocols)
          read = ->(bytes : Bytes) { Stomp.decode(bytes, unescape_headers: false) }
        end
        {name, read}
      end
    end

    # Record every protocol that reads `payload` unmistakably. `unwrap` follows a SockJS
    # envelope one layer down, because the protocol SockJS carries is the one an operator came
    # for and its strong frames only ever appear inside the wrapper.
    private def sniff(payload : Bytes, strong : Set(String), *, unwrap : Bool) : Nil
      DECODERS.each do |(p, _, read, _)|
        next if strong.includes?(p) && !(unwrap && p == SockJs::NAME)
        records = read.call(payload) || next
        strong << p if records.any?(&.strong)
        next unless unwrap && p == SockJs::NAME
        records.each do |d|
          inner = d.payload || next
          sniff(inner.to_slice, strong, unwrap: false)
        end
      end
    end

    # The first enabled decoder that reads the frame, as {protocol, record, via} triples.
    private def decode_frame(payload : Bytes,
                             enabled : Readers) : Array({String, Decoded, String?})?
      enabled.each do |(p, read)|
        records = read.call(payload) || next
        return expand_sockjs(records, enabled) if p == SockJs::NAME
        return records.map { |d| {p, d, nil.as(String?)} }
      end
      nil
    end

    # A SockJS message frame carries another protocol's frame as a JSON string. Hand each
    # unwrapped message to the other enabled decoders and report the winner as itself, tagged
    # with the wrapper it arrived in; a message nothing claims stays a SockJS message, showing
    # the unwrapped text — which is still strictly more than the raw `a["…\"…\"…"]` said.
    private def expand_sockjs(records : Array(Decoded),
                              enabled : Readers) : Array({String, Decoded, String?})
      out = [] of {String, Decoded, String?}
      records.each do |d|
        inner = d.payload
        if inner && d.kind == "message"
          if got = decode_inner(inner.to_slice, enabled)
            got.each { |(p, id)| out << {p, id, SockJs::NAME} }
            next
          end
        end
        out << {SockJs::NAME, d, nil.as(String?)}
      end
      out
    end

    private def decode_inner(payload : Bytes,
                             enabled : Readers) : Array({String, Decoded})?
      enabled.each do |(p, read)|
        next if p == SockJs::NAME # a SockJS frame never wraps another SockJS frame
        records = read.call(payload) || next
        return records.map { |d| {p, d} }
      end
      nil
    end

    # TEXT frames only, and never a `notice?` row: those are gori's own prose ABOUT the socket
    # (the handshake advisory, the ping-flood marker), not a frame a peer sent — decoding one
    # would report gori's diagnostics as the application's traffic.
    private def decodable?(m : Store::WsMessage) : Bool
      m.text? && !m.notice? && !m.payload.empty? && m.payload.size <= MAX_FRAME
    end

    # The `Sec-WebSocket-Protocol` tokens the handshake carries, folded and de-duplicated.
    # Both heads are read: the request OFFERS a list and the 101 response names the one the
    # server accepted, and a capture may hold either side alone.
    def subprotocols(*heads : Bytes?) : Array(String)
      out = [] of String
      heads.each do |head|
        h = head || next
        tokens = [] of String
        String.new(h).scrub.each_line do |raw|
          line = raw.chomp
          break if line.empty? # the blank line ends the head
          idx = line.index(':') || next
          next unless line[0, idx].strip.compare("sec-websocket-protocol", case_insensitive: true) == 0
          line[(idx + 1)..].split(',') do |tok|
            t = tok.strip.downcase
            tokens << t unless t.empty?
          end
        end
        # The server's STOMP selection supersedes the offered versions. Keep
        # unrelated hints and request-only captures working as before.
        out.reject! { |s| Stomp.hinted?(s) } if tokens.any? { |s| Stomp.hinted?(s) }
        out.concat(tokens)
      end
      out.uniq!
    end

    def label(protocol : String) : String
      DECODERS.find { |d| d[0] == protocol }.try(&.[1]) || protocol
    end

    # The protocol a pane should NAME itself after: the one that read the most records, ties
    # broken by `PROTOCOLS` order.
    #
    # SockJS is excluded while anything else is present, and NOT as a tie-break: it is a
    # wrapper, and its `o`/`h`/`c` lifecycle frames routinely outnumber the messages it
    # carries — a session that opened, heartbeat twice, closed and sent one STOMP frame is a
    # STOMP session, and a chip reading SOCKJS names the shim instead of the protocol the
    # operator is working in. Counting alone got that backwards.
    def primary(frames : Array(Frame)) : String?
      return nil if frames.empty?
      counts = Hash(String, Int32).new(0)
      frames.each { |f| counts[f.protocol] += 1 unless f.kind == TRUNCATION_KIND }
      return nil if counts.empty?
      carried = PROTOCOLS.select { |p| p != SockJs::NAME && counts.has_key?(p) }
      candidates = carried.empty? ? [SockJs::NAME] : carried
      best = candidates.max_of { |p| counts[p] }
      candidates.find { |p| counts[p] == best }
    end

    # The distinct protocols present, in `PROTOCOLS` order.
    def protocols(frames : Array(Frame)) : Array(String)
      seen = frames.map(&.protocol).to_set
      PROTOCOLS.select { |p| seen.includes?(p) }
    end

    # The one-line header for a decoded record: who sent it, which frame it came out of, and
    # every name the envelope carries. One spelling, so the TUI pane, `gori run show` and a
    # copied line all read identically.
    def header(f : Frame) : String
      String.build do |io|
        io << (f.direction == "out" ? "→" : "←")
        io << " frame #" << f.index << ' ' << f.protocol
        f.via.try { |v| io << " via " << v }
        io << ' ' << f.kind
        f.name.try { |n| io << ' ' << n }
        f.id.try { |v| io << " id=" << v }
        f.note.try { |v| io << " (" << v << ')' }
      end
    end

    # The pane text: every decoded record in transcript order under its header.
    def display(frames : Array(Frame)) : String
      String.build do |io|
        frames.each_with_index do |f, i|
          io << "\n\n" if i > 0
          io << "# --- " << header(f) << " ---"
          f.payload.try { |p| io << '\n' << p }
        end
      end
    end

    # A one-line summary for a pane header / CLI section title.
    def summary(frames : Array(Frame)) : String
      # A truncation marker is a note about frames NOT shown, so it is not one of them — and
      # the count saying `500` while the list holds 501 rows is its own small lie.
      shown = frames.count { |f| f.kind != TRUNCATION_KIND }
      labels = protocols(frames).map { |p| label(p) }
      names = frames.compact_map(&.name).uniq!
      s = "#{Gori.plural(shown, "frame")}#{shown == frames.size ? "" : " (cap reached)"} · #{labels.join(" + ")}"
      names.empty? ? s : "#{s} · #{names.first(4).join(", ")}#{names.size > 4 ? ", …" : ""}"
    end
  end
end
