require "../../utf8"
require "./rule"
require "./secrets"

module Gori
  module Probe
    module Passive
      # WebSocket payload secrets (category "infoleak"). Scans captured post-101 messages (both
      # directions) with the same high-confidence credential shapes as BodyLeaks — evidence is the
      # TYPE label only, never the matched value.
      #
      # BINARY frames are scanned too, which reverses an earlier decision (a spec asserted "binary
      # frames are ignored" without recording why). protobuf / msgpack / CBOR over WebSocket is the
      # mainstream encoding for realtime APIs, and a token rides in such a frame as an ordinary
      # ASCII string field — so ignoring them was a straight false negative on the very transport
      # this rule exists for. No deframing is needed and none is done: every shape in
      # `Secrets.patterns` is a literal ASCII vendor prefix plus a fixed-charset tail, which
      # survives the projection below intact.
      class WsPayloads < Rule
        def info : RuleInfo
          RuleInfo.new("ws_payloads", "WebSocket payload secrets",
            "Scans WebSocket text and binary frames for exposed secrets.",
            Category::INFOLEAK)
        end

        MSG_CAP = 64 * 1024 # per-message ceiling (mirrors Context::BODY_CAP)

        def check(ctx : Context, acc : Array(Detection)) : Nil
          return if ctx.ws_messages.empty?
          seen = Set(String).new # distinct type labels per flow (avoid ×N from echo/repeater)
          ctx.ws_messages.each do |msg|
            # Control frames (ping/pong/close) carry no application payload, and a `notice?` row is
            # gori's own "[gori] …" advisory — scanning either would be scanning ourselves. So is an
            # `injected?` frame (#1630): the operator's own bytes, and the JWT or key they typed is
            # not the target disclosing it. Every other opcode, text or binary, is application data.
            next if msg.control? || msg.notice? || msg.injected?
            text = payload_text(msg.payload, msg.text?)
            next if text.nil? || text.empty?
            sieve = TextSieve.read(text)
            Secrets.patterns.each do |(pat, label, gate, needs)|
              next if seen.includes?(label)
              next unless sieve.admits?(needs) && (Secrets.leaked?(pat, gate, text) || Secrets.leaked_after_escape?(pat, gate, text))
              seen << label
              acc << Detection.new("secret_in_ws", Category::INFOLEAK, ctx.host, ctx.url,
                "Credential/secret disclosed in WebSocket message", Store::Severity::High,
                label, ctx.fid)
            end
            # Reported apart from the High shapes above: a socket carrying the session token it
            # was authenticated with, or a key issued to be public, is the normal design, not a
            # leak (see Secrets.jwt and Secrets.google_api_key).
            note(ctx, acc, seen, text, Secrets.google_api_key, "google_api_key_in_ws",
              "Google API key in a WebSocket message", Store::Severity::Low)
            note(ctx, acc, seen, text, Secrets.jwt, "jwt_in_ws",
              "JSON Web Token in a WebSocket message", Store::Severity::Info)
          end
        end

        # One shape under its own code, once per flow, never quoting the value.
        private def note(ctx : Context, acc : Array(Detection), seen : Set(String), text : String,
                         shape : {Regex, String}, code : String, title : String, severity : Store::Severity) : Nil
          pattern, label = shape
          return if seen.includes?(label) || !pattern.matches?(text)
          seen << label
          acc << Detection.new(code, Category::INFOLEAK, ctx.host, ctx.url, title, severity, nil, ctx.fid)
        end

        # Scannable text for one frame, capped at MSG_CAP.
        #
        # A TEXT frame is declared UTF-8, so a scrub is the right repair and keeps the payload
        # readable — through `Utf8.text`, which asks `valid_encoding?` first and only scrubs a
        # frame that is really broken, so a chatty socket's valid frames skip the character walk.
        # A BINARY frame is not, and scrub is the wrong tool for it twice over: it EXPANDS each
        # invalid byte to a 3-byte U+FFFD, so a 64 KiB frame would allocate ~192 KiB per message
        # on the fiber the passive scan shares with the proxy, and it would do that for every
        # frame of a chatty socket.
        #
        # The projection below is size-preserving, always valid UTF-8, and LOSSLESS for the shapes
        # this rule matches: every pattern is pure ASCII, and mapping a non-ASCII byte to a space
        # creates a `\b` boundary — which is correct, because no credential token spans one. Same
        # shape as `CustomRule#safe_evidence`.
        private def payload_text(payload : Bytes, text_frame : Bool) : String?
          return nil if payload.empty?
          bytes = payload[0, {payload.size, MSG_CAP}.min]
          return Utf8.text(bytes) if text_frame
          # Mapped over a byte slice rather than char-by-char into a String::Builder: the result is
          # ASCII by construction, so `String.new` on it is valid UTF-8 without a second pass, and
          # this skips one virtual IO dispatch per byte (a 64 KiB frame is 65_536 of them).
          projected = Bytes.new(bytes.size) do |i|
            b = bytes[i]
            0x20_u8 <= b <= 0x7e_u8 ? b : 0x20_u8
          end
          String.new(projected)
        end
      end
    end
  end
end
