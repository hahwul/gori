require "uri"
require "../ascii_bytes"
require "../env"
require "../session_slot"
require "../store"
require "../url"
require "../proxy/codec/content_decode"

module Gori
  module Repeater
    # Reconstructs a replayable request from a captured flow — the headless
    # counterpart of the TUI's RepeaterView#load. Unlike the editor (which splits the
    # request into text lines and re-encodes them), this keeps request_head +
    # request_body BYTE-EXACT, rewriting ONLY an absolute-form request line
    # ("GET http://h/p HTTP/1.1" → "GET /p HTTP/1.1") so the bytes can go straight
    # to the origin server. Byte-exactness matters for binary bodies, which a text
    # round-trip would corrupt.
    #
    # The result feeds Repeater::Engine.send / Repeater::H2Engine.send, which take
    # `request, scheme:, host:, port:, verify_upstream:`.
    module FlowRequest
      # `rewrote_request_line` records that `origin_form_bytes` turned an absolute-form
      # request line into origin-form. A surface that reports the send must SAY so: for a
      # proxy capture the absolute form is a proxy artifact and the rewrite is invisible
      # housekeeping, but for a flow gori recorded from a DIRECT send it is the payload
      # (routing / cache-poisoning / SSRF probes are written that way), and a replay that
      # advertises itself as byte-exact must not change the line and stay quiet about it.
      record Built, target : String, bytes : Bytes, http2 : Bool, sni : String?,
        rewrote_request_line : Bool = false, http3 : Bool = false

      # A stored head that opens with an HTTP/2 PSEUDO-HEADER cannot be replayed over h1: the
      # h1 `Engine` puts the head on the wire verbatim, so `:method: POST` becomes the start
      # line, every later header is off by one, and an origin that answers anything at all
      # makes gori report a status for a request it never sent. The producer is an h2 FIELD
      # dump recorded as if it were HTTP/1.1 head text. Refusing here is the BACKSTOP; the
      # recording side is where the dump must stop being written.
      class PseudoHeaderHead < Gori::Error
      end

      def self.build(detail : Store::FlowDetail, *, rewrite_absolute_form : Bool = true) : Built
        row = detail.row
        head = detail.request_head
        body = detail.request_body
        refuse_pseudo_header_head(head)
        head = drop_capture_markers(head) if detail.http_version.in?("HTTP/2", "HTTP/3")
        # The captured body is capped at CAPTURE_MAX. If it was truncated, a faithful
        # h1 repeater would BLOCK the origin waiting for bytes that no longer exist (a
        # Content-Length over-promising, or a chunked stream cut before its 0-chunk). Byte-
        # exactness is already lost at the cap, so re-frame the head to a fixed Content-Length
        # over the bytes we actually send, so the repeater terminates instead of hanging.
        head = resync_truncated_head(head, body.try(&.size) || 0) if detail.request_body_truncated?
        bytes, rewrote = rewrite_absolute_form ? origin_form_bytes(head, body) : {combine(head, body), false}
        Built.new(
          target: build_target(row.scheme, row.host, row.port),
          bytes: bytes,
          http2: detail.http_version == "HTTP/2",
          sni: literal_sni(detail),
          rewrote_request_line: rewrote,
          # A flow captured over HTTP/3 replays over HTTP/3: the transport is part of what
          # was observed, and an origin may answer h2 and h3 differently.
          http3: detail.http_version == "HTTP/3",
        )
      end

      # gori's capture-only annotation lines on a synthesized h2 head (`HeadCodec.synth_request`):
      # no client sent them, and a replay put them on the wire as ordinary fields. NOT the
      # `X-Gori-Protocol` marker — `H2Engine.parse_request` folds that back into `:protocol`, which
      # is what lets a captured RFC 8441 WebSocket be re-opened.
      SEED_DROPPED_MARKERS = Export::Curl::MARKER_HEADERS - [Proxy::H2::HeadCodec::PROTOCOL_MARKER.downcase]

      private def self.drop_capture_markers(head : Bytes) : Bytes
        lines = String.new(head).split("\r\n")
        kept = lines.reject do |line|
          name, sep, _ = line.partition(':')
          !sep.empty? && SEED_DROPPED_MARKERS.includes?(name.downcase)
        end
        kept.size == lines.size ? head : kept.join("\r\n").to_slice
      end

      # Would `build` refuse this head? The predicate behind `refuse_pseudo_header_head`, public
      # so a caller that screens flows before replaying them (`CacheDeception.skip_reason`) asks
      # the same question instead of re-deriving it.
      def self.pseudo_header_head?(head : Bytes) : Bool
        head.size > 0 && head[0] == 0x3A_u8 # ':'
      end

      # Refuse a head that OPENS WITH AN HTTP/2 PSEUDO-HEADER, and nothing else.
      #
      # As narrow as it can be and still catch the field dump, because P7 ("malformed input
      # IS the payload") owns everything else here: an empty head, a head that is not HTTP at
      # all, a two-token HTTP/0.9 line, a doubled space, a raw space inside the target, a
      # NUL — every one of those is somebody's test case and is replayed byte-for-byte (see
      # spec/cli/run/replay_reconstruct_spec.cr). A leading ':' is different in kind: the
      # METHOD is an RFC 9110 §5.6.2 token and ':' is not a tchar, so no request line can
      # begin with one, and the only thing that produces this shape is gori's own h2 field
      # dump. Shipping it is not "sending the operator's bytes" — it is sending a message
      # whose first header gori turned into a start line, and then reporting the status.
      private def self.refuse_pseudo_header_head(head : Bytes) : Nil
        return unless pseudo_header_head?(head)
        nl = head.index(0x0A_u8)
        line = String.new(nl ? head[0, nl] : head).rstrip('\r')
        raise PseudoHeaderHead.new(
          "the stored request head starts with an HTTP/2 pseudo-header, not a request line " \
          "(first line: #{line[0, 60].inspect}). It is an h2 field list recorded as HTTP/1.1 head " \
          "text; sending it would put that field on the wire AS the start line and leave every " \
          "later header off by one. Re-send it field-natively (`gori run repeater h2 --fields`).")
      end

      # The head an EXPORT of `detail` writes: self-framed over the stored bytes when the
      # captured body was capped (the same rule a replay uses), else the head as captured. A
      # copied command that kept the original, larger Content-Length waited on bytes that were
      # never stored.
      #
      # For the DERIVED exports only (cURL and the code clients): a "Raw request" copy is the
      # captured bytes, CL.TE pair and all.
      def self.export_head(head : Bytes, body : Bytes?, truncated : Bool) : Bytes
        truncated ? resync_truncated_head(head, body.try(&.size) || 0) : head
      end

      def self.export_head(detail : Store::FlowDetail) : Bytes
        export_head(detail.request_head, detail.request_body, detail.request_body_truncated?)
      end

      # Make a TRUNCATED request self-framed so the repeater can't hang. Used ONLY when the
      # captured body was capped. Rewrites an existing Content-Length to the stored byte
      # count, OR replaces a Transfer-Encoding (chunked — whose stored wire-form bytes were
      # cut mid-stream) with a Content-Length over those bytes so the origin reads a complete
      # body. Case-insensitive header-name match; preserves each line's CRLF/LF terminator.
      private def self.resync_truncated_head(head : Bytes, length : Int32) : Bytes
        cl_written = false
        String.build do |io|
          String.new(head).each_line(chomp: false) do |line|
            lname = line.lstrip
            eol = line.ends_with?("\r\n") ? "\r\n" : (line.ends_with?('\n') ? "\n" : "")
            if Proxy::Codec::Http1.header_line_named?(lname, "content-length") ||
               Proxy::Codec::Http1.header_line_named?(lname, "transfer-encoding")
              # A truncated body is re-framed with ONE Content-Length. If the capture had
              # BOTH CL and TE (a CL.TE/TE.CL smuggling probe), collapse them into a single
              # Content-Length instead of emitting a duplicate — RFC 7230 forbids TE+CL.
              if cl_written
                next # drop the second framing header
              else
                io << "Content-Length: " << length << eol
                cl_written = true
              end
            else
              io << line
            end
          end
        end.to_slice
      end

      # Keep Content-Length matching the actual body length of a wire-form request: rewrite
      # an EXISTING header (e.g. after env-var expansion changes body bytes — a `$KEY` in the
      # body means `build` framed the CL over the pre-expansion body, so re-sync it or the
      # origin over/under-reads), and — when `add_if_missing` (the repeater's own default-on
      # auto-CL toggle, as opposed to the captured-flow-replay caller below) — ADD one when a
      # non-empty body has none at all: an operator editing a repeater's raw request text and
      # leaving out Content-Length entirely otherwise sends a framing-ambiguous request that
      # most origins read as a zero-length body, silently, with gori's own recorded evidence
      # still showing the edited body text. A bodyless request (GETs stay clean) never gets a
      # header added. Shared by the TUI Repeater editor and the headless CLI/MCP
      # repeater-send paths so they can't disagree.
      #
      # A head carrying `Transfer-Encoding` is left ALONE, Content-Length or not (added or
      # existing). RFC 7230 §3.3.3 forbids sending both, so a message with both is a CL.TE /
      # TE.CL smuggling probe — the two headers disagreeing IS the test — and "correcting"
      # the CL over the chunked wire form turns it into a different probe with no notice.
      # This is the rule `build_single_flow_request` already applies on the sibling
      # flow-replay path (`!explicit_cl && !has_te && body_override`); it was missing here,
      # so `repeater create` + `send` under the default auto-CL rewrote exactly the requests
      # it exists to replay.
      def self.resync_content_length(bytes : Bytes, add_if_missing : Bool = true) : Bytes
        lines, _, sep = synced_head(bytes, add_if_missing) || return bytes
        io = IO::Memory.new(bytes.size + 32)
        lines.join(io, "\r\n")
        io.write(bytes[sep..])
        io.to_slice
      end

      # The `Content-Length` line `resync_content_length` would write, or nil when it leaves the
      # message as it is. For an editor that mirrors the header on every keystroke: it reads the
      # head and counts the body, and copies neither.
      def self.synced_length_line(bytes : Bytes) : String?
        lines, at, _ = synced_head(bytes, true) || return nil
        lines[at]
      end

      # The head's lines with their `Content-Length` corrected, the index of that line, and the
      # offset the blank line starts at. nil when the message is to be left alone, which includes
      # a length that is already right.
      private def self.synced_head(bytes : Bytes, add_if_missing : Bool) : {Array(String), Int32, Int32}?
        sep = crlf_head_end(bytes) || return nil
        body_size = bytes.size - sep - 4
        lines = String.new(bytes[0, sep]).split("\r\n")
        return nil if lines.any? { |l| Proxy::Codec::Http1.header_line_named?(l, "transfer-encoding") }
        cl_at = [] of Int32
        lines.each_with_index { |l, i| cl_at << i if Proxy::Codec::Http1.header_line_named?(l, "content-length") }
        if idx = cl_at.first?
          # TWO of them is a CL.CL desync probe: the disagreement IS the test, exactly as it
          # is for the CL+TE pair guarded above. Rewriting only the first (the sole one this
          # rewrite can reach) turns `5`/`7` into `2`/`7` — the operator's probe replaced by a
          # different one, silently. Refuse the whole message instead.
          return nil if cl_at.size > 1
          # …and one of them only when it is REWRITABLE: a `Content-Length: 0abc`, a `+5`, an
          # empty one, a mid-edit line with the next header glued to its tail, or a line whose
          # field name is indented (an obs-fold continuation, itself a smuggling primitive —
          # and rewriting REPLACES the whole line, so it would come back unindented as a
          # second real header). Every one of those is a deliberately malformed length, which
          # is one of the things this tool exists to send, so auto-CL "correcting" it turns the
          # operator's probe into an ordinary request.
          #
          # The TUI editor has long refused to rewrite these (`RepeaterView#plain_numeric_header?`,
          # whose own comment states the rule as "the test on screen must be the test on the
          # wire") — but the WIRE did not, so the two disagreed about one request: the pane went
          # on showing `Content-Length: 0abc` while the socket got `Content-Length: 2`. Measured
          # through `gori run repeater create` + `repeater send` against a raw-socket origin.
          # One predicate now, read by both.
          return nil unless Proxy::Codec::Http1.rewritable_length_header?(lines[idx])
          line = "Content-Length: #{body_size}"
          return nil if lines[idx] == line
          lines[idx] = line
        elsif add_if_missing && body_size > 0
          # ADD only into a head this function actually parsed. `split("\r\n")` collapses a
          # bare-LF-terminated line into the one before it, and both consequences are the exact
          # corruption this function exists to avoid:
          #   * a `Transfer-Encoding` hiding inside such a merged line is invisible to the guard
          #     above, so a pure TE probe would come back framed BOTH ways — a CL.TE desync test
          #     the operator never wrote, with the length counting the chunked wire bytes;
          #   * when the head is LF-framed, `\r\n\r\n` can first occur inside the BODY, so `head`
          #     runs past the real terminator and the new header lands INSIDE a smuggled request.
          # A leftover `\n` in any line means exactly that, so leave the bytes as written (P7).
          # Rewriting an EXISTING Content-Length keeps its pre-existing behaviour: this guard is
          # only about ADDING framing to bytes we could not parse.
          return nil if lines.any?(&.includes?('\n'))
          # …and only into a head that HAS a start line. Leading blank lines (RFC 9112 §2.2:
          # a recipient ignores them) put the separator at offset 0, so the real request reads
          # as "body" and a Content-Length over it would turn it into one.
          return nil if lines.all?(&.empty?)
          idx = lines.size
          lines << "Content-Length: #{body_size}"
        else
          return nil
        end
        {lines, idx, sep}
      end

      private def self.crlf_head_end(bytes : Bytes) : Int32?
        AsciiBytes.index(bytes, "\r\n\r\n".to_slice)
      end

      # The CAPTURED-FLOW replay policy, as opposed to the repeater's auto-CL toggle above.
      #
      # A stored Content-Length is evidence: `Content-Length: 99` over a 2-byte body, a
      # `content-length:2` spelled without OWS, a `Content-Length:  0004  ` — each is a
      # request-smuggling / CL-desync probe someone captured *because* it is wrong, and
      # recomputing it means the operator reads a verdict about a request gori never sent.
      # So replay leaves the line alone.
      #
      # The one exception is the reason `resync_content_length` exists on this path at all:
      # a `$KEY` in the body. `build` framed the stored CL over the PRE-expansion bytes, so
      # after expansion the header under-counts a body the operator did not author, and the
      # origin over/under-reads. Detect that by the BODY LENGTH changing — an expansion that
      # only touched the head must not be allowed to overwrite a deliberately-wrong CL.
      #
      # `add_if_missing: false` — a captured flow with NO Content-Length at all (relying on
      # close-delimited framing, or itself a smuggling probe) is evidence same as a wrong one;
      # this path only ever RESYNCS an existing header, it does not invent framing the
      # operator's capture never had.
      def self.resync_content_length_if_body_changed(before : Bytes, after : Bytes) : Bytes
        b = body_bytesize(before)
        a = body_bytesize(after)
        return after if b.nil? || a.nil? || b == a
        resync_content_length(after, add_if_missing: false)
      end

      # Body length of a wire-form request, or nil when there is no CRLFCRLF terminator.
      # Splits exactly the way `resync_content_length` does so the two cannot disagree.
      private def self.body_bytesize(bytes : Bytes) : Int32?
        crlf_head_end(bytes).try { |sep| bytes.size - sep - 4 }
      end

      # Is the STORED request body shorter than the framing its own head declares?
      #
      # The request-side fact behind the "captured incomplete" replay warning. It has to be
      # computed from the head and the body, not read off `FlowRow#state`: that column is the
      # whole flow's, and a RESPONSE-side failure (an origin that truncated its body, a
      # conflicting-Content-Length answer) sets it too — which is exactly the population an
      # operator replays, so keying the warning on it fired on nearly every replay and
      # prescribed `-b/--body` on bodyless GETs that have no Content-Length at all.
      #
      # True when a declared `Content-Length` exceeds the stored bytes, or when a `chunked`
      # body never reached its terminating 0-chunk. False for everything else, INCLUDING a
      # body LONGER than its Content-Length: over-long is a legal-and-deliberate desync probe
      # (the extra bytes are the smuggled prefix), not a truncated capture, and the origin
      # will not block on it.
      def self.request_short_of_framing?(head : Bytes, body : Bytes?) : Bool
        size = body.try(&.size) || 0
        te = nil.as(String?)
        cl = nil.as(String?)
        String.new(head).each_line do |raw|
          line = raw.chomp
          break if line.empty? # the blank line ends the head
          idx = line.index(':') || next
          name = line[0...idx].strip.downcase
          te = line[(idx + 1)..].strip if name == "transfer-encoding"
          cl = line[(idx + 1)..].strip if name == "content-length" && cl.nil?
        end
        # TE wins over CL when both are present, matching how a chunked message is framed
        # on the wire (and how `resync_truncated_head` collapses the pair).
        if t = te
          return false unless t.split(',').map(&.strip.downcase).reject(&.empty?).last? == "chunked"
          return false if size == 0 # no stored body at all is not a CUT chunked stream
          return !Proxy::Codec::ContentDecode.chunked_complete?(body || Bytes.empty)
        end
        declared = cl.try(&.strip.to_i?) || return false
        declared > size
      end

      # The default port for a scheme, **ws/wss included**.
      #
      # Deliberately NOT `Discover::Url.default_port?`, which knows only http/https: it answers
      # false for wss/443 and so would hang a redundant `:443` on every secure-WebSocket
      # authority. The crawler never speaks ws; the repeater does. Keep the two apart rather
      # than "unifying" them into that bug.
      def self.default_port(scheme : String) : Int32
        (scheme == "https" || scheme == "wss") ? 443 : 80
      end

      def self.default_port?(scheme : String, port : Int32) : Bool
        port == default_port(scheme)
      end

      # The authority — `host[:port]`, IPv6 literal bracketed, port omitted when it is the
      # scheme default. This is BOTH the `Host:` header value (RFC 7230 §5.4) and the part
      # `build_target` hangs off `scheme://`, so both derive from here and cannot drift.
      #
      # An IPv6 literal (contains ':') must be bracketed, else the `:port` suffix and
      # `URI.parse` in `parse_target` split it wrong (host → ""). `parse_target` returns a
      # BRACKET-FREE host (what TCPSocket wants to dial), so this is where they come back.
      def self.authority(scheme : String, host : String, port : Int32) : String
        h = host.includes?(':') && !host.starts_with?('[') ? "[#{host}]" : host
        default_port?(scheme, port) ? h : "#{h}:#{port}"
      end

      # "scheme://host[:port]", omitting the port when it's the scheme default —
      # matches RepeaterView#build_target so the parsed {scheme,host,port} round-trips.
      #
      # `host` is a RESOLVED one, a capture's or a plan's, and the target it lands in expands the
      # operator's tokens: token text in it is spelled so it stays data (`Env.literal_url`). To
      # rebuild a target the operator typed, take its host from `spelled_host`.
      def self.build_target(scheme : String, host : String, port : Int32) : String
        "#{scheme}://#{authority(scheme, Env.literal_url(host), port)}"
      end

      # The host of a target string as the string SPELLS it, brackets included. `parse_target`
      # percent-decodes, so a target rebuilt from its host turns the `%24ENV.X` of a captured host
      # back into a token, and one rebuilt through `build_target` freezes the operator's own.
      def self.spelled_host(target : String) : String
        raw = target.strip
        raw = "http://#{raw}" unless raw.includes?("://")
        return "" unless span = Url.authority_span(raw)
        raw.byte_slice(span.host_start, span.host_end - span.host_start)
      end

      # A dial tuple's refusal, neutral so each tool's `Plan.build` maps it onto its own
      # `PlanError::Reason`: `unresolved?` = `detail` lists the tokens that resolve to nothing
      # (`UnresolvedEnv`), else `detail` is the expanded URL no host parsed out of (`BadTarget`).
      class DialTargetError < Gori::Error
        getter detail : String
        getter? unresolved : Bool

        def initialize(message : String, @detail : String, @unresolved : Bool)
          super(message)
        end
      end

      # Refuse a DIAL value (a target, a host, an SNI) carrying a token that resolves to nothing.
      #
      # `deferred: nil` — a DIAL TUPLE cannot defer. Every other unresolved-name site skips a
      # DECLARED binding because a send seam re-scans the same value with `Env.expand_bindings`
      # later; a dial value is read ONCE, frozen into the plan, and never
      # looked at again — `Fuzz::Sender`/`Discover::Sender` build their ConnPool on it and the
      # Layer-1 `Outbound#check` verdict was already taken against it, so re-resolving per send
      # would move the dial target out from under a scope decision. Deferring bought nothing
      # anyway: a binding value is a token observed from a response, never a hostname, a port
      # or an SNI. Left deferred it shipped as the literal `$SESSION` — every send failing DNS,
      # and `Outbound.scope_url` asked about `https://$SESSION/a`, a URL no rule can match, so
      # the run was refused as out-of-scope, naming the wrong gate.
      #
      # `$` is not a legal byte in a hostname, so there is no operator test case to protect by
      # sending it literally — unlike a request, where an unset `$NAME` rides the wire as written.
      def self.refuse_unresolved_dial(raw : String) : Nil
        names = Env.unresolved(raw, deferred: nil)
        return if names.empty?
        detail = Env.token_list(names)
        raise DialTargetError.new("unresolved env #{detail}", detail, unresolved: true)
      end

      # The {scheme, host, port} a plan dials for target text `raw`: refused when a token in it
      # resolves to nothing (`refuse_unresolved_dial`) or when no host parses out of it.
      def self.dial_target(raw : String) : {String, String, Int32}
        refuse_unresolved_dial(raw)
        url = Env.expand(raw)
        scheme, host, port = parse_target(url)
        raise DialTargetError.new("could not parse a host from #{url.inspect}", url, unresolved: false) if host.empty?
        {scheme, host, port}
      end

      # A dial SNI override as a plan sends it: refused like a dial target when a token in it
      # resolves to nothing, else expanded, nil when blank. The Repeater plan always did this;
      # the Fuzz/Miner/Sequencer/Discover plans handed `$ENV.SNI` to the handshake as text.
      def self.dial_sni(raw : String?) : String?
        return nil unless raw
        refuse_unresolved_dial(raw)
        Env.expand(raw).presence
      end

      # The captured SNI when it is not just the host the target dials anyway: the one case that
      # matters (SNI != Host: vhost routing, fronting). As captured, for a sender built on it
      # directly; a field the operator's tokens resolve in takes `seed_sni`.
      def self.captured_sni(detail : Store::FlowDetail) : String?
        sni = detail.sni.presence
        sni unless sni.nil? || sni.compare(detail.row.host, case_insensitive: true) == 0
      end

      # `captured_sni` as a SAVED session's override: nil when it repeats the host, so a seed does
      # not pin an SNI the operator would then have to clear before retargeting the tab.
      def self.seed_sni(detail : Store::FlowDetail) : String?
        captured_sni(detail).try { |sni| escape_sni(sni) }
      end

      # The SNI a replay of the flow presents. One with token text goes the way `seed_sni` does.
      private def self.literal_sni(detail : Store::FlowDetail) : String?
        sni = detail.sni
        sni && Env.may_contain_tokens?(sni) ? seed_sni(detail) : sni
      end

      # A captured or already resolved SNI, written for a field the operator's tokens resolve in.
      #
      # Only the names a dial value expands are escaped: a `$BIND` or `$GEN` in it is refused.
      # Under the bare grammar no dial pass takes the escape back out, so such an SNI presents
      # both sigils, and never a value.
      def self.escape_sni(sni : String) : String
        names = Env.token_refs(sni).select(&.ns.env?).map { |ref| Env.literal_key(ref.name, ref.ns) }
        Env.escape_names(sni, names.to_set)
      end

      # {scheme, host, port} parsed back out of a target string (the inverse of
      # build_target; also used when the CLI accepts a hand-supplied --target).
      def self.parse_target(target : String) : {String, String, Int32}
        raw = target.strip
        raw = "http://#{raw}" unless raw.includes?("://")
        uri = URI.parse(raw)
        scheme = uri.scheme || "http"
        host = strip_ipv6_brackets(uri.host || "")
        port = uri.port || default_port(scheme)
        {scheme, host, port}
      rescue
        {"http", "", 0}
      end

      # URI.parse keeps the [] around an IPv6 literal host; strip them so the bare address
      # is what we dial/round-trip (TCPSocket wants "::1", not "[::1]").
      private def self.strip_ipv6_brackets(host : String) : String
        host.starts_with?('[') && host.ends_with?(']') ? host[1..-2] : host
      end

      # Rewrite the request-line to origin-form when it's absolute-form, keeping the
      # rest of the head + the body byte-exact; otherwise return head+body verbatim.
      # Returns {bytes, whether the request line was rewritten} — the caller REPORTS the
      # rewrite, because an absolute-form line is a proxy artifact on one flow and the
      # payload on the next and only the operator can tell those apart (see `Built`).
      def self.origin_form_bytes(head : Bytes, body : Bytes?) : {Bytes, Bool}
        nl = head.index(0x0A_u8)
        if nl
          first = String.new(head[0, nl]).rstrip('\r')
          if rewritten = rewrite_request_line(first)
            # Preserve the original request-line terminator (CRLF vs bare LF) so a
            # rewrite never introduces a mixed ending the rest of the head doesn't use.
            eol = (nl > 0 && head[nl - 1] == 0x0D_u8) ? "\r\n" : "\n"
            io = IO::Memory.new(head.size + (body.try(&.size) || 0))
            io << rewritten << eol
            rest_at = nl + 1
            io.write(head[rest_at, head.size - rest_at]) # remaining head bytes, exact
            io.write(body) if body && !body.empty?
            return {io.to_slice, true}
          end
        end
        {combine(head, body), false}
      end

      # `wire` with its request-target replaced by `target` — the per-send path/query override
      # (`gori run repeater send --path`, `gori run repeater <flow-id> --path`, #1116) — or nil
      # when the request line has no method to anchor on.
      #
      # The line and its tokens are found EXACTLY as the scope gate finds them
      # (`Codec::Http1.request_target_line`): the first line that is not blank by `String#strip`,
      # split on `Char#whitespace?` — Unicode-aware, so a `\v` or a U+00A0 separates tokens here
      # as it does there. An ASCII-only scan would edit a different span from the one the gate
      # then judges, and on this path a divergence is a scope bypass rather than a cosmetic
      # difference (the gate's own comment says the same).
      #
      # Token 1 is the method. The version is the LAST token when it starts with `HTTP/` (any
      # case — `http/1.1` is a probe, not a missing version); the target is everything between
      # them, so a target carrying a raw space (`GET /a b HTTP/1.1`, a fuzzer or smuggling
      # shape) is replaced WHOLE. With no version token (an HTTP/0.9-shaped line) the target
      # runs to the last token; with a version but no target (`GET  HTTP/1.1`) the new target is
      # inserted in front of the version. Everything outside the replaced span is kept
      # byte-exact: the whitespace between tokens, trailing whitespace, the line's terminator,
      # every header and the body.
      #
      # `target` goes in verbatim — it is the operator's bytes (P7) — and it is not expanded
      # here: a session send expands the whole draft afterwards (`Plan`), and a flow replay
      # expands the operator's overrides at its own merge seam.
      def self.replace_request_target(wire : Bytes, target : String) : Bytes?
        at, line = first_request_line(wire) || return nil
        splice_request_target(wire, at, line, target)
      end

      CACHE_BUST_PARAM = "__gori_cache_bust"

      # A fresh `name=value` pair no cache has seen, so a send carrying it is the first request
      # for its cache key (the cache deception control, every cache poisoning send).
      def self.cache_buster : String
        "#{CACHE_BUST_PARAM}=#{Random::Secure.hex(8)}"
      end

      # The replay's request-target with `pairs` appended to its query, in order, or nil when the
      # request has no replaceable request-target. A raw fragment-like suffix stays after the
      # query, so the appended pairs land where an origin reads them. `drop` names a param whose
      # captured pairs leave the query first, so an appended pair of that name is the only one.
      # nil too for an asterisk-form target (`OPTIONS *`), which has no query to extend.
      def self.target_with_query(detail : Store::FlowDetail, pairs : Array(String),
                                 *, drop : String? = nil) : String?
        bytes = build(detail).bytes
        target = Proxy::Codec::Http1.request_target_line(bytes)
        return nil if target == "*"
        fragment_at = target.to_slice.index(0x23_u8)
        prefix = fragment_at ? target.byte_slice(0, fragment_at) : target
        prefix = without_param(prefix, drop) if drop
        fragment = fragment_at ? target.byte_slice(fragment_at, target.bytesize - fragment_at) : ""
        separator = if prefix.includes?('?')
                      prefix.ends_with?("?") || prefix.ends_with?("&") ? "" : "&"
                    else
                      "?"
                    end
        query = "#{prefix}#{separator}#{pairs.join('&')}#{fragment}"
        replace_request_target(bytes, query) ? query : nil
      end

      private def self.without_param(target : String, name : String) : String
        path, sep, query = target.partition('?')
        return target if sep.empty?
        kept = query.split('&').reject { |pair| pair.partition('=')[0] == name }
        kept.empty? ? path : "#{path}?#{kept.join('&')}"
      end

      # {byte offset, text} of the request line: the first line that is not blank by
      # `String#strip`, as the scope gate finds it (see `replace_request_target`). One home, so
      # the method and the target splice can never disagree about which line they edit.
      private def self.first_request_line(wire : Bytes) : {Int32, String}?
        pos = 0
        while pos < wire.size
          nl = wire.index(0x0A_u8, pos)
          stop = nl || wire.size
          line = String.new(wire[pos, stop - pos])
          return {pos, line} unless line.strip.empty?
          return nil unless nl
          pos = nl + 1
        end
        nil
      end

      # `wire` with its METHOD (the request line's first token) replaced by `method` — `gori run
      # repeater <flow-id> -X` (#1384) — or nil when there is no request line. Found exactly as
      # `replace_request_target` finds the line and its tokens, for the reason given there; the
      # target, the version, every byte of whitespace between them, the headers and the body
      # stay byte-exact. `method` goes in verbatim (P7).
      def self.replace_method(wire : Bytes, method : String) : Bytes?
        at, line = first_request_line(wire) || return nil
        span = token_spans(line).first? || return nil
        io = IO::Memory.new(wire.size + method.bytesize)
        io.write(wire[0, at + span[0]])
        io << method
        io.write(wire[(at + span[1])..])
        io.to_slice
      end

      # The headers that make an answer depend on what the sender already holds (RFC 9110 §13).
      CONDITIONAL_HEADERS = ["If-None-Match", "If-Modified-Since", "If-Match", "If-Unmodified-Since", "If-Range"]

      # `wire` without its conditional headers, for a tool that compares answers: a browser's capture
      # asks whether its copy is still good, and `304 Not Modified` has nothing to compare. `wire`
      # itself for a method that writes, where they guard what is written.
      def self.unconditional(wire : Bytes) : Bytes
        return wire unless method_and_target(wire).try(&.first.upcase).in?("GET", "HEAD")
        SessionSlot.overlay_wire(wire, SessionSlot.new("unconditional", remove_headers: CONDITIONAL_HEADERS))
      end

      # {method, target} of the request line, read exactly as `replace_method` and
      # `replace_request_target` find them, or nil when there is no line or it names no target.
      # For a caller that rewrites the line from what it holds (`Transform.change_method`).
      def self.method_and_target(wire : Bytes) : {String, String}?
        _, line = first_request_line(wire) || return nil
        spans = token_spans(line)
        from, to, _ = target_span(line, spans) || return nil
        return nil if from == to
        {line.byte_slice(spans[0][0], spans[0][1] - spans[0][0]), line.byte_slice(from, to - from)}
      end

      private def self.splice_request_target(wire : Bytes, at : Int32, line : String, target : String) : Bytes?
        spans = token_spans(line)
        from, to, before_version = target_span(line, spans) || return nil
        insert = before_version ? "#{target} " : target
        io = IO::Memory.new(wire.size + insert.bytesize)
        io.write(wire[0, at + from])
        io << insert
        io.write(wire[(at + to)..])
        io.to_slice
      end

      # {from, to, no target yet} byte offsets of the target in `line` (see `replace_request_target`
      # for the rule), or nil for a bare method. With a version but no target the span is empty,
      # in front of the version.
      private def self.target_span(line : String, spans : Array({Int32, Int32})) : {Int32, Int32, Bool}?
        return nil if spans.empty?
        version = spans.size >= 2 && line.byte_slice(spans.last[0], 5).compare("HTTP/", case_insensitive: true) == 0
        if version && spans.size == 2
          {spans[1][0], spans[1][0], true}
        elsif version
          {spans[1][0], spans[-2][1], false}
        elsif spans.size >= 2
          {spans[1][0], spans[-1][1], false}
        end
      end

      # {start, end} byte offsets of each whitespace-separated token of `line`, by the same
      # predicate `String#split` uses. `Char::Reader` so an invalid byte (a U+FFFD to the
      # reader, never whitespace) still advances by the one byte it occupies.
      private def self.token_spans(line : String) : Array({Int32, Int32})
        spans = [] of {Int32, Int32}
        start = nil.as(Int32?)
        reader = Char::Reader.new(line)
        while reader.has_next?
          if reader.current_char.whitespace?
            if open_at = start
              spans << {open_at, reader.pos}
              start = nil
            end
          else
            start ||= reader.pos
          end
          reader.next_char
        end
        start.try { |s| spans << {s, line.bytesize} }
        spans
      end

      # Rewrite a request line's HTTP-version token to match the transport when the user
      # flips the h1↔h2 toggle. The h1 `Engine` sends the request line VERBATIM, so a flow
      # captured over h2 (stored with a "…​ HTTP/2" line, see H2::HeadCodec.synth_request)
      # would otherwise reach an h1 origin as a malformed "GET / HTTP/2"; `H2Engine` ignores
      # the token, but we still normalize it so the editor display agrees with the wire.
      # The version is the LAST space-delimited token (a raw space inside the target is
      # tolerated, as elsewhere). Returns the rewritten line, or nil when nothing needs to
      # change (already correct, or not a recognizable "… HTTP/x" request line).
      def self.retarget_version_line(line : String, http2 : Bool, http3 : Bool = false) : String?
        sp = line.rindex(' ')
        return nil unless sp
        version = line[(sp + 1)..]
        return nil unless version.starts_with?("HTTP/")
        want = http3 ? "HTTP/3" : (http2 ? "HTTP/2" : "HTTP/1.1")
        return nil if version == want
        "#{line[0, sp]} #{want}"
      end

      # HTTP versions an HTTP/1.x connection cannot carry. A request line pasted from
      # another tool's HTTP/2 view ("GET /p HTTP/2" — Burp renders h2 requests that way)
      # is put on the wire VERBATIM by the h1 `Engine`, and an origin handed a version
      # token it doesn't speak answers 400.
      UNSENDABLE_OVER_H1 = {"HTTP/2", "HTTP/2.0", "HTTP/3", "HTTP/3.0"}

      # The request line rewritten to HTTP/1.1 when it declares a version h1 can't carry,
      # else nil (nothing to do). Version = the LAST space-delimited token, as in
      # `retarget_version_line`.
      #
      # Deliberately NARROWER than `retarget_version_line`: that one normalizes ANY
      # mismatch because it backs the explicit ^V toggle, while this runs unasked on every
      # send, so it must leave a version the operator meant alone. "HTTP/1.0" is a
      # legitimate thing to hand-type at an origin (and "HTTP/9.9" a legitimate thing to
      # probe with); "HTTP/2" down an h1 socket is never anything but a mistake.
      def self.downgrade_version_line(line : String) : String?
        sp = line.rindex(' ')
        return nil unless sp
        return nil unless UNSENDABLE_OVER_H1.includes?(line[(sp + 1)..])
        "#{line[0, sp]} HTTP/1.1"
      end

      # `downgrade_version_line` over a whole WIRE request, so `Plan.build` can apply it on the
      # one path every surface shares instead of only the TUI doing it. Operates on the first
      # CRLF-terminated line and returns the input UNCHANGED (same object) when there is
      # nothing to correct, so a request whose version the operator meant is byte-untouched.
      def self.downgrade_request_line(wire : Bytes) : Bytes
        text = String.new(wire)
        eol = text.index("\r\n") || return wire
        fixed = downgrade_version_line(text[0, eol]) || return wire
        "#{fixed}#{text[eol..]}".to_slice
      end

      # Normalize bare LFs in a MULTIPART body to CRLF. Multipart parts are delimited by
      # CRLF + boundary (RFC 2046 §5.1.1), so a body carrying bare LFs is unparseable and
      # the origin answers 400 — usually with no hint as to why, because auto-Content-Length
      # re-frames the shortened body so nothing hangs.
      #
      # EDITOR-DERIVED TEXT ONLY — never call this on captured or hand-supplied bytes.
      # `Env.expand_wire` normalizes the HEAD alone on purpose: a raw 0x0A in a body is a
      # BYTE (binary/compressed data), not a line ending, and rewriting it corrupts the
      # request. That reasoning still holds for every verbatim-bytes path (`Repeater::Plan`,
      # `Miner::Plan`, `Sequencer::Plan`, `FlowRequest.build`), which is why the fix lives
      # here as an opt-in step rather than inside `expand_wire`.
      #
      # It USED to be justified by "the CRs are already gone anyway": `TextArea#set_text`
      # stripped \r off every line, so a multipart body could not reach the wire with its
      # delimiters intact by any route. That premise is now FALSE — `set_text`/`wire_text`
      # round-trip each line's own terminator exactly (`text_area.cr`), so the step that used
      # to RESTORE missing delimiters would instead CORRUPT surviving ones: a captured upload
      # whose part data is LF-terminated file content came back three bytes longer, with
      # auto-Content-Length re-framing the body so nothing hung and nothing said a word.
      #
      # So it now runs only where its premise still holds — a body with NO CRLF in it at all,
      # which is what a freshly TYPED multipart looks like (every line's terminator is the
      # editor's default LF). A captured multipart always carries CRLF (RFC 2046 §5.1.1
      # delimits parts with it and the part headers are CRLF-terminated), so it is left
      # byte-exact. ^X hex mode remains the byte-exact escape hatch either way.
      #
      # Split at `Env.head_body_separator`, a BYTE offset: a `String#index` here is a CHAR index,
      # so one `é` in the head moved the cut a byte early and normalized the head's own `\r\n`.
      def self.normalize_multipart_body(bytes : Bytes) : Bytes
        sep, width = Env.head_body_separator(bytes) || return bytes
        body_at = sep + width
        return bytes if body_at >= bytes.size
        return bytes unless multipart_head?(String.new(bytes[0, sep]))
        body = bytes[body_at..]
        return bytes if crlf?(body) # already wire-form — these bytes are evidence, not a draft
        head = bytes[0, body_at]
        normalized = Env.normalize_crlf(body)
        io = IO::Memory.new(head.size + normalized.size)
        io.write(head)
        io.write(normalized)
        io.to_slice
      end

      # Does this span contain a CRLF? Byte-level: the body may be binary, and a Regex or a
      # char-indexed `String#index` cannot take it as a subject.
      private def self.crlf?(bytes : Bytes) : Bool
        i = 0
        while i < bytes.size - 1
          return true if bytes[i] == 0x0D_u8 && bytes[i + 1] == 0x0A_u8
          i += 1
        end
        false
      end

      # True when the head declares a `multipart/*` Content-Type. Case-insensitive on both
      # the header name and the media type, per RFC 9110 §5.1/§8.3.
      private def self.multipart_head?(head : String) : Bool
        head.split("\r\n").any? do |line|
          next false unless line.lstrip[0, 13]?.try(&.downcase) == "content-type:"
          line.split(':', 2)[1].lstrip.downcase.starts_with?("multipart/")
        end
      end

      # Returns the origin-form request line for an absolute-form one, else nil
      # (origin-form already, or not a well-formed 3-token request line).
      def self.rewrite_request_line(line : String) : String?
        parts = line.split(' ')
        return nil unless parts.size == 3
        return nil unless parts[1].starts_with?("http://") || parts[1].starts_with?("https://")
        "#{parts[0]} #{to_origin(parts[1])} #{parts[2]}"
      end

      private def self.to_origin(url : String) : String
        uri = URI.parse(url)
        path = uri.path
        path = "/" if path.empty?
        uri.query ? "#{path}?#{uri.query}" : path
      rescue
        url
      end

      private def self.combine(head : Bytes, body : Bytes?) : Bytes
        return head if body.nil? || body.empty?
        io = IO::Memory.new(head.size + body.size)
        io.write(head)
        io.write(body)
        io.to_slice
      end
    end
  end
end
