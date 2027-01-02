require "json"
require "base64"
require "../env"
require "../local_time"
require "../store"
require "../display_columns"
require "../issues_export"
require "../utf8"
require "../ascii_bytes"
require "../repeater/engine"
require "../fuzz"
require "../discover"
require "../miner"
require "../proxy/codec/content_decode"
require "../proxy/h2/grpc"
require "../protobuf"
require "../redact/wire"
require "../redact/headers"
require "../reflections"
require "../rules/stub"
require "../settings"

module Gori
  module MCP
    # Pure functions that render gori's store/repeater structs into the JSON the MCP
    # tools return. The codebase builds JSON by hand (no JSON::Serializable), so we
    # follow suit with JSON.build. Bodies are decoded for display (de-chunk +
    # gzip/deflate/br/zstd via ContentDecode) and SUMMARISED — text when valid
    # UTF-8 (capped), base64 otherwise (capped). Byte-exact bodies are gori's own
    # repeater/export job; MCP trades fidelity for a token budget the model can read.
    module Serialize
      MAX_TEXT                 = 64 * 1024 # cap on inlined decoded text
      MAX_B64                  = 64 * 1024 # cap on raw bytes base64-encoded for binary bodies
      SAVED_HEAD_PREVIEW_BYTES = 16 * 1024
      OMIT_SNIFF_BYTES         = 512         # body prefix body_mode:none reads to pick `encoding`
      SAVED_SOURCE_BYTES       = 1024 * 1024 # encoded/chunk-framed input read from SQLite

      # The auth schemes a credential header may carry in FRONT of its secret. Kept verbatim
      # by `env_header_shapes`, because "is the scheme already inside `$AUTH`, or do I write
      # `Bearer $AUTH`?" is precisely the question that projection exists to answer — and a
      # scheme keyword is a registered IANA name, not a secret.
      AUTH_SCHEMES = {"bearer", "basic", "digest", "token", "apikey", "negotiate", "ntlm",
                      "hoba", "mutual", "vapid", "scram-sha-1", "scram-sha-256",
                      "aws4-hmac-sha256"}

      # `{name, shape}` for every sensitive header in a request head: the header's value with
      # everything that is NOT an env reference, a cookie name or an auth scheme collapsed to
      # `…`.
      #
      # It exists because `redact_head` cannot tell the two apart. A repeater row stores what
      # the author typed (see `MCP::Tools#create_repeater`), so a session wired to an env var
      # holds the literal bytes `Authorization: Bearer $AUTH` — and `redact_head` blanks that
      # to `[REDACTED]` exactly as it blanks a live token. The operator then cannot confirm
      # which key is wired into a request without asking for `include_sensitive`, i.e. without
      # asking for the secret. This is the additive answer:
      #
      #     Authorization: Bearer $AUTH     ← env-bound, and readable
      #     Authorization: Bearer …         ← a literal credential, and still withheld
      #     Cookie: _test=$TEST; sid=…
      #
      # Nothing here weakens `redact_head`; the redacted head is still what `request` carries.
      # Three classes of byte survive, and only three: an env token (a REFERENCE, whose name
      # `list_env` already publishes), a cookie NAME (an identifier every response and every
      # script already sees), and a scheme keyword. Every other run becomes `…`, including a
      # value gori simply does not recognise.
      #
      # `Env.mask_secrets` runs first, so a session that stored a LIVE value whose bytes match
      # a registered var reads back as that var's name — the same projection `create_repeater`
      # already applies to `summary`/`target`, and it is reported there by `secrets_masked`.
      def self.env_header_shapes(head : String) : Array({String, String})
        # `shapes`, not `out`: `out` is a Crystal keyword (C-binding out-parameters), so
        # `return out unless …` parses as one and fails to compile.
        shapes = [] of {String, String}
        return shapes unless head.includes?(':')
        head.scrub.each_line.each_with_index do |raw, i|
          line = raw.chomp
          break if line.empty? # end of the head; the body is not header-shaped
          next if i.zero?      # the request line
          colon = line.index(':')
          next unless colon
          name = line[0...colon]
          next unless Redact.sensitive_header?(name)
          value = line[(colon + 1)..].strip
          next if value.empty?
          masked = Env.mask_secrets(value)
          shape = cookie_header?(name) ? cookie_shape(masked) : scheme_shape(masked)
          shapes << {name.strip, shape}
        end
        shapes
      end

      private def self.cookie_header?(name : String) : Bool
        n = name.strip.downcase
        n == "cookie" || n == "set-cookie"
      end

      # Is the WHOLE string one env token? Asked through `Env.token_regions`, the one scanner
      # that owns the `$NAME` grammar (and the `$$` escape) — a second regex here would be a
      # second answer to "is this a reference", and the wrong answer prints a secret.
      private def self.env_token?(s : String) : Bool
        regions = Env.token_regions(s)
        regions.size == 1 && regions[0][0] == 0 && regions[0][1] == s.size
      end

      # A whitespace-delimited credential header: keep scheme keywords and env references,
      # collapse every other run.
      private def self.scheme_shape(value : String) : String
        parts = value.split(/\s+/).reject(&.empty?)
        return "…" if parts.empty?
        kept = parts.map do |tok|
          if env_token?(tok) || AUTH_SCHEMES.includes?(tok.downcase)
            tok
          else
            "…"
          end
        end
        collapse(kept).join(' ')
      end

      # A cookie header: `name=value` pairs. The NAME is kept (identifiers, not secrets, and
      # naming which cookie is wired is the whole point); the value only when it is entirely
      # an env reference.
      private def self.cookie_shape(value : String) : String
        pairs = value.split(';').map(&.strip).reject(&.empty?)
        return "…" if pairs.empty?
        pairs.map { |pair|
          eq = pair.index('=')
          next "…" unless eq
          key = pair[0...eq]
          val = pair[(eq + 1)..]
          next "…" unless cookie_name?(key)
          "#{key}=#{env_token?(val) ? val : "…"}"
        }.join("; ")
      end

      # RFC 6265 cookie-name shape, length-capped. A name that is not token-shaped is not the
      # identifier this projection assumes it is, so it is withheld with its value.
      private def self.cookie_name?(key : String) : Bool
        return false if key.empty? || key.size > 64
        key.each_char.all? { |c| c.ascii_alphanumeric? || "!#$%&'*+-.^_`|~".includes?(c) }
      end

      # Runs of `…` become one `…`: three unrecognised tokens in a row are one unreadable
      # value, and printing `… … …` would suggest a structure the reader cannot check.
      private def self.collapse(parts : Array(String)) : Array(String)
        kept = [] of String
        parts.each do |p|
          next if p == "…" && kept.last? == "…"
          kept << p
        end
        kept
      end

      # Every string that ORIGINATED OUTSIDE gori — a captured request target/host, a
      # response header, a regex-extracted fuzz capture, a crawled URL — must pass through
      # here before it reaches JSON::Builder. The stdio JSON-RPC transport carries UTF-8
      # text, but `Codec::Http1.parse_request_head` builds `target`/`method` with a plain
      # `String.new` over raw wire bytes (no scrub), and SQLite round-trips those bytes
      # verbatim — so a request line like `GET /caf\xE9 HTTP/1.1` puts an invalid byte on
      # the wire and a strict client rejects the WHOLE response line, not just that field.
      # Validate in place and repair only invalid strings.
      def self.text(s : String) : String
        Utf8.subject(s)
      end

      def self.text(s : Nil) : Nil
        nil
      end

      def self.redact_head(text : String, include_sensitive : Bool, *, truncated : Bool = false) : String
        Redact.redact_head(text, include_sensitive, truncated: truncated)
      end

      # The bytes `get_response_body_chunk` pages, and its `find` and `gori run show --find`
      # search, so an offset from one is an offset for the others: trailers and a request head
      # carrying a credential withheld unless `include_sensitive`, then a response decoded
      # unless `raw` — `decode` is the caller's (MCP memoizes it across pages).
      record PageView, bytes : Bytes, decoded : Bool, decode_note : String?, head_omitted : Bool,
        trailers_omitted : Bool, decode_complete : Bool do
        def decoded? : Bool
          decoded
        end

        def head_omitted? : Bool
          head_omitted
        end

        def trailers_omitted? : Bool
          trailers_omitted
        end
      end

      # A request as the pager reads it: the stored head and body as one wire message. Copied in
      # two block moves (a per-byte block over a request of several MiB was a closure call per
      # byte).
      def self.request_wire(head : Bytes?, body : Bytes?) : Bytes
        head ||= Bytes.new(0)
        return head unless body
        joined = Bytes.new(head.size + body.size)
        head.copy_to(joined)
        body.copy_to(joined + head.size)
        joined
      end

      def self.page_view(head : Bytes?, stored : Bytes, *, request : Bool, raw : Bool, include_sensitive : Bool,
                         & : Bytes?, Bytes -> {Bytes?, String?, Bool}) : PageView
        head_omitted = false
        trailers_omitted = false
        unless include_sensitive
          stored, trailers_omitted = drop_sensitive_trailers(head, stored, request)
          stored, head_omitted = drop_sensitive_head(stored) if request
        end
        # A REQUEST part is stored wire bytes, not a content-encoded response entity: there is
        # nothing to decode and decoding would be a lie about what is on disk.
        # The third value is `decode_full`'s clean end-of-stream. A failed coding still returns
        # the entity (`applied?` is false); that view is the captured bytes, so it is complete
        # exactly when the capture is. A coding that came off only part-way is not.
        decoded, decode_note, decode_complete =
          if raw || request
            {nil, nil, true}
          else
            yield(head, stored)
          end
        applied = Proxy::Codec::ContentDecode.applied?(decoded, decode_note)
        # A decoded view never carried the trailers, so it has nothing to say about them.
        PageView.new(decoded || stored, applied, decode_note, head_omitted, trailers_omitted && !applied,
          applied ? decode_complete : true)
      end

      # A `part:"request"` payload is head+body wire bytes, and `get_response_body_chunk` pages
      # them EXACTLY — `Serialize.emit_head_base64` states the rule those bytes fall under:
      # "base64 is encoding, not redaction … redacting INSIDE the base64 is not an option — it
      # would no longer be the bytes", so it withholds the byte-exact head unless `include_sensitive`.
      # The same head reached here ungated: `get_flow` answered `authorization: [REDACTED]`
      # while `get_response_body_chunk{flow_id, part:"request"}` on the same flow handed back
      # the whole Bearer token, from a tool that had no `include_sensitive` argument at all.
      #
      # So the head is dropped rather than rewritten, and only when it actually carries one of
      # `Redact::SENSITIVE_HEADERS` — a request with nothing to withhold pages exactly as
      # before. `offset`/`total_bytes`/`next_offset` then describe the body alone, which is why
      # the omission is NAMED in the reply instead of shortening the payload silently.
      def self.drop_sensitive_head(bytes : Bytes) : {Bytes, Bool}
        head, body = Env.split_head_body(bytes)
        text = String.new(head).scrub
        return {bytes, false} if redact_head(text, false) == text
        {body || Bytes.new(0), true}
      end

      # `drop_sensitive_head`'s rule for the other end of a chunked message: the trailer section
      # is header fields too, and `get_flow`'s `trailers` redacts a sensitive one
      # (`Serialize.emit_trailers`) — so the pager of the same exact bytes stops at the 0-chunk
      # line instead of handing the value over. Only when such a field is there; the decoded
      # view never carried trailers at all. `request` bytes are the whole wire message, whose
      # head says whether the body is chunked.
      def self.drop_sensitive_trailers(head : Bytes?, bytes : Bytes, request : Bool) : {Bytes, Bool}
        base = 0
        if request
          head, body = Env.split_head_body(bytes)
          base = head.size
        else
          body = bytes
        end
        return {bytes, false} unless at = Proxy::Codec::ContentDecode.trailer_offset(head, body)
        trailers = Proxy::Codec::ContentDecode.trailers(head, body)
        # A section past the parser's field cap is withheld whole: a field it did not lift is one
        # it cannot say is harmless.
        unless trailers.size >= Proxy::Codec::ContentDecode::MAX_TRAILERS ||
               trailers.any? { |(name, _)| Redact.sensitive_header?(name) }
          return {bytes, false}
        end
        {bytes[0, base + at], true}
      end

      # nil-tolerant redact_head, for the optional heads of a Pending/errored flow.
      def self.redact_head_opt(text : String?, include_sensitive : Bool) : String?
        text ? redact_head(text, include_sensitive) : nil
      end

      # --- list projection (History) ------------------------------------------
      # Project optional metadata while writing. Keep all context in full and
      # projected pages so the byte budget sees exactly the row we send.
      def self.flow_row(j : JSON::Builder, row : Store::FlowRow,
                        columns : Array({String, String})? = nil, *, fields : Set(String)? = nil) : Nil
        j.object do
          j.field "id", row.id
          metadata(j, fields, "created_at") { row.created_at }
          metadata(j, fields, "created_at_iso") { Gori.iso_micros(row.created_at) }
          metadata(j, fields, "scheme") { text(row.scheme) }
          metadata(j, fields, "method") { text(row.method) }
          metadata(j, fields, "host") { text(row.host) }
          metadata(j, fields, "port") { row.port }
          metadata(j, fields, "target") { text(row.target) }
          # The four columns above joined the way every other surface joins them (History's
          # url column, `gori run history`, the scope gate): an absolute-form target is kept
          # verbatim and a default port dropped, so an agent never rebuilds it by hand (#1560).
          metadata(j, fields, "url") { text(row.url) }
          metadata(j, fields, "status") { row.status }
          j.field "state", row.state.label
          metadata(j, fields, "size") { row.size }
          metadata(j, fields, "response_size") { row.response_size }
          metadata(j, fields, "duration_us") { row.duration_us }
          metadata(j, fields, "ttfb_us") { row.ttfb_us }
          metadata(j, fields, "content_type") { text(row.content_type) }
          # gori answered this one itself from a short-circuit rule — no origin was involved
          # (#511). Emitted on EVERY row, not only the true ones, because a model reading this
          # feed has no other way to tell a fabricated response from a real one, and an absent
          # field reads as "not applicable" rather than "false".
          j.field "short_circuited", row.short_circuited?
          # The operator edited this flow at Intercept (#1378): the stored request is what went
          # upstream, not what the client sent, or the stored response is what the client got, not
          # what the origin sent — `get_flow`'s `*_original_*` fields name the side. Every row, for
          # `short_circuited`'s reason.
          j.field "intercept_edited", row.intercept_edited?
          # The Match&Replace rules that changed this flow (#1589), `[]` when none did. Every
          # row, for `short_circuited`'s reason.
          j.field "rewritten", row.rewritten? # an imported global rule is unnamed: [] then
          j.field "rewritten_by", row.rewritten_by || Store::RuleRef::NONE
          # Where this flow came from (`Gori::FlowSource`), and on EVERY row for
          # `short_circuited`'s reason: an agent reading this feed has no other way to tell a
          # request gori sent — including one IT sent through `send_request` — from traffic the
          # target's own client produced. `null` means the flow predates the column, not that
          # it came from the proxy. Kept in lockstep with `CLI::Output.flow_row_fields`
          # (spec/cli/run/history_spec.cr pins the two key sets against each other).
          j.field("source") { (k = row.source) ? j.string(k.token) : j.null }
          row.source_surface.try { |sf| j.field "source_surface", sf.token }
          row.source_ref.try { |r| j.field "source_ref", text(r) }
          row.client_tag.try { |t| j.field "client_tag", t }
          # What gori has to say about this flow that its bytes cannot — a rule it could not
          # apply, a request the ORIGIN invented in a PUSH_PROMISE (`FlowRow#advisory`). An
          # array, and only when non-empty: a model has no reason to reason about `null` on
          # every ordinary row, and the absent field reads as "nothing to report".
          if row.has_advisory?
            j.field("advisory") { j.array { row.each_advisory { |a| j.string text(a) } } }
          end
          # Why an Error/Aborted flow failed (`FlowRow#error`), null on every other row (#1680).
          # Kept in lockstep with `CLI::Output.flow_row_fields`.
          j.field "error", text(row.error)
          # The user-defined columns this call asked for (#819) — `label → value`, and label →
          # ARRAY where two specs share a label (two specs MAY: the same header off the request
          # and off the response is a comparison, not a mistake). Only when asked for, so an
          # ordinary page is byte-identical to what it always was.
          j.field("columns") { columns_object(j, columns) } if columns && !columns.empty?
        end
      end

      # Lazily compute derived fields (notably the URL and timestamp).
      private def self.metadata(j : JSON::Builder, fields : Set(String)?, key : String, &) : Nil
        j.field key, yield if !fields || fields.includes?(key)
      end

      private def self.columns_object(j : JSON::Builder, columns : Array({String, String})) : Nil
        j.object do
          Gori::DisplayColumns.fold_by_label(columns).each do |(label, values)|
            # `text` on the KEY as well as the value — see `CLI::Output.columns_json` for why the
            # emitter carries the backstop even though the label is scrubbed at its own seam.
            key = text(label)
            if values.size == 1
              j.field key, text(values.first)
            else
              j.field(key) { j.array { values.each { |v| j.string(text(v)) } } }
            end
          end
        end
      end

      # --- event feed row (#124) — the light projection list_events returns -----
      def self.event_row(j : JSON::Builder, row : Store::EventRow) : Nil
        j.object do
          j.field "id", row.id
          j.field "created_at", row.created_at
          j.field "created_at_iso", Gori.iso_micros(row.created_at)
          j.field "source", text(row.source)
          j.field "kind", text(row.kind)
          j.field "level", text(row.level)
          j.field "message", text(row.message)
          j.field "goto_tab", text(row.goto_tab)
          j.field "goto_session_id", row.goto_session_id
          j.field "flow_id", row.flow_id
          # An approval card names the host it asks about resolved, for the operator to read.
          j.field "payload", text(row.kind == AgentQuestion::KIND ? row.payload.try { |p| mask_card(p) } : row.payload)
          # WHICH SURFACE acted (#864): `tui` / `cli` / `mcp`, or null for a row written before
          # the column existed or by a background engine on no surface's behalf. The agent reads
          # the same field the human's Activity pane renders, so both can tell its OWN writes
          # from the operator's.
          j.field "actor", text(row.actor)
          # Which MCP client, on an agent action or denial: `"<client> pid <pid>"` (#1587).
          j.field "actor_label", text(row.actor_label)
        end
      end

      # A card's JSON with the env values in its strings masked. String by string: a value of
      # `true` or `1234` also spells the JSON around them, and one holding a `"` is escaped there.
      private def self.mask_card(payload : String) : String
        mask_strings(JSON.parse(payload)).to_json
      rescue JSON::ParseException
        Env.mask_secrets(payload)
      end

      private def self.mask_strings(value : JSON::Any) : JSON::Any
        case raw = value.raw
        when String then JSON::Any.new(Env.mask_secrets(raw))
        when Array  then JSON::Any.new(raw.map { |v| mask_strings(v) })
        when Hash   then JSON::Any.new(raw.transform_values { |v| mask_strings(v) })
        else             value
        end
      end

      # --- #123 held intercept item projections --------------------------------

      # {scrubbed head text, body bytes} for a held raw message; whole message as head
      # (empty body) when there is no separator.
      #
      # `Env.head_body_separator`, not a local scan: this used to roll its own CRLFCRLF-only
      # loop and slice the body at a hard-coded `sep + 4`, which made it the one splitter in
      # the tree that neither handled a bare-LF-terminated head nor refused it. `Env`'s
      # accepts `\n\n` / `\n\r\n` / `\r\n\r\n` (leftmost wins) and `Fuzz::ContentLength` scans
      # the same three; `Repeater::FlowRequest.resync_content_length` stays CRLF-only but
      # deliberately NO-OPS rather than mis-framing. This one reported a wrong split instead:
      # a held CL/TE desync probe (`…Content-Length: 8\n\nSMUGGLED`) came back with its body
      # inside `head` and `body_size: 0`, so `intercept_get`'s only body signal said there was
      # none, and `gori run intercept show` — which gates its "[N bytes of body — use
      # --format json --include-sensitive …]" hint on `body.empty?` — never told the operator
      # the body existed or how to fetch its bytes. The intercept EDIT path on the same bytes
      # already split at the right offset (`Env.head_body_boundary`), so one held message had
      # two framings inside one feature.
      #
      # The width matters and is why `Env` exposes the separator rather than only the
      # boundary: the head is rendered as TEXT here, so it must exclude the terminator, and
      # `boundary - 4` is only correct for the CRLF spelling.
      def self.head_and_body(raw : Bytes) : {String, Bytes}
        if sep = Env.head_body_separator(raw)
          offset, width = sep
          {String.new(raw[0, offset]).scrub, raw[(offset + width)..]}
        else
          {String.new(raw).scrub, Bytes.empty}
        end
      end

      # How many characters of a held message's PREVIEW any surface will render (`String#size`,
      # matching the head preview this was lifted out of).
      HELD_PREVIEW_MAX = 1024

      # {head text, body bytes} of a HELD row, which is NOT `head_and_body(row.raw)`.
      #
      # A WebSocket message is ALL body — no start line, no headers, no blank-line separator —
      # exactly as the TUI's `InterceptView#ws_window_for` already models it ("an empty head
      # and the payload as lazy BodyLines"). Run through the HTTP splitter it came back the
      # other way round: the WHOLE payload as `head`, and `body_size: 0` for every held WS
      # message on both cross-process surfaces. That is the one fact a WS row IS about —
      # `Item#label` ends a WS message with its byte count, and `gori run intercept list`
      # prints `(0b body)` beside a 40 KB frame. A payload that happens to CONTAIN a blank
      # line (a pretty-printed JSON message, a multi-line chat body) was worse than useless:
      # the split landed inside it, so the preview stopped there and `body_size` described a
      # fragment. `redact_head` then ran header redaction over a message with no headers.
      def self.held_head_and_body(row : Store::HeldRow) : {String, Bytes}
        return {"", row.raw} if row.ws?
        head_and_body(row.raw)
      end

      # A held WS message's payload as previewable text, or nil when there is nothing to show
      # (a BINARY frame — opcode 2 is protobuf/msgpack/CBOR, and rendering it is a wall of
      # U+FFFD; `binary`/`binary_note` and `body_size` are what that row has to say). Mirrors
      # the TUI's `ws_preview`, which refuses the same case for the same reason.
      #
      # `include_sensitive` is NOT optional here, and the reason is the whole of why this
      # takes the argument at all. Before a WS payload had a field of its own it reached the
      # caller through `head`/`head_preview` — i.e. through `redact_head`. Handing it back
      # unredacted would put a line-oriented protocol's credential (STOMP's
      # `CONNECT\nauthorization:Bearer …`, any framing with header-shaped lines) into an
      # `intercept_get` that did NOT ask for sensitive values, in the same object that still
      # reports `raw_redacted: true` — and for any text message under the preview cap this
      # field IS the full raw payload that `raw_base64` is deliberately gated on.
      # Who wrote a held item's bytes, as `emit_body` labels a body (#1586).
      def self.held_origin(row : Store::HeldRow) : String
        row.kind.in?("response", "wsin") ? "target" : "client"
      end

      def self.held_body_preview(row : Store::HeldRow, include_sensitive : Bool) : String?
        return nil unless row.ws? && !row.binary?
        text = redact_message_lines(String.new(row.raw).scrub, include_sensitive)
        text.size > HELD_PREVIEW_MAX ? "#{text[0, HELD_PREVIEW_MAX]}…" : text
      end

      # `redact_head`'s rule applied to a message that has NO head: every line is eligible.
      #
      # `redact_head` skips line 0 (an HTTP start line) and stops at the first blank line (the
      # end of an HTTP header block). A WebSocket message has neither — it is all payload — so
      # a credential on its first line, or after a blank line inside it, would be handed back
      # in the clear by the HTTP rule. Same `Redact::SENSITIVE_HEADERS` list, same `[REDACTED]`, same
      # line endings preserved; only the two HTTP-shaped exemptions are dropped.
      def self.redact_message_lines(text : String, include_sensitive : Bool) : String
        return text if include_sensitive || !text.includes?(':')
        # Only copy ranges when a replacement is needed. An empty line
        # does not end a message, and CRs preceding LFs must survive.
        bytes = text.to_slice
        start = copied = 0
        buffer = nil
        while start < bytes.size
          stop = bytes.index(0x0a_u8, start) || bytes.size
          line = bytes[start, stop - start]
          if colon = line.index(0x3a_u8)
            name = String.new(line[0, colon])
            if Redact.sensitive_header?(name)
              buffer ||= String::Builder.new
              value = String.new(line[colon + 1..]).rchop('\r').strip
              buffer.write(bytes[copied, start + colon - copied])
              buffer << ": " << Redact.redacted_value(name, value)
              copied = line.last? == 0x0d_u8 ? stop - 1 : stop
            end
          end
          break if stop == bytes.size
          start = stop + 1
        end
        return text unless buffer
        buffer.write(bytes[copied..])
        buffer.to_s
      end

      # List projection: metadata + a redacted, truncated head preview (no body). age_seconds
      # is derived from the wall-clock held_at_ms (stable across snapshot republishes).
      #
      # `head_preview` is emitted only for a message that HAS a head; a WebSocket row carries
      # `body_preview` instead (see `held_head_and_body`). Two names rather than one field
      # meaning different things per kind, because an agent reading `head_preview` on a WS row
      # was reading a body and had nothing telling it so.
      def self.intercept_item_row(j : JSON::Builder, row : Store::HeldRow, include_sensitive : Bool, now_ms : Int64) : Nil
        head, body = held_head_and_body(row)
        j.object do
          j.field "item_id", row.item_id
          j.field "kind", text(row.kind)
          j.field "method", text(row.method)
          j.field "host", text(row.host)
          j.field "port", row.port
          j.field "scheme", text(row.scheme)
          j.field "target", text(row.target)
          j.field "flow_id", row.flow_id if row.flow_id
          j.field "held_at_ms", row.held_at_ms
          j.field "held_at_iso", Gori.iso_micros(row.held_at_ms * 1000)
          j.field "age_seconds", ((now_ms - row.held_at_ms) // 1000)
          emit_client_gone(j, row)
          # TRUE while the HUMAN operator has unsaved edits typed into this hold (mirrored from
          # `InterceptView#held_edit_id`). Nothing ever set it, so it answered false for every
          # item that has ever been held — while an agent forwarding one of these discards the
          # operator's work, and their only sign is the note saying it was forwarded.
          #
          # `operator_editing`, NOT the column's own name: `intercept_forward_edit`'s ack has
          # long emitted `edited: true` meaning "the edit you sent was applied", so one key
          # across one tool family would have carried two opposite subjects — "a human is
          # rewriting this, leave it" and "your rewrite went out". Renaming this side is free
          # because it could never be true before now, so no caller can be reading it for
          # signal; the ack keeps the name its own meaning has always had.
          j.field "operator_editing", row.edited
          emit_edit_warning(j, row)
          j.field "origin", held_origin(row)
          j.field "body_size", body.size
          if row.ws?
            held_body_preview(row, include_sensitive).try { |t| j.field "body_preview", text(t) }
          else
            preview = redact_head(head, include_sensitive)
            preview = "#{preview[0, HELD_PREVIEW_MAX]}…" if preview.size > HELD_PREVIEW_MAX
            j.field "head_preview", preview
          end
        end
      end

      # The client left while this was held. Emitted only then, like the edit warnings below.
      def self.emit_client_gone(j : JSON::Builder, row : Store::HeldRow) : Nil
        note = row.client_gone_note || return
        j.field "client_gone", true
        j.field "client_gone_note", note
      end

      # Why an EDIT to this held message would be refused, and whether the hold covers the
      # head only — BEFORE the agent composes one. Both are decided when the message is held
      # (`HeadCodec.h1_unfaithful_reason` is a pure function of the h2 block's fields), and
      # without them here `intercept_get` described an ordinary editable message: the agent
      # wrote an edit, called `intercept_forward_edit`, and only then got the refusal. That is
      # the state a CRLF-injection probe INDUCES, so it is the normal case for the test an
      # agent is most likely to be running. Emitted only when there is something to say.
      # `edit_refusal` is the HARD one — gori will apply no edit to this message at all.
      # `head_only` is the caveat: it is true for an h2 hold whose body the gate could not
      # buffer (no declared content-length, or one over `H2::StreamGate::MAX_HOLD_BODY`), a
      # head edit applies normally, and only a body has nowhere to go. Reporting the caveat as
      # a refusal would mark such a message uneditable, so they stay separate fields and an
      # agent can act on each.
      def self.emit_edit_warning(j : JSON::Builder, row : Store::HeldRow) : Nil
        j.field "head_only", true if row.head_only?
        row.head_only_note.try { |n| j.field "head_only_note", text(n) }
        row.edit_refusal.try { |r| j.field "edit_refusal", text(r) }
        # A WebSocket BINARY frame (opcode 2): `raw` (a JSON string) cannot carry it byte-exact
        # — any byte above 0x7F re-encodes to multiple UTF-8 bytes on the way back out — so
        # `intercept_forward_edit` refuses `raw` for this item and `raw_base64` is the only
        # edit channel. Said here, before the agent writes one, same reasoning as `head_only`.
        if row.ws? && row.binary?
          j.field "binary", true
          j.field "binary_note", "this is a WebSocket BINARY message — 'raw' cannot edit it byte-exact (a JSON string re-encodes any byte over 0x7F); use 'raw_base64'"
        end
      end

      # Detail projection: full redacted head + body size. The FULL raw message base64 (for
      # byte-exact edit → intercept_forward_edit) is emitted ONLY when include_sensitive:true —
      # base64 is encoding, not redaction, so returning raw by default would leak Authorization/
      # Cookie header bytes the `head` field carefully redacts. Redacting inside raw is NOT an
      # option (it would corrupt the bytes the agent round-trips), so we gate instead.
      def self.intercept_item_detail(j : JSON::Builder, row : Store::HeldRow, include_sensitive : Bool, now_ms : Int64) : Nil
        head, body = held_head_and_body(row)
        j.object do
          j.field "item_id", row.item_id
          j.field "kind", text(row.kind)
          j.field "method", text(row.method)
          j.field "host", text(row.host)
          j.field "port", row.port
          j.field "scheme", text(row.scheme)
          j.field "target", text(row.target)
          j.field "flow_id", row.flow_id if row.flow_id
          j.field "held_at_ms", row.held_at_ms
          j.field "age_seconds", ((now_ms - row.held_at_ms) // 1000)
          emit_client_gone(j, row)
          j.field "operator_editing", row.edited # see the list projection above
          emit_edit_warning(j, row)
          j.field "origin", held_origin(row)
          # `head`/`body_preview` split by kind, for the reason `held_head_and_body` states.
          if row.ws?
            held_body_preview(row, include_sensitive).try { |t| j.field "body_preview", text(t) }
          else
            j.field "head", redact_head(head, include_sensitive)
          end
          j.field "body_size", body.size
          j.field "raw_size", row.raw.size
          if include_sensitive
            raw_sample = row.raw.size > MAX_B64 ? row.raw[0, MAX_B64] : row.raw
            j.field "raw_base64", Base64.strict_encode(raw_sample)
            j.field "raw_truncated", row.raw.size > MAX_B64
          else
            # raw carries UNREDACTED header bytes — opt in with include_sensitive to fetch it.
            j.field "raw_redacted", true
          end
        end
      end

      # --- fuzz result (metrics only — no raw bodies; full detail stays behind
      # get_flow/send_request, shrinking the injected-content surface) -----------
      # `include_sensitive` unmasks a cookie / credential-header extractor (#1592), as
      # `list_history{columns}` does. Off by default; the CLI passes true, since there the
      # operator typed the extractor on their own terminal.
      # `payload_cap` is for a page of rows: `fuzz_result_fields`.
      def self.fuzz_result(j : JSON::Builder, r : Fuzz::Result, flow_id : Int64? = nil,
                           include_sensitive : Bool = false, *, payload_cap : Int32? = nil) : Nil
        j.object { fuzz_result_fields(j, r, flow_id, include_sensitive, payload_cap: payload_cap) }
      end

      # What a page of fuzz rows shows of each payload. Whole, one 1 MB wordlist line made a 1 MB
      # reply: REPLY_ROWS_BUDGET ends a page between rows, never inside one.
      ROW_PAYLOAD_BYTES = 1024

      # `payload` cut to `cap` bytes, at a character's end.
      def self.payload_text(payload : String, cap : Int32?) : String
        return text(payload) if cap.nil? || payload.bytesize <= cap
        stop = cap
        3.times { stop -= 1 if stop > 0 && payload.byte_at(stop) & 0xc0 == 0x80 }
        text(payload.byte_slice(0, stop))
      end

      # Payloads can come from a caller-supplied wordlist FILE (arbitrary bytes), as `extracted`
      # does from the response body: both are outside-origin text.
      private def self.emit_payloads(j : JSON::Builder, payloads : Array(String), cap : Int32?) : Nil
        j.field("payloads") { j.array { payloads.each { |p| j.string payload_text(p, cap) } } }
        # Their whole sizes, when one above was cut.
        return unless cap && payloads.any? { |p| p.bytesize > cap }
        j.field("payload_bytes") { j.array { payloads.each { |p| j.number p.bytesize } } }
      end

      # Field-only form so permanent saved rows can add their optional content without
      # duplicating the live-job metric projection.
      def self.fuzz_result_fields(j : JSON::Builder, r : Fuzz::Result,
                                  flow_id : Int64? = nil, include_sensitive : Bool = false, *,
                                  payload_cap : Int32? = nil) : Nil
        j.field "index", r.index
        # Which group of a grouped race this row went out in. Absent on every other run.
        j.field "group", r.group if r.group
        # Did the MATCHER accept this row? Always emitted, unlike the exception flags below,
        # because the stored set is not matched-only: `store_fuzz_result` also keeps a row
        # that FAILED — an errored send, a `¦chain` that could not run, a re-send, a retry or
        # a truncated response. Without this bit a "matched and
        # resent" row and an "unmatched, resent" row are the same shape, so an agent reading
        # `fuzz_results` as its findings counted requests the matcher had rejected.
        j.field "matched", r.matched?
        emit_payloads(j, r.payloads, payload_cap)
        j.field "position", r.position
        j.field "status", r.status
        j.field "length", r.length
        j.field "words", r.words
        j.field "lines", r.lines
        j.field "duration_us", r.duration_us
        j.field "error", text(r.error)
        # A declared `¦chain` that could not run on this payload — it went out UNTRANSFORMED.
        # Emitted only when set, so an agent never reads a clean row for a request that sent a
        # different test than asked. `error` stays the network/send failure; this is distinct.
        j.field "chain_error", text(r.chain_error) if r.chain_error
        # The gRPC CALL's outcome, from the response's `grpc-status`/`grpc-message` trailers.
        # `status` above is 200 for EVERY gRPC response, so without these an agent fuzzing an
        # authz bypass read `200` on the granted and the denied calls alike — the result set
        # carried no bit that separated them, and the only recovery was record_history:"all"
        # plus a get_flow per row. Emitted only when the response carried them, so a
        # non-gRPC run's rows are unchanged. `text()`: grpc-message is origin-chosen bytes.
        if gs = r.grpc_status
          j.field "grpc_status", gs
          j.field "grpc_status_name", Proxy::H2::Grpc.status_name(gs)
        end
        j.field "grpc_message", text(r.grpc_message) if r.grpc_message
        # The WebSocket SESSION's outcome, for the same reason the gRPC pair above exists:
        # `status` is 101 for every successful handshake, so a sweep whose payloads all made
        # the origin close with `1008 Policy Violation` was indistinguishable from one it
        # accepted. `ws_frames_in` counts the INBOUND frames gori kept (its own `[gori]`
        # advisory rows excluded) — `length` is those payloads concatenated and cannot tell
        # one long answer from many short ones. Emitted only when the row carried them, so an
        # HTTP run's results are unchanged.
        if fi = r.ws_frames_in
          j.field "ws_frames_in", fi
        end
        if cc = r.ws_close_code
          j.field "ws_close_code", cc
        end
        emit_extracts(j, r, include_sensitive)
        j.field "stop_hit", true if r.stop_hit?
        # This variation's request reached the origin TWICE: the keep-alive pool found its
        # parked socket closed and re-sent (see `Fuzz::Result#retried?`). Emitted only when
        # true — it is an exception, and a `false` on every row would bury the one that is
        # not. This is where an agent reads it; before, a re-send appeared nowhere but the
        # CLI's own connections summary.
        j.field "retried", true if r.retried?
        # The `--retries` config re-sent this variation after a network error — DISTINCT from
        # `retried` above (a keep-alive pool re-send). Emitted only when it happened, with the
        # count, so an agent can tell a POST that finally stuck on try 3 from a clean single send.
        if r.resent?
          j.field "resent", true
          j.field "resent_count", r.resent_count
        end
        # The captured response is SHORT — the origin closed early, the read deadline fired, or
        # gori hit its capture ceiling — so `length`/`words`/`lines` above describe a fragment,
        # not the whole response. Emitted only when it happened (like `chain_error`), with the
        # SAME three-way sentence `CLI::Run.incomplete_reason` gives the Repeater, so an agent
        # never reads one flow's truncation worded two different ways. A live row says itself
        # that the ceiling cut it (`Fuzz::Result#bounded`); a saved one only while it has its
        # body, whose size is then the evidence. A synthetic Repeater::Result carries both across.
        if r.incomplete?
          j.field "incomplete", true
          j.field "incomplete_reason",
            CLI::Run.incomplete_reason(Repeater::Result.new(Bytes.new(0), r.body, nil, r.duration_us,
              bounded: r.bounded), r.timed_out?)
        end
        # Present when record_history recorded this result as a History flow —
        # fetch its full request/response with get_flow (headers redacted).
        j.field "flow_id", flow_id if flow_id
      end

      # `extracted`, then every named extractor (#1592) as `extracts`: `label → value`, "" for a
      # miss, label → ARRAY where two share a label — the `columns` shape `list_history` emits.
      # `extracted` is extractor 0's value, so it is masked exactly when that one is.
      private def self.emit_extracts(j : JSON::Builder, r : Fuzz::Result, include_sensitive : Bool) : Nil
        pairs = r.extract_pairs
        extracted = r.extracted
        extracted = mask_cell(extracted.to_s) if (first = pairs.first?) && mask_extract?(first[0], extracted, include_sensitive)
        j.field "extracted", text(extracted)
        return if pairs.empty?
        cells = pairs.map do |(e, v)|
          {e.label, mask_extract?(e, v, include_sensitive) ? mask_cell(v.to_s) : (v || "")}
        end
        j.field("extracts") { columns_object(j, cells) }
      end

      # The engine keeps a long value cut, and two values that differ past the cut must not share a tag.
      private def self.mask_cell(value : String) : String
        Fuzz::Extractor.cut?(value) ? Redact::PLACEHOLDER : Redact.mask(value)
      end

      # An empty value stays empty, so a miss still reads as a miss (see `row_columns`).
      private def self.mask_extract?(e : Fuzz::Extractor, v : String?, include_sensitive : Bool) : Bool
        !include_sensitive && e.sensitive? && !v.nil? && !v.empty?
      end

      # --- discover / miner findings (MCP `*_results` and `gori run discover|mine --format json`)

      def self.discover_finding(j : JSON::Builder, f : Discover::Finding, flow_id : Int64? = nil) : Nil
        j.object do
          # The captured exchange's row, for `get_flow`. Absent until its batch is flushed (see
          # DISCOVER_PERSIST_INTERVAL), for a finding whose row was not saved (`unsaved_flows`),
          # and on the CLI, which records no flow per finding.
          j.field "flow_id", flow_id if flow_id
          # A crawled URL is built from a page's own `<a href>` and `content_type` is a
          # response header, so both are outside-origin. `Discover::Url.parse` percent-encodes
          # the octets `<= 0x20` / `0x7F` (#394) but nothing above 0x7F, so a high byte reaches
          # here intact.
          j.field "url", text(f.url)
          j.field "method", text(f.method)
          j.field "status", f.status
          j.field "length", f.length
          j.field "content_type", text(f.content_type)
          j.field "source", f.source.label
          j.field "depth", f.depth
          j.field "confidence", f.confidence.round(2)
        end
      end

      def self.mine_finding(j : JSON::Builder, f : Miner::Finding) : Nil
        j.object do
          # name comes from a caller-supplied wordlist FILE (arbitrary bytes on disk).
          j.field "name", text(f.name)
          j.field "location", f.location.label
          j.field "evidence", f.evidence.label
          j.field "confidence", f.confidence.label
          j.field "canary", text(f.canary)
          # Only when it was found with this value and not with a random one.
          j.field "value", text(f.value) if f.value
          j.field "status", f.status
          j.field "delta", f.delta
          # The gRPC CALL's outcome, from the confirming round's `grpc-status`/`grpc-message`
          # trailers — `status` above is 200 for every gRPC response. Emitted only when the
          # response actually carried it, so a non-gRPC run's rows are unchanged.
          if gs = f.grpc_status
            j.field "grpc_status", gs
            j.field "grpc_status_name", Proxy::H2::Grpc.status_name(gs)
          end
          j.field "grpc_message", text(f.grpc_message) if f.grpc_message
        end
      end

      # Permanent fuzz-run metadata. `stored_results` is supplied by the caller so list/get
      # can use the same stable projection.
      def self.saved_fuzz_run(j : JSON::Builder, run : Store::FuzzRunRecord,
                              stored_results : Int64) : Nil
        j.object do
          j.field "id", run.id
          j.field "session_id", run.session_id
          j.field "created_at", run.created_at
          j.field "created_at_iso", Gori.iso_micros(run.created_at)
          j.field "finished_at", run.finished_at
          j.field "finished_at_iso", run.finished_at.try { |t| Gori.iso_micros(t) }
          j.field "target", text(run.target)
          j.field "mode", text(run.mode)
          j.field "total", run.total
          j.field "sent", run.sent
          j.field "matched", run.matched
          # false: no match or filter rule, so every response counts as matched (V60). null: a
          # run saved before this was recorded.
          j.field "match_rules", run.match_rules
          j.field "errors", run.errors
          j.field "status", text(run.status)
          j.field "stored_results", stored_results
          j.field "http2", run.http2? && !run.http3?
          j.field "http3", run.http3?
          j.field "sni", text(run.sni)
          j.field "tls_preset", text(run.tls_preset)
          j.field "websocket", run.websocket?
          j.field "surface", text(run.surface)
          j.field "source_ref", text(run.source_ref)
          j.field "snapshot_version", run.snapshot_version
          j.field "legacy", run.legacy_snapshot?
          # The result-capture policy this archive was written under (issue #1240), and whether
          # it was filtered — so `stored_results` below reading under `sent` is a policy, not a
          # lost run.
          j.field "keep", text(run.keep)
          j.field "filtered", run.filtered?
          # The result this run's `stop_on` tripped on (issue #1270) — its `index`, which is the
          # `result_index` get_fuzz_run takes. Null on every run that did not end
          # `condition_met`, and on one saved before the column: null is "not recorded".
          j.field "stop_index", run.stop_idx
          # The run's named extractors (#1592), as `--extractor` specs in column order — the
          # labels each row's `extracts` is keyed by. Absent on a run that had none.
          if specs = run.extractors
            j.field("extractors") { j.array { Fuzz::Extractor.specs_of(specs).each { |sp| j.string text(sp) } } }
          end
        end
      end

      # Scalar-only saved result. The Store projection behind this overload never selects a
      # retained BLOB, including the indexed result_index path.
      def self.saved_fuzz_result(j : JSON::Builder, row : Store::FuzzResultRecord,
                                 extractors : Array(Fuzz::Extractor)? = nil,
                                 include_sensitive : Bool = false, group_size : Int32? = nil, *,
                                 payload_cap : Int32? = nil) : Nil
        j.object do
          fuzz_result_fields(j, Fuzz::Persistence.result(row, extractors, group_size), nil, include_sensitive,
            payload_cap: payload_cap)
        end
      end

      # Bounded saved content. Prefix bytes and their full nullable SQL lengths travel together,
      # so output caps never require fetching the remainder and X'' remains distinct from NULL.
      def self.saved_fuzz_result(j : JSON::Builder, preview : Store::FuzzResultPreview,
                                 include_sensitive : Bool, body_cap : Int32,
                                 head_cap : Int32, extractors : Array(Fuzz::Extractor)? = nil,
                                 group_size : Int32? = nil, *, payload_cap : Int32? = nil) : Nil
        row = preview.row
        j.object do
          fuzz_result_fields(j, Fuzz::Persistence.result(row, extractors, group_size), nil, include_sensitive,
            payload_cap: payload_cap)
          emit_saved_message(j, "request", row.request, preview.request_size,
            include_sensitive, body_cap, head_cap)
          emit_saved_message(j, "wire", row.wire, preview.wire_size,
            include_sensitive, body_cap, head_cap)
          emit_saved_head(j, "response_head", row.response_head,
            preview.response_head_size, include_sensitive, head_cap)
          # `incomplete` also covers timeout/early close, not only gori's capture cap; the
          # metric projection already names the reason, so do not mislabel every short body
          # as source-truncated here.
          emit_body(j, "response_body", "target", row.response_head, row.response_body,
            false, body_cap, include_sensitive: include_sensitive,
            source_size: preview.response_body_size,
            source_truncated: preview.response_body_truncated?, preserve_empty: true)
          if include_sensitive && (size = preview.response_body_size)
            body = row.response_body || Bytes.empty
            sample_size = {body.size, body_cap}.min
            sample = body[0, sample_size]
            j.field "response_body_raw_base64", Base64.strict_encode(sample)
            j.field "response_body_raw_truncated", sample_size.to_i64 < size
          end
        end
      end

      private def self.emit_saved_head(j : JSON::Builder, field_name : String, head : Bytes?,
                                       full_size : Int64?, include_sensitive : Bool,
                                       head_cap : Int32) : Nil
        unless size = full_size
          j.field field_name, nil
          return
        end
        bytes = head || Bytes.empty
        sample_size = {bytes.size, head_cap}.min
        sample = bytes[0, sample_size]
        truncated = sample_size.to_i64 < size
        j.field field_name, redact_head(text(String.new(sample)), include_sensitive, truncated: truncated)
        if include_sensitive
          j.field "#{field_name}_base64", Base64.strict_encode(sample)
          j.field "#{field_name}_base64_truncated", truncated
        end
        j.field "#{field_name}_size", size
        j.field "#{field_name}_truncated", true if truncated
      end

      private def self.emit_saved_message(j : JSON::Builder, field_name : String, bytes : Bytes?,
                                          full_size : Int64?, include_sensitive : Bool,
                                          body_cap : Int32, head_cap : Int32) : Nil
        unless size = full_size
          j.field field_name, nil
          return
        end
        prefix = bytes || Bytes.empty
        source_truncated = prefix.size.to_i64 < size
        separator = Env.head_body_separator(prefix)
        boundary = separator.try { |(offset, width)| offset + width }
        head_complete = boundary ? boundary <= head_cap : !source_truncated && prefix.size <= head_cap
        head_size = head_complete ? (boundary || prefix.size) : {prefix.size, head_cap}.min
        head = prefix[0, head_size]

        j.field field_name do
          j.object do
            j.field "size", size
            j.field "source_truncated", true if source_truncated
            j.field "head", redact_head(text(String.new(head)), include_sensitive, truncated: !head_complete)
            j.field "head_truncated", true unless head_complete
            if include_sensitive
              j.field "head_base64", Base64.strict_encode(head)
              j.field "head_base64_truncated", true unless head_complete
            end

            if head_complete && boundary
              body = boundary < prefix.size ? prefix[boundary, prefix.size - boundary] : Bytes.empty
              body_size = {size - boundary, 0_i64}.max
              emit_body(j, "body", "client", head, body, false, body_cap,
                include_sensitive: include_sensitive, source_size: body_size,
                source_truncated: body.size.to_i64 < body_size, preserve_empty: true)
            else
              j.field "body", nil
              j.field "body_unavailable", true unless head_complete
            end

            if include_sensitive
              raw_size = {prefix.size, body_cap}.min
              raw = prefix[0, raw_size]
              j.field "raw_base64", Base64.strict_encode(raw)
              j.field "raw_truncated", raw_size.to_i64 < size
            else
              j.field "raw_redacted", true
            end
          end
        end
      end

      # What a SANITIZED projection has to say for itself (#1035): which profile ran, how much
      # it replaced, and — stated rather than implied — what it did not look at. An agent
      # quoting these bytes into a ticket has to be able to tell a body gori sanitized from one
      # nobody has been through, and "0 replaced" is not the same claim as "not sanitized".
      record RedactionNote,
        profile : String,
        bodies : Int32,
        ws_frames : Int32,
        decoded : Bool

      # --- full detail incl. heads + decoded bodies ---------------------------
      def self.flow_detail_json(detail : Store::FlowDetail,
                                ws_msgs : Array(Store::WsMessage) = [] of Store::WsMessage,
                                include_sensitive : Bool = false,
                                body_cap : Int32 = MAX_TEXT, body_omit : Bool = false,
                                redaction : RedactionNote? = nil, body_more : {String, String}? = nil,
                                *, interims : Store::Interims? = nil, ws_total : Int32? = nil,
                                ws_socket_total : Int32? = nil, originals : Array(Original) = [] of Original,
                                reflected : Reflections::Report? = nil) : String
        JSON.build { |j| flow_detail(j, detail, ws_msgs, include_sensitive, body_cap, body_omit, redaction, body_more, interims: interims, ws_total: ws_total, ws_socket_total: ws_socket_total, originals: originals, reflected: reflected) }
      end

      # `body_more` is the {request, response} pointer a display-capped body carries
      # (`emit_body`'s `more`).
      def self.flow_detail(j : JSON::Builder, detail : Store::FlowDetail,
                           ws_msgs : Array(Store::WsMessage) = [] of Store::WsMessage,
                           include_sensitive : Bool = false,
                           body_cap : Int32 = MAX_TEXT, body_omit : Bool = false,
                           redaction : RedactionNote? = nil, body_more : {String, String}? = nil,
                           *, interims : Store::Interims? = nil, ws_total : Int32? = nil,
                           ws_socket_total : Int32? = nil, originals : Array(Original) = [] of Original,
                           reflected : Reflections::Report? = nil) : Nil
        row = detail.row
        j.object do
          j.field "id", row.id
          j.field "created_at", row.created_at
          j.field "created_at_iso", Gori.iso_micros(row.created_at)
          j.field "scheme", text(row.scheme)
          j.field "method", text(row.method)
          j.field "host", text(row.host)
          j.field "port", row.port
          j.field "target", text(row.target)
          j.field "url", text(row.url)
          j.field "http_version", text(detail.http_version)
          j.field "status", row.status
          j.field "state", row.state.label
          j.field "duration_us", row.duration_us
          j.field "content_type", text(row.content_type)
          # The normalised cache signal (#1247), computed from the response head in hand — the
          # same `Gori::CacheStatus` the QL `cache:` field runs in SQL, so `get_flow` and a
          # `cache:hit` query cannot disagree about a flow. An agent chasing web-cache deception
          # reads this to know whether a response was served from a shared cache (`hit`) before
          # it re-requests without a session to confirm. `none` when no cache headers were sent.
          j.field "cache", Gori::CacheStatus.classify(detail.response_head).token
          # `flow_row`'s field, on the DETAIL projection too, and for a sharper reason: this
          # is the call an agent makes to read a flow's BYTES before writing an issue, and
          # without it there is no way to tell a response gori fabricated from a
          # short-circuit rule apart from origin traffic. QL's own `stub:` docs say
          # "`stub:false` is what you want before treating History as evidence"; the list
          # projection said so and the detail one dropped it.
          j.field "short_circuited", row.short_circuited?
          j.field "intercept_edited", row.intercept_edited?
          j.field "rewritten", row.rewritten? # an imported global rule is unnamed: [] then
          j.field "rewritten_by", row.rewritten_by || Store::RuleRef::NONE
          # `flow_row`'s provenance, on the DETAIL projection for the same sharpened reason: an
          # agent about to quote these bytes in an issue has to know whether the request was
          # the target's client's or gori's own — including one this very server sent through
          # `send_request`, which records by default.
          j.field("source") { (k = row.source) ? j.string(k.token) : j.null }
          row.source_surface.try { |sf| j.field "source_surface", sf.token }
          row.source_ref.try { |r| j.field "source_ref", text(r) }
          row.client_tag.try { |t| j.field "client_tag", t }
          # See `flow_row`. On the detail projection this is the one the agent reading BYTES
          # as evidence needs: "Match&Replace was not applied to this head" and "the origin
          # invented this request" are both statements about how much the bytes below can be
          # trusted to be the operator's test case.
          if row.has_advisory?
            j.field("advisory") { j.array { row.each_advisory { |a| j.string text(a) } } }
          end
          j.field "error", text(detail.error)
          j.field "request_head", redact_head_opt(head_text(detail.request_head), include_sensitive)
          emit_head_base64(j, "request_head", detail.request_head, include_sensitive)
          # `source_size` ONLY when the capture cap actually cut: the number an agent needs is
          # "2048 stored of 2,684,354,889", not "2048 of 2048". Without it `wire_truncated`
          # said a cut happened and nothing said how big — the difference between paging the
          # rest (there is none) and re-sending under a larger cap. `FlowDetail` already
          # recovers the wire size by subtracting the head from the row total.
          req_trailers = emit_body(j, "request_body", "client", detail.request_head, detail.request_body,
            detail.request_body_truncated?, body_cap, body_omit, include_sensitive,
            source_size: detail.request_body_truncated? ? detail.request_wire_body_size : nil,
            more: body_more.try(&.[0]))
          emit_interims(j, interims, include_sensitive) if interims
          j.field "response_head", redact_head_opt(head_text(detail.response_head), include_sensitive)
          emit_head_base64(j, "response_head", detail.response_head, include_sensitive)
          emit_redaction_note(j, redaction)
          resp_trailers = emit_body(j, "response_body", "target", detail.response_head, detail.response_body,
            detail.response_body_truncated?, body_cap, body_omit, include_sensitive,
            source_size: detail.response_body_truncated? ? detail.response_wire_body_size : nil,
            more: body_more.try(&.[1]))
          orig_trailers = emit_originals(j, originals, body_cap, body_omit, include_sensitive)
          # Originals, interims, and chunked trailers are header fields this object redacts with
          # the same rule wherever they are emitted. The flag names every one of them (#2106).
          header_heads = [] of Bytes?
          header_heads << detail.request_head << detail.response_head
          originals.each { |_, head, _| header_heads << head }
          if interim = interims
            interim.heads.each { |h| header_heads << h.head }
          end
          emit_sensitive_headers(j,
            header_bytes_redacted?(include_sensitive, header_heads) || req_trailers || resp_trailers || orig_trailers)
          emit_sse_events(j, detail)
          emit_ws_messages(j, ws_msgs, ws_total || ws_msgs.size, ws_socket_total)
          emit_grpc_messages(j, "request_grpc_messages", detail.request_head, detail.request_head,
            detail.request_body, detail.row.target, request: true)
          emit_grpc_messages(j, "response_grpc_messages", detail.request_head, detail.response_head,
            detail.response_body, detail.row.target, request: false)
          emit_connect(j, detail)
          emit_decoded(j, detail, ws_msgs, include_sensitive)
          reflected.try { |r| Reflections.emit_json(j, r) }
        end
      end

      # One side's bytes before Match&Replace or an Intercept edit changed them (#1589):
      # `request`/`response`, the head, and the body when it changed (nil = the stored body is the original).
      alias Original = {String, Bytes, Bytes?}

      # `request_original_head` / `response_original_body` …, present only for a side a rule or an
      # Intercept edit changed, under the same header redaction as the stored heads above.
      def self.emit_originals(j : JSON::Builder, originals : Array(Original), body_cap : Int32,
                              body_omit : Bool, include_sensitive : Bool) : Bool
        trailers_redacted = false
        originals.each do |side, head, body|
          j.field "#{side}_original_head", redact_head_opt(head_text(head), include_sensitive)
          emit_head_base64(j, "#{side}_original_head", head, include_sensitive)
          next unless body
          redacted = emit_body(j, "#{side}_original_body", side == "request" ? "client" : "target", head, body,
            false, body_cap, body_omit, include_sensitive)
          trailers_redacted ||= redacted
        end
        trailers_redacted
      end

      # The interim 1xx responses the origin sent before `response_head` (`Store::Interims`),
      # in wire order — the same `interim` / `interim_omitted` pair `gori run show --format json`
      # emits, present only on a flow that had one, with `relayed: false` on a head the client
      # never received (an HTTP/1.0 client). Each head gets `response_head`'s treatment:
      # a 1xx is a header block like any other and may carry a cookie.
      def self.emit_interims(j : JSON::Builder, interims : Store::Interims, include_sensitive : Bool) : Nil
        j.field "interim" do
          j.array do
            interims.heads.each do |h|
              j.object do
                j.field "status", h.status
                j.field "relayed", h.relayed?
                j.field "head", redact_head_opt(head_text(h.head), include_sensitive)
                emit_head_base64(j, "head", h.head, include_sensitive)
              end
            end
          end
        end
        j.field "interim_omitted", interims.omitted if interims.omitted > 0
      end

      GRPC_MSGS_MAX  =  200 # cap gRPC messages serialised for an LLM client
      GRPC_BYTES_MAX = 8192 # cap the base64 of one compressed/opaque message

      # The gRPC framing view of a message body, mirroring `gori run show --format json`'s
      # `grpc_messages`. MCP had NO gRPC projection at all: an agent got the raw body and had
      # to reframe the 5-byte length prefixes itself, and a FRAMING FAILURE — a length prefix
      # claiming more than arrived, the standard gRPC parser test — was invisible on the one
      # surface that cannot look at the wire.
      #
      # `Grpc.scan`, not `Grpc.messages`: the residual is the whole point. `messages` throws
      # it away, so a deliberately-wrong prefix rendered as "no messages", which reads
      # identically to "this flow is not gRPC".
      #
      # `target`/`request` opt into the `.proto` lens (#823): when the project has a
      # descriptor set loaded, the flow's `/package.Service/Method` names the message type
      # and each payload carries a `schema` object BESIDE its raw `protobuf` tree. An agent
      # reading this gets `user.role = "ROLE_ADMIN"` and the octets that back it, in one
      # object — and with no schema loaded, exactly what it got before.
      #
      # A Connect call (#1632) is deframed here too: a stream's envelope, or a unary protobuf
      # body as its one message — `request_head` is what names a unary call.
      #
      # `gori run show` calls this too (`label_origin: false`, no message or byte cap). The
      # caps and the `origin` label are the agent reply; the frames, the schema lens and the
      # framing sentence are one projection, which is how the two surfaces stopped describing
      # one body differently.
      def self.emit_grpc_messages(j : JSON::Builder, field_name : String, request_head : Bytes?,
                                  head : Bytes?, body : Bytes?,
                                  target : String? = nil, request : Bool = true, *,
                                  label_origin : Bool = true,
                                  message_limit : Int32? = GRPC_MSGS_MAX,
                                  bytes_cap : Int32? = GRPC_BYTES_MAX) : Nil
        return if head.nil? || body.nil? || body.empty?
        ct = MediaType.of(head)
        # `scan_wire` underneath: grpc-web-text carries the frames base64-encoded, and any body
        # may sit under a `Content-Encoding` — scanning the raw bytes finds a length prefix
        # built out of base64 or gzip octets, and an agent would be told a gRPC call had no
        # messages.
        msgs, residual = Proxy::H2::Grpc.scan_call(request_head, head, body) || return
        return if msgs.empty? && residual == 0
        binding = Protobuf::Schemas.resolve(target, request: request) unless msgs.first?.try(&.json)
        shown = message_limit ? msgs.first(message_limit) : msgs
        j.field field_name do
          j.object do
            # As `emit_body` labels it (#1586). `gori run show` leaves it off: the request and
            # response objects already say which side a body is.
            j.field "origin", request ? "client" : "target" if label_origin
            j.field "count", msgs.size
            if b = binding
              j.field "schema_method", b.method.path
              j.field "schema_message", b.type.full_name
            end
            if residual > 0
              j.field "residual_bytes", residual
              # ONE author for the sentence (`Grpc.framing_error`). `gori run show` emits it
              # from this method, so the two surfaces describe one body the same way.
              j.field "framing_error", Proxy::H2::Grpc.framing_error(residual)
            end
            # The CALL's outcome when grpc-web put it in this body. Native gRPC ends in HTTP/2
            # trailers, which reach the agent in this flow's response headers; grpc-web has
            # none, so without this an agent could only get it by hand-parsing a trailer frame's
            # `headers` map — and the HTTP status is 200 for a denial as much as for a grant.
            encoding = Proxy::H2::Grpc.encoding(head)
            plains = Proxy::H2::Grpc.payloads(shown, encoding)
            gs, gm = Proxy::H2::Grpc.trailer_status(ct, msgs, encoding, plains)
            if gs
              j.field "grpc_status", gs
              j.field "grpc_status_name", Proxy::H2::Grpc.status_name(gs)
              j.field "grpc_message", text(gm) if gm
            end
            j.field "truncated", true if message_limit && msgs.size > message_limit
            # One output budget for the whole body, not one per message (`Protobuf::JsonBudget`).
            budget = Protobuf::JsonBudget.new
            j.field "messages" do
              j.array do
                shown.each_with_index do |m, i|
                  plain = plains[i]
                  j.object do
                    j.field "index", i
                    j.field "compressed", m.compressed
                    j.field "trailer", m.trailer
                    j.field "size", m.data.size
                    j.field "end_stream", true if m.end_stream
                    # The codec a compressed message was inflated with, and what it inflated to
                    # (#1629) — the same projection the TUI and `gori run history show` make.
                    if m.compressed
                      j.field "encoding", encoding if encoding
                      j.field "inflated_size", plain.size if plain.is_a?(Bytes)
                    end
                    if plain.is_a?(String)
                      j.field "note", "compressed #{m.trailer ? "trailer" : "payload"} — #{plain}"
                      emit_grpc_bytes(j, m.data, bytes_cap)
                    elsif m.trailer
                      # grpc-web TRAILER frame: ASCII headers, not protobuf — and for gRPC the
                      # trailer IS the call's real status.
                      j.field "headers" do
                        j.object do
                          Proxy::H2::Grpc.trailer_headers(plain).each { |k, v| j.field k, text(v) }
                        end
                      end
                    elsif m.json
                      # A JSON message or Connect end-stream message.
                      emit_connect_json(j, plain)
                    else
                      decoded = Protobuf.decode(plain)
                      j.field "protobuf" { decoded.to_json(j, budget) }
                      if b = binding
                        j.field("schema") { Protobuf::Lens.emit_json(j, decoded, b.schema, b.type) }
                      end
                    end
                  end
                end
              end
            end
          end
        end
      end

      # A Connect call (#1632) and its outcome: `code`/`message` when it failed, from a unary
      # error body or a stream's end-stream message. Like grpc-web's in-body status, it is the
      # one fact that separates a denied call from a granted one — and for unary Connect,
      # only the request's `connect-protocol-version` says the flow is an RPC at all.
      # `gori run show` calls this method, so the two surfaces share one object.
      def self.emit_connect(j : JSON::Builder, detail : Store::FlowDetail) : Nil
        return unless Proxy::H2::Connect.call?(detail.request_head)
        j.field "connect" do
          j.object do
            streaming = Proxy::H2::Connect.streaming?(MediaType.of(detail.request_head))
            j.field "streaming", streaming
            # A stream cut before its end-stream message has no outcome — and must not read as
            # one that ended cleanly. false too for one answered with no stream at all.
            if streaming
              j.field "end_stream", !!Proxy::H2::Connect.end_stream?(detail.response_head, detail.response_body)
            end
            if o = Proxy::H2::Connect.outcome(detail.request_head, detail.row.status,
                 detail.response_head, detail.response_body)
              j.field "code", text(o.code)
              j.field "message", text(o.message) if o.message
            end
          end
        end
      end

      # `cap` nil emits every byte and no `bytes_truncated` (`gori run show`). A cap is the
      # agent reply: the base64 stops at `cap` and says so.
      private def self.emit_grpc_bytes(j : JSON::Builder, data : Bytes, cap : Int32?) : Nil
        if cap && data.size > cap
          j.field "bytes", Base64.strict_encode(data[0, cap])
          j.field "bytes_truncated", true
        else
          j.field "bytes", Base64.strict_encode(data)
        end
      end

      WS_MSGS_MAX    =  500 # cap WS messages serialised for an LLM client
      WS_PAYLOAD_MAX = 4096 # cap each text frame's payload (chars)

      # A WebSocket flow (status 101) carries a separate message log the heads/bodies
      # don't show. Mirror the `gori run show` WS pane, bounded for LLM use: text
      # frames inline their (clipped) payload, binary frames report a size only.
      # `count` is the true total — `total`, for a caller that read only the head of the log —
      # and `messages` is the first WS_MSGS_MAX of them.
      #
      # `socket_total` is every message on the socket when the caller narrowed the log:
      # `count` is then the MATCHED total and `ws_total` the socket's, so a short list is never
      # mistaken for the whole transcript — and a query that matched nothing still says so, even
      # on a flow with no socket at all (`0 of 0`).
      # An injected frame's bytes are the operator's, not the client's (#1630).
      private def self.emit_ws_origin(j : JSON::Builder, m : Store::WsMessage) : Nil
        return j.field("origin", Repeater::WsSession.origin(m.direction)) unless m.injected?
        j.field "origin", Store::WsMessage::ORIGIN_GORI
        j.field "injected", true
      end

      def self.emit_ws_messages(j : JSON::Builder, msgs : Array(Store::WsMessage), total : Int32 = msgs.size,
                                socket_total : Int32? = nil) : Nil
        return if msgs.empty? && socket_total.nil?
        j.field "ws_messages" do
          j.object do
            j.field "count", total
            socket_total.try { |n| j.field "ws_total", n }
            j.field "truncated", total > WS_MSGS_MAX
            j.field "messages" do
              j.array do
                msgs.first(WS_MSGS_MAX).each do |m|
                  j.object do
                    j.field "direction", m.direction
                    j.field "opcode", m.opcode
                    j.field "type", Repeater::WsSession.frame_type(m.opcode)
                    emit_ws_origin(j, m)
                    j.field "at", m.created_at
                    j.field "at_iso", Gori.iso_micros(m.created_at)
                    # The V7 shape (FIN / RSV / masked / frame count) and a CLOSE's code and
                    # reason. `gori run show --format json` has emitted these since the shape
                    # existed; MCP did not, so the agent surface was the one place a captured
                    # RSV1 frame, an unmasked client frame, or a close code was invisible —
                    # and a close code is the most diagnostic thing a failed WebSocket test
                    # produces. The MODEL's own emitter, so the two projections cannot drift —
                    # and, unlike the `CLI::Output` call this replaced, without MCP depending on
                    # the CLI surface (see `WsMessage#emit_shape_json`).
                    m.emit_shape_json(j)
                    emit_ws_payload(j, m)
                  end
                end
              end
            end
          end
        end
      end

      private def self.emit_ws_payload(j : JSON::Builder, m : Store::WsMessage) : Nil
        bytes = m.payload
        if m.text?
          # Four bytes cover any one character, even when invalid bytes
          # become replacements. One more byte proves a tail exists.
          sample = bytes[0, Math.min(bytes.size, WS_PAYLOAD_MAX * 4 + 1)]
          valid = Utf8.valid?(sample)
          text = valid ? String.new(sample) : Utf8.scrub(sample)
          clipped = text.size > WS_PAYLOAD_MAX
          j.field "text", clipped ? text[0, WS_PAYLOAD_MAX] : text
          j.field "text_truncated", true if clipped
          return if valid && !clipped
          # Scrubbing can hide distinct invalid octets (§8.1). As with a
          # clipped preview, retain the original bytes up to the raw cap.
          j.field "text_lossy", true
        else
          j.field "binary", true
          j.field "size", bytes.size
        end
        cut = bytes.size > MAX_B64
        j.field "base64", Base64.strict_encode(cut ? bytes[0, MAX_B64] : bytes)
        j.field "base64_truncated", true if cut
      end

      DECODE_TEXT_MAX = 16384 # cap each decoded text field serialised for an LLM client

      # Decoded-protocol projections (SAML / JWT / GraphQL / form params), bounded for
      # LLM use. Shares one emitter with `gori run show --format json` (DecodedView) so
      # the two surfaces never diverge; here every side is scanned and clipped.
      #
      # The decoders read the heads the redacted `request_head`/`response_head` above were
      # cut from, so they get the same redaction: a JWT decoded out of `Authorization:` or a
      # `Cookie:` is that header's value, and decoding is not redaction any more than base64
      # is (`emit_head_base64`). A token in the target or a body still decodes, as it is
      # still shown.
      def self.emit_decoded(j : JSON::Builder, detail : Store::FlowDetail,
                            ws_msgs : Array(Store::WsMessage) = [] of Store::WsMessage,
                            include_sensitive : Bool = false) : Nil
        DecodedView.emit_json(j, target: detail.row.target,
          req_head: redact_head_bytes(detail.request_head, include_sensitive),
          req_body: detail.request_body,
          resp_head: redact_head_bytes(detail.response_head, include_sensitive),
          resp_body: detail.response_body,
          clip: DECODE_TEXT_MAX, ws_messages: ws_msgs)
      end

      # `redact_head` over a head's octets, octets back: every byte but a sensitive value's
      # survives as captured, so a decoder reading the result sees the head it would have.
      def self.redact_head_bytes(head : Bytes?, include_sensitive : Bool) : Bytes?
        return head if include_sensitive || head.nil?
        redact_head(String.new(head), false).to_slice
      end

      SSE_EVENTS_MAX =  500 # cap events serialised for an LLM client
      SSE_DATA_MAX   = 4096 # cap each event's data (chars)

      # The stored event can be several MiB. Stop at the display limit,
      # counting malformed sequences as the same replacements as String#scrub.
      private def self.event_preview(raw : String) : {String, Bool}
        return {Utf8.subject(raw), false} if raw.bytesize <= SSE_DATA_MAX
        # A complete ASCII prefix already contains one scalar per byte.
        # The suffix can be malformed without changing this boundary.
        if raw.byte_at(0) < 0x80 && AsciiBytes.ascii_only?(raw.to_slice[0, SSE_DATA_MAX])
          return {raw.byte_slice(0, SSE_DATA_MAX), true}
        end
        reader = Char::Reader.new(raw)
        SSE_DATA_MAX.times do
          return {Utf8.subject(raw), false} unless reader.has_next?
          reader.next_char
        end
        {Utf8.text(raw.to_slice[0, reader.pos]), reader.pos < raw.bytesize}
      end

      # When the response is a text/event-stream, emit a parsed `sse_events` array
      # (a derived view over the decoded body — no table). Bounded for LLM use.
      def self.emit_sse_events(j : JSON::Builder, detail : Store::FlowDetail) : Nil
        # Four bytes per scalar suffice for the character preview. Bound
        # each event before copying and scrubbing a potentially huge value.
        window = Sse.response_window(detail.response_head, detail.response_body,
          limit: SSE_EVENTS_MAX, max_data_bytes: 4 * SSE_DATA_MAX)
        return if window.total == 0
        j.field "sse_events" do
          j.object do
            j.field "count", window.total
            j.field "truncated", window.total > window.events.size
            j.field "events" do
              j.array do
                window.events.each_with_index do |e, i|
                  j.object do
                    j.field "type", text(e.type)
                    j.field "id", text(e.id)
                    j.field "retry", e.retry
                    # Arrival after the first event, when the capture timed it (#1631).
                    Sse.offset_ms(detail.event_times, i).try { |ms| j.field "t_ms", ms }
                    j.field "origin", "target" # the response's events, as `emit_body` labels it (#1586)
                    data, cut = event_preview(e.data)
                    j.field "data", data
                    j.field "data_truncated", true if cut || e.data_truncated
                  end
                end
              end
            end
          end
        end
      end

      # --- rewriter and colour rules --------------------------------------------

      # What installing a preset answers, as MCP `create_rule_from_preset` and
      # `gori run rewriter preset add --format json` both print it (#1682).
      def self.preset_install(preset : RulePresets::Preset, scope : Store::RuleScope, enabled : Bool,
                              ids : Array(Int64)) : String
        JSON.build do |j|
          j.object do
            j.field "preset", preset.key
            j.field "name", preset.name
            j.field "scope", scope.label
            j.field "enabled", enabled
            j.field "created", ids.size
            j.field "ids" { j.array { ids.each { |id| j.number id } } }
          end
        end
      end

      # One Match & Replace rule, as MCP `list_rules` and `gori run rewriter --format json` both
      # print it. `enabled` is the EFFECTIVE state in this project; `default_enabled` and
      # `overridden` only appear for a global rule, where the library's own default may differ
      # (this project overrode it), so a caller can tell "off everywhere" from "off in this
      # engagement". A project rule has one state, and printing two fields for it would invite
      # the reader to look for a difference that cannot exist.
      #
      # MCP masks a credential header's value unless asked (`mask_rule_text`): this list is what an
      # agent reads first. `gori run rewriter` prints the operator's own rules back to them whole.
      def self.match_rule(j : JSON::Builder, r : Store::MatchRule, include_sensitive : Bool) : Nil
        pattern, replacement = include_sensitive ? {r.pattern, r.replacement} : mask_rule_text(r)
        j.object do
          j.field "id", r.id
          j.field "scope", r.scope.label
          j.field "enabled", r.enabled?
          j.field "inert", r.inert?
          if reason = r.inert_reason
            j.field "inert_reason", reason
          end
          if r.global?
            j.field "overridden", r.overridden?
            j.field "default_enabled", Settings.rewriter_rules.find { |g| g.id == r.id }.try(&.enabled)
          end
          j.field "name", r.name
          j.field "target", r.target_label
          j.field "part", r.part_label
          j.field "op", r.op_label
          j.field "match", r.match_kind_label
          j.field "host", r.host
          j.field "pattern", pattern
          j.field "replacement", replacement
          j.field "body_file", r.body_file
          RuleStub.respond_json_fields(j, r)
        end
      end

      # A rule's {pattern, replacement} with credential header values as `[REDACTED]`. A header
      # op names the header in its pattern; a stub's replacement is a response, a replace rule's
      # any lines. A regex pattern is left alone: it describes a value rather than holding one.
      def self.mask_rule_text(r : Store::MatchRule) : {String, String}
        case r.op
        when .header?
          masked = Redact.sensitive_header?(r.pattern) && !r.replacement.empty? && !env_reference?(r.replacement)
          {r.pattern, masked ? Redact.redacted_value(r.pattern, r.replacement) : r.replacement}
        when .short_circuit?
          {r.pattern, redact_head(r.replacement, false)}
        when .replace?
          {r.match_kind.literal? ? redact_message_lines(r.pattern, false) : r.pattern,
           redact_message_lines(r.replacement, false)}
        else
          {r.pattern, r.replacement}
        end
      end

      # `$ENV.TOKEN` or `Bearer $BIND.SID`: the name of a credential, which an agent needs to tell
      # where the value comes from. Not under the bare grammar, where `$ecret` is a password too.
      private def self.env_reference?(value : String) : Bool
        return false unless Settings.env_syntax.namespaced?
        name = value.strip.sub(/\A(?:Basic|Bearer|Token)[ \t]+/i, "")
        Env.regions(name).any? { |r| r.start == 0 && r.stop == name.size }
      end

      # One colour rule, as MCP `list_color_rules` and `gori run colormarker --format json` both
      # print it; `enabled` / `overridden` / `default_enabled` as in `match_rule` above.
      def self.color_rule(j : JSON::Builder, r : Store::ColorRule) : Nil
        j.object do
          j.field "id", r.id
          j.field "scope", r.scope.label
          j.field "enabled", r.enabled?
          if r.global?
            j.field "overridden", r.overridden?
            j.field "default_enabled", Settings.colormarker_rules.find { |g| g.id == r.id }.try(&.enabled)
          end
          j.field "name", r.name
          # "when", the same key settings.json writes and the MCP tools accept — one vocabulary
          # across all three surfaces.
          j.field "when", r.match_filter
          j.field "color", r.color
          j.field "style", r.style.label
        end
      end

      # --- extract rules (#501) ------------------------------------------------

      # One extract rule, as MCP `list_extract_rules` and `gori run rewriter extract --format
      # json` both print it. `when`, not `match_filter`: the field mirrors the CLI flag
      # (`--when`) and the MCP argument of the same name, which is what a caller has in front
      # of them.
      # `bound`: whether the process answering holds a value for it, nil where that says nothing
      # (a CLI listing, whose process observed no response).
      def self.extract_rule(j : JSON::Builder, r : Store::ExtractRule, bound : Bool? = nil) : Nil
        j.object do
          j.field "id", r.id
          j.field "enabled", r.enabled?
          j.field "name", r.name
          j.field "when", r.match_filter
          j.field "host", r.host
          j.field "kind", r.kind.label
          j.field "selector", r.selector
          j.field "pos_start", r.pos_start
          j.field "pos_end", r.pos_end
          j.field "bound", bound unless bound.nil?
        end
      end

      # --- frozen evidence (#1038) --------------------------------------------

      # One DOM event (`gori run dom`, `list_dom_events`). Every text in it is the page's own.
      def self.dom_event(j : JSON::Builder, e : Store::DomEvent) : Nil
        j.field "id", e.id
        j.field "kind", e.kind.label
        j.field "host", e.host
        j.field "page", e.page
        j.field "page_url", e.page_url
        if e.kind.sink?
          j.field "sink", e.name
          j.field "from", e.source.presence
          j.field "value", e.value
          j.field "value_size", e.value_size
        else
          j.field "origin_check", e.name
          j.field "handler", e.value
          j.field "last_origin", e.origin.presence
          j.field "last_message", e.message.presence
        end
        j.field "at", e.location.presence
        j.field "hits", e.hits
        j.field "first_seen_iso", Gori.iso_micros(e.first_at)
        j.field "last_seen_iso", Gori.iso_micros(e.last_at)
      end

      # The event with its call stack and the captured flows it leads to.
      def self.dom_event_detail(j : JSON::Builder, e : Store::DomEvent, page_flow : Int64?, script_flow : Int64?) : Nil
        dom_event(j, e)
        j.field "stack" do
          j.array { e.frames.each { |f| j.object { j.field "function", f.function.presence; j.field "url", f.url; j.field "line", f.line; j.field "column", f.column } } }
        end
        j.field "page_flow_id", page_flow
        j.field "script_flow_id", script_flow
      end

      # --- Steps scenarios ----------------------------------------------------

      def self.steps_scenario(j : JSON::Builder, store : Store, s : Store::StepsScenario) : Nil
        j.field "id", s.id
        j.field "name", s.name
        j.field "steps", store.steps_items(s.id).size
        j.field "variants", store.steps_variants(s.id).size
        store.steps_runs(s.id, 1).first?.try { |r| j.field("last_run") { j.object { steps_run(j, r) } } }
      end

      def self.steps_run(j : JSON::Builder, r : Store::StepsRun) : Nil
        j.field "run_id", r.id
        j.field "started_at_iso", Gori.iso_micros(r.started_at)
        j.field "duration_us", {r.finished_at - r.started_at, 0_i64}.max
        j.field "surface", r.surface
        j.field "requests", r.requests
        r.note.try { |n| j.field "note", n }
      end

      # A scenario with its variants, and each one's newest results (`gori run steps show`,
      # `get_steps`). An answer equal to the normal run's is its status alone.
      def self.steps_grid(j : JSON::Builder, grid : Gori::Steps::Grid, matcher : Redact::Matcher?) : Nil
        plan = grid.plan
        j.field "id", plan.scenario.id
        j.field "name", plan.scenario.name
        plan.problem.try { |why| j.field "problem", why }
        j.field("steps") { j.array { plan.steps.each { |s| j.object { steps_step(j, grid, s) } } } }
        j.field("variants") do
          j.array { grid.columns.each { |c| j.object { steps_column(j, grid, c, matcher) } unless c.base? } }
        end
        base = grid.columns.first
        j.field("normal_run") { j.object { steps_results(j, grid, base, matcher) } } if base.run
        j.field "run_sends", plan.confirm_note
      end

      private def self.steps_step(j : JSON::Builder, grid : Gori::Steps::Grid, s : Gori::Steps::Step) : Nil
        j.field "position", s.item.position
        j.field "name", s.label
        j.field "repeater_id", s.item.repeater_id
        j.field "method", s.method
        j.field "url", s.url
        s.problem.try { |why| j.field "problem", why }
        j.field "sets", grid.sets(s.id) unless grid.sets(s.id).empty?
        j.field "not_compared", grid.ignored(s.id) unless grid.ignored(s.id).empty?
      end

      private def self.steps_column(j : JSON::Builder, grid : Gori::Steps::Grid, c : Gori::Steps::Grid::Column, matcher : Redact::Matcher?) : Nil
        j.field "variant_id", c.id
        j.field "name", c.label
        c.problem.try { |why| j.field "problem", why }
        steps_results(j, grid, c, matcher) if c.run
      end

      private def self.steps_results(j : JSON::Builder, grid : Gori::Steps::Grid, c : Gori::Steps::Grid::Column, matcher : Redact::Matcher?) : Nil
        c.run.try { |r| j.field("run") { j.object { steps_run(j, r) } } }
        j.field "steps_changed_since_run", true if grid.stale?(c)
        j.field("results") do
          j.array do
            grid.plan.steps.each do |s|
              c.cells(s.id).each { |cell| j.object { steps_cell(j, s, matcher ? Gori::Steps.redact(cell, matcher) : cell, c.run.try(&.note)) } }
            end
          end
        end
      end

      private def self.steps_cell(j : JSON::Builder, s : Gori::Steps::Step, cell : Store::StepsCell, run_note : String?) : Nil
        j.field "step", s.item.position
        j.field "repeat", cell.nth if cell.times > 1
        cell.slot.try { |slot| j.field "slot", slot }
        j.field "outcome", cell.outcome.label unless cell.outcome.sent?
        cell.status.try { |code| j.field "status", code }
        j.field "differs", true if cell.changed > 0
        j.field("changes") { j.array { cell.changes.each { |ch| steps_change(j, ch) } } } unless cell.changes.empty?
        j.field "changes_total", cell.changed if cell.changed > cell.changes.size
        # Why the run ended is on the run, not once more on every step it did not get to.
        cell.detail.try { |d| j.field "detail", d unless d == run_note }
        cell.flow_id.try { |id| j.field "flow_id", id }
      end

      private def self.steps_change(j : JSON::Builder, ch : Gori::Steps::Change) : Nil
        j.object do
          j.field "at", ch.key unless ch.key.empty?
          j.field "normal", ch.was
          j.field "variant", ch.now
        end
      end

      def self.steps_filed(j : JSON::Builder, f : Gori::Steps::Finding::Filed) : Nil
        j.field "issue_id", f.issue
        j.field "title", f.title
        j.field "retest_steps", f.steps
        j.field "expects", f.expect unless f.no_retest
        f.no_retest.try { |why| j.field "no_retest", why }
        f.problem.try { |why| j.field "problem", why }
      end

      # One frozen copy's provenance — `Issues::Export.evidence_fields`, the object every
      # surface emits, plus the ISO spelling of the freeze time that every MCP timestamp gets.
      def self.evidence_meta(j : JSON::Builder, m : Store::IssueEvidenceMeta) : Nil
        Issues::Export.evidence_fields(j, m)
        j.field "frozen_at_iso", Gori.iso_micros(m.created_at)
      end

      # The copy with its bytes, shaped like `flow_detail`: heads redacted unless
      # `include_sensitive` (and flagged so, as `flow_detail` flags them), bodies through
      # `emit_body` (decoded, capped, base64 for binary). The hashes are over the STORED
      # bytes — the wire form for a flow, the tab's saved request for a Repeater — so a reader
      # that wants to verify them asks for `include_sensitive` and the raw head; a redacted
      # head cannot hash to them, and the field says so rather than leaving the reader to
      # discover it.
      def self.evidence_json(ev : Store::IssueEvidence, include_sensitive : Bool,
                             body_cap : Int32 = MAX_TEXT, body_omit : Bool = false,
                             redaction : RedactionNote? = nil) : String
        m = ev.meta
        JSON.build do |j|
          j.object do
            evidence_meta(j, m)
            j.field "hashes_cover", "the stored bytes (head + body) — a flow's wire form, a Repeater tab's saved request; a redacted head or body does not reproduce them"
            emit_redaction_note(j, redaction)
            j.field "request_head", redact_head_opt(head_text(ev.request_head), include_sensitive)
            emit_head_base64(j, "request_head", ev.request_head, include_sensitive)
            req_trailers = emit_body(j, "request_body", "client", ev.request_head, ev.request_body, m.request_truncated?,
              body_cap, body_omit, include_sensitive)
            j.field "response_head", redact_head_opt(head_text(ev.response_head), include_sensitive)
            emit_head_base64(j, "response_head", ev.response_head, include_sensitive)
            resp_trailers = emit_body(j, "response_body", "target", ev.response_head, ev.response_body, m.response_truncated?,
              body_cap, body_omit, include_sensitive)
            emit_sensitive_headers(j,
              header_bytes_redacted?(include_sensitive, [ev.request_head, ev.response_head]) || req_trailers || resp_trailers)
          end
        end
      end

      # --- issue retest (#1036) -----------------------------------------------
      #
      # Four shapes, shared by MCP and `gori run retest --format=json` so the two cannot
      # drift: a CONFIGURED step (resolved against the project as it is now), a RUN summary,
      # one stored RESULT row, and one just-produced result. Every captured string goes
      # through `Issues::Export.one_line` for the reason `issue` below states — an unscrubbed
      # wire byte breaks the whole JSON-RPC line's UTF-8 validity, not merely its display.

      # One configured step plus what it WILL send: the method and URL resolved from its
      # Repeater session, and `missing` when it cannot run at all. The resolved half is the
      # point — a caller that only saw `{role, ref_id}` could not tell a step that will POST
      # from one that will GET, which is exactly what it has to confirm before a run.
      def self.retest_planned(j : JSON::Builder, pl : Retest::Planned) : Nil
        s = pl.step
        j.field "id", s.id
        j.field "issue_id", s.issue_id
        j.field "position", s.position
        j.field "role", s.role.label
        j.field "ref_kind", s.ref_kind.label
        j.field "ref_id", s.target_id
        # The step's session was deleted: it refuses as missing until it is removed and
        # re-added, and `ref_id` is the id it had, not one that resolves (#1160).
        j.field "ref_deleted", s.detached?
        j.field "label", Issues::Export.one_line(pl.label)
        j.field "method", pl.method
        j.field "url", Issues::Export.one_line(pl.url)
        j.field "assertion", s.assertion
        j.field "expected", pl.assertion.describe
        j.field "state_changing", pl.runnable? && pl.state_changing?
        j.field "runnable", pl.runnable?
        pl.missing.try { |m| j.field "unrunnable_reason", Issues::Export.one_line(m) }
        j.field "created_at", s.created_at
        j.field "created_at_iso", Gori.iso_micros(s.created_at)
        j.field "updated_at", s.updated_at
      end

      def self.retest_tally(j : JSON::Builder, t : Retest::Tally) : Nil
        j.field "total", t.total
        j.field "passed", t.passed
        j.field "failed", t.failed
        j.field "inconclusive", t.inconclusive
        j.field "errored", t.errored
        j.field "blocked", t.blocked
        j.field "skipped", t.skipped
      end

      def self.retest_run(j : JSON::Builder, r : Store::RetestRun) : Nil
        j.field "run_id", r.id
        j.field "issue_id", r.issue_id
        j.field "verdict", r.verdict.label
        j.field "surface", r.surface
        j.field "started_at", r.started_at
        j.field "started_at_iso", Gori.iso_micros(r.started_at)
        j.field "finished_at", r.finished_at
        j.field "duration_us", r.duration_us
        retest_tally(j, Retest::Tally.new(r.total, r.passed, r.failed, r.inconclusive,
          r.errored, r.blocked, r.skipped))
        r.note.try { |n| j.field "note", Issues::Export.one_line(n) }
      end

      # A STORED result row. `label`/`method`/`url` are the copies taken at run time, never
      # re-resolved — see `Store::RetestRunStep`.
      def self.retest_run_step(j : JSON::Builder, s : Store::RetestRunStep) : Nil
        j.field "position", s.position
        j.field "role", s.role.label
        j.field "ref_kind", s.ref_kind.label
        j.field "ref_id", s.ref_id
        j.field "label", Issues::Export.one_line(s.label)
        j.field "method", s.method
        j.field "url", Issues::Export.one_line(s.url)
        j.field "assertion", s.assertion
        j.field "outcome", s.outcome.label
        j.field "detail", Issues::Export.one_line(s.detail)
        j.field "status", s.status
        j.field "duration_us", s.duration_us
        j.field "bytes", s.bytes
        # The History row THIS send wrote (`src:retest`). It is how a result row opens the
        # exact response it reported, months after the Repeater tab moved on.
        j.field "flow_id", s.flow_id
      end

      # A result the run just produced — the same fields, off the in-memory shape, so a
      # `run_retest` reply and a later `get_retest_run` read alike.
      def self.retest_step_result(j : JSON::Builder, r : Retest::StepResult) : Nil
        pl = r.planned
        s = pl.step
        j.field "step_id", s.id
        j.field "position", s.position
        j.field "role", s.role.label
        j.field "ref_kind", s.ref_kind.label
        j.field "ref_id", s.target_id
        j.field "label", Issues::Export.one_line(pl.label)
        j.field "method", pl.method
        j.field "url", Issues::Export.one_line(pl.url)
        j.field "assertion", s.assertion
        j.field "expected", pl.assertion.describe
        j.field "outcome", r.outcome.label
        j.field "detail", Issues::Export.one_line(r.detail)
        j.field "status", r.observation.status
        j.field "duration_us", r.observation.duration_us
        j.field "bytes", r.observation.bytes
        j.field "flow_id", r.observation.flow_id
      end

      # --- issues -----------------------------------------------------------
      # Count characters the same way String#scrub does, including one replacement per
      # malformed byte. Stop at the preview boundary even on a very long single line.
      # String#size and String#byte_slice can both count the whole original string.
      private def self.emit_issue_notes(j : JSON::Builder, notes : String, cap : Int32?) : Nil
        if cap && notes.bytesize > cap
          reader = Char::Reader.new(notes)
          cap.times do
            break unless reader.has_next?
            reader.next_char
          end
          if reader.has_next?
            j.field "notes", Utf8.text(notes.to_slice[0, reader.pos])
            j.field "notes_truncated", true
            return
          end
        end
        j.field "notes", Utf8.subject(notes)
      end

      # `retest` is OPT-IN and off by default, because it costs two more per-row store reads
      # and `list_issues` serializes a page of up to 500 issues through here. `get_issue` —
      # the "read one finding" call the field's own argument is about — passes true; the
      # listing does not, and an agent that wants the check for a row calls
      # `list_retest_steps` for it. Same split `body_mode` makes between a listing and a
      # detail: a per-row read belongs on the call that asked for one row.
      #
      # `items_cap` bounds `links` and `evidence` alike: an issue can carry hundreds of either,
      # and one such row was a 567 KB reply. A cut array says `<name>_total` and
      # `<name>_truncated`; list_links / list_evidence page the whole set.
      def self.issue(j : JSON::Builder, f : Store::Issue, store : Store? = nil, *,
                     retest : Bool = false, notes_preview : Int32? = nil, items_cap : Int32? = nil) : Nil
        j.object do
          j.field "id", f.id
          j.field "created_at", f.created_at
          j.field "created_at_iso", Gori.iso_micros(f.created_at)
          j.field "updated_at", f.updated_at
          j.field "updated_at_iso", Gori.iso_micros(f.updated_at)
          # title/host/notes: same captured-data-can-be-invalid-UTF-8 gap `Issues::Export.json`
          # has (this IS that same JSON shape, just wrapped in a JSON-RPC tool response) — an
          # unscrubbed raw byte here breaks the whole response line's UTF-8 validity, a real
          # protocol violation an MCP client could choke on, not merely a display glitch.
          j.field "title", Issues::Export.one_line(f.title)
          j.field "severity", f.severity.label
          j.field "status", f.status.label
          j.field "cvss", f.cvss.try { |c| Issues::Export.one_line(c) }
          j.field "cvss_score", f.cvss_score
          j.field "host", f.host.try { |h| Issues::Export.one_line(h).presence } # blank → null, as Export.json (#1778)
          # The flow the issue was filed from — and the FIRST entry of `links` below, which is
          # where an agent reads everything backing the issue. Kept as its own field for
          # compatibility (`create_issue(flow_id:)` writes it, SARIF's webRequest reads it);
          # it never names a flow `links` does not also carry.
          j.field "flow_id", f.flow_id
          # Multi-line by design. Lists preview the write-up and get_issue serves it whole.
          emit_issue_notes(j, f.notes, notes_preview)
          links = 0
          j.field("links") { j.array { links = Issues::Export.append_links_json(j, f, store, items_cap) } }
          emit_items_cut(j, "links", links, items_cap)
          # Frozen copies (#1038): provenance and hashes only, like the export — an agent that
          # wants the bytes reads the flow it names while it still exists; the copy itself is
          # not served over MCP.
          evidence = 0
          j.field("evidence") { j.array { evidence = Issues::Export.append_evidence_json(j, f, store, items_cap) } }
          emit_items_cut(j, "evidence", evidence, items_cap)
          # The RETEST (#1036), and only when the issue has one — the state an agent needs to
          # decide what to do next with a finding it just read: is there a reproducible check,
          # and what did it say last time. Without it the only way to learn a check exists is
          # `list_retest_steps` per issue, which nobody calls speculatively.
          #
          # Omitted entirely when there is none, the same rule the Issue detail's one-line
          # summary follows: an issue with no retest says nothing rather than saying "0". Two
          # indexed reads, beside the two `links`/`evidence` already make here.
          emit_issue_retest(j, f, store) if retest && store
        end
      end

      private def self.emit_items_cut(j : JSON::Builder, name : String, total : Int32, cap : Int32?) : Nil
        return unless cap && total > cap
        j.field "#{name}_total", total
        j.field "#{name}_truncated", true
      end

      private def self.emit_issue_retest(j : JSON::Builder, f : Store::Issue, store : Store) : Nil
        steps = store.count_retest_steps(f.id)
        return if steps == 0
        j.field("retest") do
          j.object do
            j.field "steps", steps
            store.last_retest_run(f.id).try { |r| j.field("last_run") { j.object { retest_run(j, r) } } }
          end
        end
      end

      # Heads are short and ASCII-ish; render as (lossy-on-display) text. nil head
      # (e.g. a Pending flow's response) becomes JSON null. `scrub` guards a
      # malformed/binary head from emitting invalid UTF-8 that would corrupt the
      # JSON-RPC line.
      def self.head_text(head : Bytes?) : String?
        head ? Utf8.text(head) : nil
      end

      # The head's exact octets, when `head_text` above had to scrub them away. Without this
      # an 8-bit byte in a captured header was unrecoverable through MCP: the body has a
      # base64 fallback and the head had none, so `X-Bin: \x80\xff` read as `X-Bin: ��` with
      # no way back and no signal that anything was lost.
      #
      # Gated on `include_sensitive` for `intercept_item_detail`'s reason: base64 is encoding,
      # not redaction, so emitting the raw head by default would hand back exactly the
      # Authorization/Cookie bytes the `*_head` field carefully redacts. Redacting INSIDE the
      # base64 is not an option — it would no longer be the bytes.
      def self.emit_head_base64(j : JSON::Builder, field_name : String, head : Bytes?,
                                include_sensitive : Bool) : Nil
        return if head.nil?
        return if Utf8.valid?(head)
        j.field "#{field_name}_lossy", true
        return unless include_sensitive
        j.field "#{field_name}_base64", Base64.strict_encode(head)
      end

      # #2106: true only when a header VALUE was replaced. The note is the other half of the
      # same fact — the flag covers heads, and a body is a different channel. Absent on both
      # when nothing was replaced, so a secret that lives only in a body is not described as
      # removed. `send_request` and the stored-flow projections share this, so they cannot
      # drift about what the flag means.
      SENSITIVE_HEADERS_NOTE = "sensitive_headers_redacted covers HEADS only. " \
                               "Bodies stay as captured unless body_redaction says otherwise."

      def self.emit_sensitive_headers(j : JSON::Builder, redacted : Bool) : Nil
        return unless redacted
        j.field "sensitive_headers_redacted", true
        j.field "sensitive_headers_note", SENSITIVE_HEADERS_NOTE
      end

      # `redact_head_with_status`'s bool: a sensitive field had its value withheld, including
      # an obs-fold continuation and a credential sitting where the start line should be.
      # A name that is merely present after redaction still counts — the value was replaced.
      def self.header_values_redacted?(include_sensitive : Bool, texts : Array(String)) : Bool
        return false if include_sensitive
        texts.any? { |t| Redact.redact_head_with_status(t, false)[1] }
      end

      def self.header_bytes_redacted?(include_sensitive : Bool, heads : Array(Bytes?)) : Bool
        return false if include_sensitive
        heads.any? { |head| head && Redact.redact_head_with_status(Utf8.text(head), false)[1] }
      end

      # Set while a projection walks the heads it will emit. One object, because the envelope
      # flag is written after those walks and a `Bool` cannot be passed out of them.
      class HeaderMark
        getter? redacted = false

        def consider(include_sensitive : Bool, *texts : String) : Nil
          return if @redacted || include_sensitive
          @redacted = Serialize.header_values_redacted?(false, texts.to_a)
        end

        # A row rendered past the reply budget is dropped, and so is the header it withheld.
        def snapshot : Bool
          @redacted
        end

        def restore(value : Bool) : Nil
          @redacted = value
        end
      end

      # The `body_redaction` field, present only on a projection that actually went through a
      # profile. Its absence is the signal that these are the captured bytes.
      def self.emit_redaction_note(j : JSON::Builder, note : RedactionNote?) : Nil
        n = note || return
        j.field "body_redaction" do
          j.object do
            j.field "profile", n.profile
            j.field "bodies_redacted", n.bodies
            j.field "websocket_frames_redacted", n.ws_frames
            j.field "transfer_decoded", true if n.decoded
            j.field "applies_to", "request/response BODIES and WebSocket frame payloads. " \
                                  "Heads, URLs and query strings are NOT redacted, and neither " \
                                  "is any body this flow's other fields restate. A body that is " \
                                  "not valid UTF-8, or is multipart, is withheld whole rather " \
                                  "than sanitized."
          end
        end
      end

      # Emits a `field_name` field carrying a decoded-body summary. nil/empty body
      # → JSON null. Otherwise an object: {encoding, size, truncated, wire_truncated?,
      # text|base64, note?}. `truncated` is true when the returned text/base64 was cut
      # (display cap OR capture cap); `wire_truncated` is emitted only when the stored
      # bytes themselves were cut at gori's capture cap (so the data is gone at source).
      # `cap` bounds the inlined text/base64 (default MAX_TEXT); `omit` returns
      # metadata only (encoding/size, omitted:true) with NO body bytes — for a
      # caller that wants just the shape and will page bytes via
      # get_response_body_chunk. Both default to today's behavior. `include_sensitive`
      # controls trailer credentials just like it controls ordinary head fields.
      # `origin` frames the bytes for the agent reading them (#1586): `target` for a response
      # body, `client` for a request body. It is a label beside the field and never a reason to
      # alter, withhold or cut what the field carries (P7): a body that reads like an
      # instruction is still the payload.
      def self.emit_body(j : JSON::Builder, field_name : String, origin : String, head : Bytes?, body : Bytes?,
                         wire_truncated : Bool, cap : Int32 = MAX_TEXT, omit : Bool = false,
                         include_sensitive : Bool = false, source_size : Int64? = nil,
                         source_truncated : Bool = false, preserve_empty : Bool = false,
                         more : String? = nil) : Bool
        if body.nil? || (body.empty? && !preserve_empty)
          j.field field_name, nil
          return false
        end
        # Decode/de-chunk only one byte beyond what can be emitted. That byte is enough to
        # distinguish an exact-cap body from an amplified preview, without inflating a 20 MiB
        # gzip or copying a giant chunked entity before slicing it back to 2 KiB.
        # `omit` still answers `encoding`, from a short prefix: with nothing sampled, an empty
        # sample is valid UTF-8 and a PNG read as "text".
        inline_cap = {cap, omit ? OMIT_SNIFF_BYTES : 0}.max
        preview_cap = inline_cap < Int32::MAX ? inline_cap + 1 : inline_cap
        decoded, note, decode_complete = Proxy::Codec::ContentDecode.decode_full(head, body, preview_cap)
        bytes = decoded || body
        cut = bytes.size > inline_cap
        sample = cut ? bytes[0, inline_cap] : bytes
        sample, valid = body_sample(sample, cut)
        decoded_applied = !decoded.nil? && !Proxy::Codec::ContentDecode.decode_failed?(note)
        decode_truncated = !decode_complete || (decoded_applied && cut)
        trailers_redacted = false
        j.field field_name do
          j.object do
            j.field "origin", origin
            j.field "encoding", valid ? "text" : "base64"
            j.field "binary", true unless valid
            j.field "size", bytes.size
            j.field "source_size", source_size if source_size
            j.field "source_truncated", true if source_truncated
            j.field "size_is_lower_bound", true if source_truncated || decode_truncated
            if omit
              # body_mode:none — the caller asked for shape only.
              j.field "omitted", true
              j.field "truncated", wire_truncated || source_truncated || decode_truncated
            else
              emit_body_payload(j, sample, valid,
                cut || wire_truncated || source_truncated || decode_truncated)
            end
            # `truncated` (above) is true for either cause (back-compat); these two fields
            # distinguish a capture-time cut from a decode/de-chunk prefix cap.
            j.field "wire_truncated", true if wire_truncated
            j.field "decode_truncated", true if decode_truncated
            # Where the rest is, when the DISPLAY cap (not the capture) cut this body and the
            # caller has a place to page it from — the default `body_mode` (#1394).
            j.field "more", more if more && cut && !omit
            j.field "note", note if note
            # Finding trailers requires walking to the 0-chunk. Once the preview cap stopped
            # the chunk walk, doing that second full-body pass defeats the bound.
            trailers_redacted = emit_trailers(j, head, body, include_sensitive) unless cut || source_truncated
          end
        end
        trailers_redacted
      end

      # The chunked message's TRAILER fields, beside the de-chunked body rather than folded
      # into `headers`. `note:"de-chunked"` used to be the only trace that a trailer section
      # could even exist: the head stops before the body and the de-chunk stops at the
      # 0-chunk, so `X-T: gotcha` after it appeared nowhere while the origin's `Trailer:`
      # announcement was echoed — which reads as "the origin sent none". Whether a target
      # treats a trailer as a header is itself a test, so they stay a separate list.
      def self.emit_trailers(j : JSON::Builder, head : Bytes?, body : Bytes?,
                             include_sensitive : Bool = false) : Bool
        trailers = Proxy::Codec::ContentDecode.trailers(head, body)
        return false if trailers.empty?
        redacted = false
        j.field "trailers" do
          j.array do
            trailers.each do |(name, value)|
              j.object do
                j.field "name", text(name)
                if Redact.sensitive_header?(name) && !include_sensitive
                  # Base64 is encoding, not redaction: do not emit an exact alternate beside
                  # the redacted trailer value.
                  redacted = true
                  j.field "value", Redact.mask(value)
                else
                  # A trailer value is remote bytes like any response header — same lossy
                  # contract, same base64 escape hatch (see `emit_lossy_text`).
                  emit_lossy_text(j, "value", value)
                end
              end
            end
          end
        end
        redacted
      end

      # A string that came off the wire, emitted so the caller can always recover the exact
      # octets. `text` (i.e. `scrub`) is mandatory for JSON-RPC UTF-8 validity, but it is
      # LOSSY and silently so: two different invalid bytes both render `�`, and the response
      # BODY had a base64 fallback while a header VALUE did not — leaving those bytes
      # unrecoverable through MCP entirely. Emit the raw bytes beside the scrubbed text
      # whenever scrubbing actually changed something, and say that it did.
      def self.emit_lossy_text(j : JSON::Builder, field_name : String, s : String) : Nil
        # A lossy projection has a different string. Reuse that verdict
        # instead of validating the same field again after the write.
        safe = text(s)
        j.field field_name, safe
        return if safe.same?(s)
        j.field "#{field_name}_base64", Base64.strict_encode(s.to_slice)
        j.field "#{field_name}_lossy", true
      end

      # A Connect `+json` message's text, held to MAX_TEXT as a response body is: one message
      # is not bounded by GRPC_MSGS_MAX, and the protobuf branch beside it has its own budget.
      # Cut on a whole UTF-8 sequence; `json_truncated` says the text is a prefix. Shared with
      # `gori run history show`, so the two surfaces cap one message the same way.
      def self.emit_connect_json(j : JSON::Builder, plain : Bytes) : Nil
        cut = plain.size > MAX_TEXT
        shown = cut ? max_text_prefix(plain) : plain
        j.field "json", text(String.new(shown))
        j.field "json_truncated", true if cut
      end

      # The first MAX_TEXT bytes of `bytes`, less a UTF-8 sequence the cut split.
      def self.max_text_prefix(bytes : Bytes) : Bytes
        bytes[0, utf8_whole_prefix(bytes[0, MAX_TEXT])]
      end

      # The length of `bytes` without the UTF-8 sequence its end cut short — a lead byte
      # followed by fewer continuation bytes than it announces — else `bytes.size`. Says
      # nothing about the rest: the caller still validates the prefix.
      def self.utf8_whole_prefix(bytes : Bytes) : Int32
        n = bytes.size
        stop = n - 4
        i = n - 1
        while i > stop && i >= 0 && (bytes[i] & 0xC0) == 0x80
          i -= 1
        end
        return n if i <= stop || i < 0
        lead = bytes[i]
        width = lead >= 0xF0 ? 4 : lead >= 0xE0 ? 3 : lead >= 0xC0 ? 2 : 1
        n - i < width ? i : n
      end

      # A byte cap can split the final codepoint. Trim only when the
      # remaining prefix is valid. A page must advance even if its limit
      # is smaller than one character, so it can disallow an empty prefix.
      def self.body_sample(bytes : Bytes, cut : Bool, *, allow_empty : Bool = true) : {Bytes, Bool}
        if cut && (whole = utf8_whole_prefix(bytes)) < bytes.size
          prefix = bytes[0, whole]
          return {prefix, true} if (allow_empty || whole > 0) && Utf8.valid?(prefix)
          return {bytes, false}
        end
        {bytes, Utf8.valid?(bytes)}
      end

      # Emit bytes that were already capped before String/base64 construction.
      private def self.emit_body_payload(j : JSON::Builder, bytes : Bytes,
                                         valid : Bool, truncated : Bool) : Nil
        j.field "truncated", truncated
        if valid
          j.field("text") { j.string(&.write(bytes)) }
        else
          j.field "base64", Base64.strict_encode(bytes)
        end
      end
    end
  end
end
