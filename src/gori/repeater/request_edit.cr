require "../env"
require "./flow_request"
require "./url_request"

module Gori::Repeater
  # The per-send edits of a STORED request: headers replaced, added or dropped, a new body, the
  # Host that follows a new target. `gori run repeater <flow-id> -H/-d/--rm-header/--target`,
  # `repeater send -H` and MCP `send_request{flow_id, headers, body, …}` all merge through here,
  # so the same edit of the same capture is the same request on every surface. The request line's
  # own edits (`--path`, `-X`) are `FlowRequest.replace_request_target` / `replace_method`.
  module RequestEdit
    # `head` ending in the blank line a body can follow. A head that already ends in one comes
    # back as it is.
    def self.terminated_head(head : Bytes) : Bytes
      return head if head.size >= 2 && head[-1] == 10 && (head[-2] == 10 || (head.size >= 3 && head[-2] == 13 && head[-3] == 10))
      HeadDraft.new(head).to_slice
    end

    # Build the request wire from a stored head + body and the caller's overrides (named below by
    # their CLI flags). PURE: no store, no network, no exit.
    #
    # Edits the head as RAW LINES so the request line and every header stay byte-exact except
    # where a flag overrides them. The old path rebuilt the request line from split
    # method/target/version tokens, which corrupted any line with a raw space in the target
    # (fuzzer/smuggling captures split into >3 tokens: the version was dropped and the path
    # truncated); it also re-emitted only parse_headers' output, silently dropping any colon-less
    # header line. Both are exactly the payloads this tool exists to replay faithfully, so we
    # never reconstruct them from parsed tokens.
    #
    # An explicit `-H "Content-Length: N"` is honored VERBATIM: a deliberately-wrong CL is the
    # whole point of CL-mismatch / request-smuggling testing, so neither the auto-resync nor the
    # post-expansion resync overwrites it (parity with `repeater create --no-auto-cl` + `send`,
    # the only other path that could do this before).
    #
    # `$KEY` EXPANSION HAPPENS HERE, on the operator's overrides ALONE. `Repeater::Plan`
    # used to run it over the whole merged wire, which meant a project var whose name
    # collided with a token in the CAPTURE (`$filter`, `$top`, `$where`, `$token`, `$user`
    # — ordinary names) rewrote the stored request and re-framed its Content-Length to
    # match, silently. The captured bytes are evidence and are now passed through untouched
    # (`PlanOptions#evidence?`), so the only place left that still knows which bytes the
    # operator typed is this merge — hence the expansion moved here with them. An
    # UNRESOLVED token in an override is refused before this runs
    # (`refuse_unresolved_overrides`), so nothing reaches `Env.expand` that it would leave
    # literal — except a DECLARED session binding, which `Env.expand` deliberately leaves
    # for `Env.expand_bindings` at the send seam. An `$ENV.X` with no value is refused by the
    # expansion itself (`UrlRequest.expand`, #1666), raised as the plan's `PlanError`.
    #
    # Returns the wire plus whether an explicit CL was pinned. `explicit_cl` is exactly the
    # session store's `auto_content_length` toggle inverted, so both ways of pinning a CL
    # reach the builder as one knob instead of two open-coded branches.
    #
    # `headers` is {name as typed, everything after its first colon}, in flag order.
    def self.apply(head_bytes : Bytes, body_bytes : Bytes, headers : Array({String, String}),
                   body_override : (Bytes | String)?, target_override : String?,
                   removed_headers : Array(String) = [] of String,
                   *, expand : Bool = true) : {Bytes, Bool}
      # No flag edits the message: hand back the stored bytes untouched rather than take
      # them apart and put them back. A captured head is EVIDENCE — it may be terminated
      # with bare LFs (a front-end/back-end desync primitive gori stores byte-exact) or
      # carry no terminating blank line at all, and a rebuild would quietly re-terminate it
      # into a different request. Reassembly is only owed where an override asked for it.
      if headers.empty? && removed_headers.empty? && body_override.nil? && target_override.nil?
        return {body_bytes.empty? ? head_bytes : head_bytes + body_bytes, false}
      end

      draft = HeadDraft.new(head_bytes)
      overrides = Overrides.new(headers, removed_headers, expand)
      draft.override_headers(overrides)

      # `-d` is a draft too, and it expands BEFORE the Content-Length below is framed over
      # it — which is why `Plan`'s post-expansion resync is now a no-op on this
      # path rather than the thing that quietly re-lengthed the CAPTURED body.
      final_body = if b_over = body_override
                     # Bytes are final, as in `UrlRequest.structured`: only authored text expands.
                     (expand && b_over.is_a?(String) ? UrlRequest.expand(b_over) : b_over).to_slice
                   else
                     body_bytes
                   end

      draft.frame_body(final_body.size, overrides.pins_length?) if body_override
      target_override.try { |target| draft.sync_host(target) } unless overrides.names?("host")

      # The post-expansion Content-Length resync (a `$KEY` in the body changes its length, and
      # the CL above was framed over the pre-expansion bytes) happens in `Plan`,
      # gated by the `explicit_cl` flag returned here.
      {draft.to_slice + final_body, overrides.pins_length?}
    end

    # The header flags, keyed by folded name.
    private struct Overrides
      # -H overrides: lower-name → the values given for it, IN FLAG ORDER, plus the
      # flag-cased name in flag order for appends.
      #
      # A LIST, not one value: repeating `-H "X: a" -H "X: b"` used to have the second
      # silently overwrite the first, so `-H` could never produce two same-named header
      # lines — and duplicate-header handling is itself a thing operators come here to
      # test. Now n flags for one name emit n lines. A single `-H` still replaces (the
      # common case is unchanged); only repeating it adds.
      #
      # The stored value is the operator's spelling of everything AFTER the first colon,
      # verbatim. `--header`'s own help advertises an explicit Content-Length as honored
      # verbatim for CL-mismatch testing, but `Content-Length:\t5`, `Content-Length: 5 ` and
      # `Content-Length:0011` are the OWS-obfuscation half of that same probe class (RFC
      # 9112 §5.1) — stripping the whitespace and re-inserting exactly one space after the
      # colon made all three unreachable. Only the KEY is folded, so dedup/override still
      # matches the captured header regardless of how either side spelled it.
      getter values = {} of String => Array(String)
      # {folded name, the operator's spelling}, in flag order.
      getter order = [] of {String, String}
      # --rm-header: drop every line with this name. Distinct from `-H "X:"`, which sends
      # X with an EMPTY value — both are real tests and neither can express the other.
      getter dropped : Set(String)

      def initialize(headers : Array({String, String}), removed : Array(String), expand : Bool)
        headers.each do |(name, val)|
          lname = name.strip.downcase
          @order << {lname, name} unless @values.has_key?(lname)
          # The VALUE is the operator's draft, so it expands; the NAME is not (a `$` is not
          # a tchar, so a token there could only ever be a typo, and folding it into the
          # dedup key would make `-H '$H: a' -H 'X: b'` collide once `$H` resolved to `X`).
          # `expand: false` is `--verbatim`: the operator's value goes out as typed.
          (@values[lname] ||= [] of String) << (expand ? UrlRequest.expand(val) : val)
        end
        @dropped = removed.map(&.strip.downcase).reject(&.empty?).to_set
      end

      # Whether the operator decided this header, by setting it or by dropping it. gori then
      # never writes its own: re-adding one just deleted makes the flag look like it did nothing.
      def names?(lname : String) : Bool
        @values.has_key?(lname) || @dropped.includes?(lname)
      end

      # An explicit `-H "Content-Length: N"` is an intentional CL, so it is honored VERBATIM: it
      # skips BOTH the resync in `frame_body` and the post-expansion resync in `Plan`.
      # `--rm-header Content-Length` counts as an intentional pin too: an operator asking for
      # a body with NO Content-Length is testing exactly the framing gori would otherwise
      # restore under them.
      def pins_length? : Bool
        names?("content-length")
      end
    end

    # The stored head as lines, each on the terminator it arrived with.
    private class HeadDraft
      @request_line : String
      @request_eol : String
      @terminator : String
      @lines : Array({String, String})

      def initialize(head_bytes : Bytes)
        head = String.new(head_bytes)
        entries = RequestEdit.head_lines(head)
        @request_line, eol = entries.first? || {head, "\r\n"}
        # A line the head just ENDS on carries no terminator, and every line here is followed by
        # another (at least the head terminator), so it takes the request line's spelling, or
        # CRLF when the request line is itself unterminated. Left "", the next line was glued
        # onto it: `Host: h` + `-H 'X: 1'` sent `Host: hX: 1`.
        @request_eol = eol = eol.empty? ? "\r\n" : eol
        # Header lines between the request line and the terminating blank line, each verbatim.
        @lines = (entries[1..]? || entries).reject { |(l, _)| l.empty? }.map { |(l, e)| {l, e.empty? ? eol : e} }
        # The blank line that ends the head, with the terminator it arrived with. Falls back
        # to the request line's spelling for a head that never had one.
        @terminator = entries.last?.try { |(l, e)| l.empty? ? e : nil } || eol
      end

      # Replace the FIRST occurrence of an overridden header (DROP later duplicates so an
      # h2 request's repeated cookie:/set-cookie: lines aren't left half-overridden), and
      # keep every other line — including colon-less ones — byte-exact.
      def override_headers(o : Overrides) : Nil
        applied = Set(String).new
        kept = [] of {String, String}
        @lines.each do |(line, eol)|
          lname = line_name(line).strip.downcase
          next if o.dropped.includes?(lname)
          if !lname.empty? && (values = o.values[lname]?)
            next unless applied.add?(lname)
            # The operator's own spelling, on the terminator the captured line used.
            orig = o.order.find! { |(k, _)| k == lname }[1]
            values.each { |v| kept << {"#{orig}:#{v}", eol} }
          else
            kept << {line, eol}
          end
        end
        o.order.each do |(lname, orig)|
          next if applied.includes?(lname)
          o.values[lname].each { |v| kept << {"#{orig}:#{v}", @request_eol} }
        end
        @lines = kept
      end

      # Frame ONLY a body the operator replaced. This used to run on every replay carrying a
      # body — so a captured `Content-Length: 99` over 2 bytes, or a `Content-Length:  0004  `
      # written with obfuscating OWS, was rewritten to the "correct" value and the operator
      # scored a verdict on a request gori never sent. A capture is evidence; only `-d` makes
      # it a draft. (A capture TRUNCATED mid-body is re-framed earlier, by
      # `FlowRequest.resync_truncated_head` — not here.)
      #
      # RFC 7230 §3.3.3 forbids sending Transfer-Encoding and Content-Length together, so a
      # replaced body also drops the capture's Transfer-Encoding.
      def frame_body(size : Int32, pinned : Bool) : Nil
        @lines.reject! { |(l, _)| named?(l, "Transfer-Encoding") }
        set("Content-Length", size.to_s) unless pinned
      end

      # Host follows --target, UNLESS the user set an explicit `-H "Host: …"` — a
      # host-header-confusion / vhost test deliberately pairs --target (where to connect)
      # with a different claimed Host, so the caller skips this then.
      def sync_host(target : String) : Nil
        # Expanded, like every other target here: `Plan` expands `--target` for
        # the DIAL, so a `$HOST` left literal in the derived `Host:` header would send a
        # request whose claimed authority disagreed with the socket it went down.
        scheme_part, host_part, port_part = FlowRequest.parse_target(Env.expand(target))
        # FlowRequest.authority, not a local formula: the two it replaced were both wrong.
        # This one omitted `wss` from the default-port test, so a `wss://h` target — which
        # parse_target resolves to port 443 — got `Host: h:443` while the TUI wrote `Host: h`
        # for the same session. It also never re-bracketed an IPv6 literal (parse_target
        # returns it bracket-free), emitting the malformed `Host: ::1:8443`.
        host_hdr_val = FlowRequest.authority(scheme_part, host_part, port_part)
        set("Host", host_hdr_val)
      end

      # Re-emit each line with ITS OWN terminator. Re-terminating everything as CRLF would
      # promote a captured bare-LF head — the front-end/back-end desync primitive the store
      # keeps byte-exact — into an ordinary conformant request, i.e. quietly stop being the
      # test the operator asked to replay, on a path whose whole point is faithfulness.
      def to_slice : Bytes
        String.build do |io|
          io << @request_line << @request_eol
          @lines.each { |(l, eol)| io << l << eol }
          io << @terminator
        end.to_slice
      end

      # Rewrite the first `name` line in place, keeping its spelling and terminator, or append one.
      private def set(name : String, value : String) : Nil
        if idx = @lines.index { |(l, _)| named?(l, name) }
          line, eol = @lines[idx]
          @lines[idx] = {"#{line_name(line)}: #{value}", eol}
        else
          @lines << {"#{name}: #{value}", @request_eol}
        end
      end

      private def named?(line : String, name : String) : Bool
        line_name(line).compare(name, case_insensitive: true) == 0
      end

      # The header NAME of a raw line (bytes before the first colon), or "" for a
      # colon-less line — those are kept verbatim, never treated as a header to edit.
      private def line_name(line : String) : String
        c = line.index(':')
        c && c > 0 ? line[0, c] : ""
      end
    end

    # A head split into {line, the terminator that followed it} pairs, so a rebuild can put
    # every line back on the ending it arrived with. The captured head may be CRLF, bare-LF
    # or MIXED (each is a real request-smuggling shape), and `String#split("\r\n")` — what
    # this replaced — could see only the first of the three.
    protected def self.head_lines(head : String) : Array({String, String})
      out = [] of {String, String}
      pos = 0
      while pos < head.size
        nl = head.index('\n', pos)
        unless nl
          out << {head[pos..], ""} # no terminator at all — the head just ends
          break
        end
        line = head[pos, nl - pos]
        out << (line.ends_with?('\r') ? {line.rchop, "\r\n"} : {line, "\n"})
        pos = nl + 1
      end
      out
    end
  end
end
